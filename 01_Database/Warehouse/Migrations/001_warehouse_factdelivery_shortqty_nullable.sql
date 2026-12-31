/*
    Migration        : 001_warehouse_factdelivery_shortqty_nullable.sql
    Target Database  : DE_FOOD_DW_TEST or DE_FOOD_DW ONLY (explicit ExpectedDatabase required)
    Mode             : SQLCMD mode required (sqlcmd -b -W -I -v ... -i ...)
    Purpose          : Controlled additive ALTER changing [dw].[FactDelivery].[ShortQuantity]
                       from DECIMAL(18,3) NOT NULL to DECIMAL(18,3) NULL per approved
                       Phase 8B.2 FactDelivery specification (ETL_DESIGN.md Section 7, Item 5).
    Safety           :
        - Preserves all existing rows (metadata-only widening from NOT NULL to NULL).
        - Does NOT drop or recreate [dw].[FactDelivery] or modify any other column.
        - Verifies preconditions: table exists, ShortQuantity is DECIMAL(18,3), zero default
          constraints or indexes depend on ShortQuantity.
        - Transaction-safe (XACT_ABORT ON + TRY/CATCH rollback) and safely repeatable
          (detects prior application when is_nullable = 1).
        - Verifies postconditions and runs verify_warehouse_schema.sql at the end.

    Rollback         :
        1. Preferred: Restore from the pre-migration FULL backup WITH CHECKSUM.
        2. Forward-rollback (only if zero NULL ShortQuantity rows exist):
           UPDATE/verify zero NULLs, then:
           ALTER TABLE [dw].[FactDelivery] ALTER COLUMN [ShortQuantity] DECIMAL(18,3) NOT NULL;

    PowerShell (TEST database, from repository root):
        sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_DW_TEST" -b -W -I -v ExpectedDatabase="DE_FOOD_DW_TEST" WarehouseRoot="01_Database\Warehouse" -i "01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql"
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

/* --- Safety Gate 1: Explicit target database parameter --- */
DECLARE @ExpectedDb SYSNAME = N'$(ExpectedDatabase)';
DECLARE @ActualDb   SYSNAME = DB_NAME();

IF @ExpectedDb = N'' OR @ExpectedDb LIKE N'$%'
BEGIN
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided.', 1;
END;

/* --- Safety Gate 2: Connected database must match ExpectedDatabase --- */
IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

/* --- Safety Gate 3: Hard allow-list — DE_FOOD_DW / DE_FOOD_DW_TEST ONLY --- */
IF @ActualDb NOT IN (N'DE_FOOD_DW', N'DE_FOOD_DW_TEST')
BEGIN
    DECLARE @BlockedMsg NVARCHAR(400) =
        N'SAFETY ABORT: Refusing to apply Warehouse migration to [' + @ActualDb + N']. Only DE_FOOD_DW or DE_FOOD_DW_TEST is permitted.';
    THROW 50003, @BlockedMsg, 1;
END;

/* --- Safety Gate 4: Explicit WarehouseRoot parameter --- */
DECLARE @WarehouseRoot NVARCHAR(400) = N'$(WarehouseRoot)';
IF @WarehouseRoot = N'' OR @WarehouseRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: WarehouseRoot SQLCMD variable must be explicitly provided via -v WarehouseRoot="01_Database\Warehouse".', 1;
END;

PRINT N'=== Starting Migration 001: dw.FactDelivery.ShortQuantity -> DECIMAL(18,3) NULL on [' + @ActualDb + N'] ===';

/* --- Preconditions --- */
DECLARE
    @ObjId      INT = OBJECT_ID(N'[dw].[FactDelivery]', N'U'),
    @TypeName   SYSNAME,
    @Precision  TINYINT,
    @Scale      TINYINT,
    @IsNullable BIT,
    @DepCount   INT = 0;

IF @ObjId IS NULL
    THROW 50010, 'PRECONDITION FAILED: Table [dw].[FactDelivery] does not exist.', 1;

SELECT
    @TypeName   = TYPE_NAME(c.[user_type_id]),
    @Precision  = c.[precision],
    @Scale      = c.[scale],
    @IsNullable = c.[is_nullable]
FROM sys.columns AS c
WHERE c.[object_id] = @ObjId
  AND c.[name] = N'ShortQuantity';

IF @TypeName IS NULL OR @TypeName <> N'decimal' OR @Precision <> 18 OR @Scale <> 3
    THROW 50011, 'PRECONDITION FAILED: [dw].[FactDelivery].[ShortQuantity] is missing or not DECIMAL(18,3).', 1;

SELECT @DepCount =
    (SELECT COUNT(*) FROM sys.default_constraints dc
     JOIN sys.columns c ON c.[object_id] = dc.[parent_object_id] AND c.[column_id] = dc.[parent_column_id]
     WHERE dc.[parent_object_id] = @ObjId AND c.[name] = N'ShortQuantity')
  + (SELECT COUNT(*) FROM sys.index_columns ic
     JOIN sys.columns c ON c.[object_id] = ic.[object_id] AND c.[column_id] = ic.[column_id]
     WHERE ic.[object_id] = @ObjId AND c.[name] = N'ShortQuantity');

IF @DepCount > 0
    THROW 50012, 'PRECONDITION FAILED: Unexpected default constraint or index depends on [dw].[FactDelivery].[ShortQuantity].', 1;

/* --- Repeatable, transaction-safe ALTER --- */
IF @IsNullable = 1
BEGIN
    PRINT N'Migration 001 already applied: [dw].[FactDelivery].[ShortQuantity] is already DECIMAL(18,3) NULL.';
END
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRANSACTION;

        ALTER TABLE [dw].[FactDelivery]
            ALTER COLUMN [ShortQuantity] DECIMAL(18,3) NULL;

        COMMIT TRANSACTION;
        PRINT N'Applied: [dw].[FactDelivery].[ShortQuantity] altered to DECIMAL(18,3) NULL.';
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;

/* --- Postconditions --- */
DECLARE @PostNullable BIT = 0;
SELECT @PostNullable = c.[is_nullable]
FROM sys.columns AS c
WHERE c.[object_id] = @ObjId
  AND c.[name] = N'ShortQuantity'
  AND TYPE_NAME(c.[user_type_id]) = N'decimal'
  AND c.[precision] = 18
  AND c.[scale] = 3;

IF @PostNullable <> 1
    THROW 50013, 'POSTCONDITION FAILED: [dw].[FactDelivery].[ShortQuantity] is not DECIMAL(18,3) NULL after migration.', 1;

PRINT N'Postcondition PASSED: [dw].[FactDelivery].[ShortQuantity] verified as DECIMAL(18,3) NULL.';
GO

:r $(WarehouseRoot)\Migrations\verify_warehouse_schema.sql

PRINT N'=== Migration 001 completed and verified cleanly ===';
GO
