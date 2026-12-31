/*
    Migration / Seed : 001_control_seed_etl_metadata.sql
    Target Databases : DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST ONLY
    Mode             : SQLCMD mode required (sqlcmd -b -I -v ... -i ...)
    Purpose          : Idempotently and transactionally seeds:
                         - 1 orchestration pipeline: ETL_FOODSERVICE_DW
                         - 14 source watermark rows (DE_FOOD_SOURCE_DEV):
                             * 5 FULL_HASH
                             * 8 COMPOSITE_TS_PK (LookbackSeconds = 300)
                             * 1 MONOTONIC_PK
    Safety           :
        - Requires explicit ExpectedDatabase (50001).
        - Fails immediately if DB_NAME() <> ExpectedDatabase (50002).
        - Exact allow-list: DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST (50003).
        - Requires explicit TargetDwDatabase: DE_FOOD_DW or DE_FOOD_DW_TEST (50004).
        - Enforces pairing: DE_FOOD_CONTROL -> DE_FOOD_DW; DE_FOOD_CONTROL_TEST -> DE_FOOD_DW_TEST (50005).
        - Validates existing ETL_FOODSERVICE_DW pipeline attributes before reuse; aborts on drift (50012).
        - Validates all 14 watermark definitions completely (strategy, primary/secondary columns,
          lookback, active status, pipeline ownership); aborts on any count or definition drift (50011/50013).
        - Single explicit transaction with XACT_ABORT ON; repeatable via IF NOT EXISTS.

    PowerShell (TEST):
        sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_CONTROL_TEST" -b -W -I -v ExpectedDatabase="DE_FOOD_CONTROL_TEST" TargetDwDatabase="DE_FOOD_DW_TEST" -i "01_Database\Control\Migrations\001_control_seed_etl_metadata.sql"

    PowerShell (PROD CONTROL — requires explicit APPROVE PRODUCTION):
        sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_CONTROL" -b -W -I -v ExpectedDatabase="DE_FOOD_CONTROL" TargetDwDatabase="DE_FOOD_DW" -i "01_Database\Control\Migrations\001_control_seed_etl_metadata.sql"
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

DECLARE @ExpectedDb SYSNAME = N'$(ExpectedDatabase)';
DECLARE @TargetDwDb SYSNAME = N'$(TargetDwDatabase)';
DECLARE @ActualDb   SYSNAME = DB_NAME();

IF @ExpectedDb = N'' OR @ExpectedDb LIKE N'$%'
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided.', 1;

IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

IF @ActualDb NOT IN (N'DE_FOOD_CONTROL', N'DE_FOOD_CONTROL_TEST')
BEGIN
    DECLARE @BlockedMsg NVARCHAR(400) =
        N'SAFETY ABORT: Refusing to seed Control metadata in [' + @ActualDb + N']. Only DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST is permitted.';
    THROW 50003, @BlockedMsg, 1;
END;

IF @TargetDwDb = N'' OR @TargetDwDb LIKE N'$%' OR @TargetDwDb NOT IN (N'DE_FOOD_DW', N'DE_FOOD_DW_TEST')
    THROW 50004, 'SAFETY ABORT: TargetDwDatabase must be explicitly set to DE_FOOD_DW or DE_FOOD_DW_TEST.', 1;

IF (@ActualDb = N'DE_FOOD_CONTROL' AND @TargetDwDb <> N'DE_FOOD_DW')
   OR (@ActualDb = N'DE_FOOD_CONTROL_TEST' AND @TargetDwDb <> N'DE_FOOD_DW_TEST')
    THROW 50005, 'SAFETY ABORT: Control/DW environment mismatch (DE_FOOD_CONTROL pairs with DE_FOOD_DW; DE_FOOD_CONTROL_TEST pairs with DE_FOOD_DW_TEST).', 1;

BEGIN TRY
    BEGIN TRANSACTION;

    /* 1. Seed or validate single orchestration pipeline (abort on any attribute drift) */
    DECLARE
        @ExpPipelineName VARCHAR(150) = 'Foodservice Operational to DW Orchestration',
        @ExpTargetLayer  VARCHAR(20)  = 'Orchestration',
        @ExpSourceDb     SYSNAME      = N'DE_FOOD_SOURCE_DEV';

    IF NOT EXISTS (SELECT 1 FROM [ctl].[Pipeline] WHERE [PipelineCode] = 'ETL_FOODSERVICE_DW')
    BEGIN
        INSERT INTO [ctl].[Pipeline]
        (
            [PipelineCode],
            [PipelineName],
            [TargetLayer],
            [SourceDatabase],
            [TargetDatabase],
            [IsEnabled],
            [Description]
        )
        VALUES
        (
            'ETL_FOODSERVICE_DW',
            @ExpPipelineName,
            @ExpTargetLayer,
            @ExpSourceDb,
            @TargetDwDb,
            1,
            N'End-to-end Python ETL orchestration from DE_FOOD_SOURCE_DEV into ' + @TargetDwDb + N' (10 staging mirrors, 5 dimensions, 5 facts).'
        );
    END;

    DECLARE
        @PipelineID     INT,
        @ActPipeName    VARCHAR(150),
        @ActTargetLayer VARCHAR(20),
        @ActSourceDb    SYSNAME,
        @ActTargetDb    SYSNAME,
        @ActIsEnabled   BIT;

    SELECT
        @PipelineID     = [PipelineID],
        @ActPipeName    = [PipelineName],
        @ActTargetLayer = [TargetLayer],
        @ActSourceDb    = [SourceDatabase],
        @ActTargetDb    = [TargetDatabase],
        @ActIsEnabled   = [IsEnabled]
    FROM [ctl].[Pipeline]
    WHERE [PipelineCode] = 'ETL_FOODSERVICE_DW';

    IF @PipelineID IS NULL
        THROW 50010, 'Failed to resolve PipelineID for ETL_FOODSERVICE_DW.', 1;

    IF @ActPipeName    <> @ExpPipelineName
    OR @ActTargetLayer <> @ExpTargetLayer
    OR @ActSourceDb    <> @ExpSourceDb
    OR @ActTargetDb    <> @TargetDwDb
    OR @ActIsEnabled   <> 1
        THROW 50012, 'PIPELINE DRIFT ABORT: Existing ETL_FOODSERVICE_DW pipeline attributes do not match expected configuration.', 1;

    /* 2. Seed 14 approved watermark rows (5 FULL_HASH, 8 COMPOSITE_TS_PK, 1 MONOTONIC_PK) */
    DECLARE @Watermarks TABLE
    (
        [SourceSchema]        SYSNAME     NOT NULL,
        [SourceTable]         SYSNAME     NOT NULL,
        [ExtractionStrategy]  VARCHAR(20) NOT NULL,
        [PrimaryWatermarkCol] SYSNAME     NULL,
        [SecondaryKeyCol]     SYSNAME     NULL,
        [LookbackSeconds]     INT         NOT NULL
    );

    INSERT INTO @Watermarks
        ([SourceSchema], [SourceTable], [ExtractionStrategy], [PrimaryWatermarkCol], [SecondaryKeyCol], [LookbackSeconds])
    VALUES
        /* 5 FULL_HASH dimension drivers */
        (N'core',        N'DistributionCentre',   'FULL_HASH',       NULL,             NULL,                       0),
        (N'core',        N'Supplier',             'FULL_HASH',       NULL,             NULL,                       0),
        (N'core',        N'Product',              'FULL_HASH',       NULL,             NULL,                       0),
        (N'core',        N'Customer',             'FULL_HASH',       NULL,             NULL,                       0),
        (N'logistics',   N'Carrier',              'FULL_HASH',       NULL,             NULL,                       0),
        /* 8 COMPOSITE_TS_PK transactional header/line drivers */
        (N'sales',       N'SalesOrder',           'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'SalesOrderID',          300),
        (N'sales',       N'SalesOrderLine',       'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'SalesOrderLineID',      300),
        (N'procurement', N'PurchaseOrder',        'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'PurchaseOrderID',       300),
        (N'procurement', N'PurchaseOrderLine',    'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'PurchaseOrderLineID',   300),
        (N'procurement', N'PurchaseReceipt',      'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'PurchaseReceiptID',     300),
        (N'procurement', N'PurchaseReceiptLine',  'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'PurchaseReceiptLineID', 300),
        (N'logistics',   N'Delivery',             'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'DeliveryID',            300),
        (N'logistics',   N'DeliveryLine',         'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'DeliveryLineID',        300),
        /* 1 MONOTONIC_PK append-only ledger driver */
        (N'inventory',   N'InventoryTransaction', 'MONOTONIC_PK',    NULL,             N'InventoryTransactionID',  0);

    INSERT INTO [ctl].[Watermark]
    (
        [PipelineID],
        [SourceDatabase],
        [SourceSchema],
        [SourceTable],
        [ExtractionStrategy],
        [PrimaryWatermarkCol],
        [SecondaryKeyCol],
        [LookbackSeconds],
        [IsActive]
    )
    SELECT
        @PipelineID,
        @ExpSourceDb,
        w.[SourceSchema],
        w.[SourceTable],
        w.[ExtractionStrategy],
        w.[PrimaryWatermarkCol],
        w.[SecondaryKeyCol],
        w.[LookbackSeconds],
        1
    FROM @Watermarks AS w
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM [ctl].[Watermark] AS cur
        WHERE cur.[SourceDatabase] = @ExpSourceDb
          AND cur.[SourceSchema]   = w.[SourceSchema]
          AND cur.[SourceTable]    = w.[SourceTable]
    );

    /* 3. Strict post-seed count AND full 14-row definition validation */
    DECLARE
        @FullHashCnt  INT,
        @CompositeCnt INT,
        @MonotonicCnt INT,
        @TotalWmCnt   INT,
        @DriftCnt     INT;

    SELECT
        @FullHashCnt  = SUM(CASE WHEN [ExtractionStrategy] = 'FULL_HASH'       THEN 1 ELSE 0 END),
        @CompositeCnt = SUM(CASE WHEN [ExtractionStrategy] = 'COMPOSITE_TS_PK' THEN 1 ELSE 0 END),
        @MonotonicCnt = SUM(CASE WHEN [ExtractionStrategy] = 'MONOTONIC_PK'    THEN 1 ELSE 0 END),
        @TotalWmCnt   = COUNT(*)
    FROM [ctl].[Watermark]
    WHERE [PipelineID] = @PipelineID
      AND [SourceDatabase] = @ExpSourceDb;

    IF @FullHashCnt <> 5 OR @CompositeCnt <> 8 OR @MonotonicCnt <> 1 OR @TotalWmCnt <> 14
        THROW 50011, 'SEED VERIFICATION FAILED: Expected 5 FULL_HASH, 8 COMPOSITE_TS_PK, 1 MONOTONIC_PK (14 total).', 1;

    SELECT @DriftCnt = COUNT(*)
    FROM @Watermarks AS e
    FULL OUTER JOIN [ctl].[Watermark] AS a
        ON a.[SourceDatabase] = @ExpSourceDb
       AND a.[SourceSchema]   = e.[SourceSchema]
       AND a.[SourceTable]    = e.[SourceTable]
    WHERE e.[SourceTable] IS NULL
       OR a.[SourceTable] IS NULL
       OR a.[PipelineID] <> @PipelineID
       OR a.[ExtractionStrategy] <> e.[ExtractionStrategy]
       OR ISNULL(a.[PrimaryWatermarkCol], N'') <> ISNULL(e.[PrimaryWatermarkCol], N'')
       OR ISNULL(a.[SecondaryKeyCol], N'') <> ISNULL(e.[SecondaryKeyCol], N'')
       OR a.[LookbackSeconds] <> e.[LookbackSeconds]
       OR a.[IsActive] <> 1;

    IF @DriftCnt <> 0
        THROW 50013, 'WATERMARK DRIFT ABORT: One or more seeded watermark definitions differ from the 14 expected definitions.', 1;

    COMMIT TRANSACTION;

    SELECT
        p.[PipelineID],
        p.[PipelineCode],
        p.[SourceDatabase],
        p.[TargetDatabase],
        @FullHashCnt  AS [FullHashCount],
        @CompositeCnt AS [CompositeCount],
        @MonotonicCnt AS [MonotonicCount],
        @TotalWmCnt   AS [TotalWatermarks],
        @DriftCnt     AS [DefinitionDriftCount]
    FROM [ctl].[Pipeline] AS p
    WHERE p.[PipelineID] = @PipelineID;

    PRINT N'=== Control metadata seed succeeded on ' + @ActualDb + N' (1 pipeline, 14 watermarks, 0 definition drift) ===';
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
