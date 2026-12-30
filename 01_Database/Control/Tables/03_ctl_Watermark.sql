/*
    Table DDL    : [ctl].[Watermark]
    Database     : DE_FOOD_CONTROL
    Deploy Order : 3 of 5 (depends on [ctl].[Pipeline], [ctl].[BatchRun])
    Purpose      : Stores incremental extraction watermarks supporting FULL_HASH,
                   COMPOSITE_TS_PK, and MONOTONIC_PK strategies.
    Integrity    :
        - Database-enforced (structural): non-blank source identifiers, valid strategy/column
          pairing, FK_Watermark_Pipeline, FK_Watermark_LastReconciledBatch, and
          CK_Watermark_ReconciledBatchRequired (cannot record watermark values without a
          LastReconciledBatchID).
        - Procedure-enforced (transactional): [ctl].[usp_AdvanceWatermark] enforces
          Status = 'Succeeded', same-pipeline ownership, zero failed Error/Critical DQ rows,
          UPDLOCK/HOLDLOCK serialization, and monotonic non-regression.
    Safety       : Non-destructive. Creates table and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[ctl].[Watermark]', N'U') IS NULL
BEGIN
    CREATE TABLE [ctl].[Watermark]
    (
        [WatermarkID]           INT IDENTITY(1,1) NOT NULL,
        [PipelineID]            INT               NOT NULL,
        [SourceDatabase]        SYSNAME           NOT NULL,
        [SourceSchema]          SYSNAME           NOT NULL,
        [SourceTable]           SYSNAME           NOT NULL,
        [ExtractionStrategy]    VARCHAR(20)       NOT NULL,
        [PrimaryWatermarkCol]   SYSNAME           NULL,
        [SecondaryKeyCol]       SYSNAME           NULL,
        [LastWatermarkUtc]      DATETIME2(3)      NULL,
        [LastSecondaryKey]      BIGINT            NULL,
        [LookbackSeconds]       INT               NOT NULL
            CONSTRAINT [DF_Watermark_LookbackSeconds] DEFAULT ((300)),
        [LastReconciledBatchID] BIGINT            NULL,
        [IsActive]              BIT               NOT NULL
            CONSTRAINT [DF_Watermark_IsActive] DEFAULT ((1)),
        [CreatedAtUtc]          DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Watermark_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]         DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Watermark_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_Watermark]
            PRIMARY KEY CLUSTERED ([WatermarkID] ASC),

        CONSTRAINT [UQ_Watermark_SourceObject]
            UNIQUE NONCLUSTERED ([SourceDatabase] ASC, [SourceSchema] ASC, [SourceTable] ASC),

        CONSTRAINT [FK_Watermark_Pipeline]
            FOREIGN KEY ([PipelineID])
            REFERENCES [ctl].[Pipeline] ([PipelineID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Watermark_LastReconciledBatch]
            FOREIGN KEY ([LastReconciledBatchID])
            REFERENCES [ctl].[BatchRun] ([BatchID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_Watermark_SourceDatabase_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([SourceDatabase]))) > (0)),

        CONSTRAINT [CK_Watermark_SourceSchema_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([SourceSchema]))) > (0)),

        CONSTRAINT [CK_Watermark_SourceTable_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([SourceTable]))) > (0)),

        CONSTRAINT [CK_Watermark_ExtractionStrategy]
            CHECK ([ExtractionStrategy] IN ('FULL_HASH', 'COMPOSITE_TS_PK', 'MONOTONIC_PK')),

        CONSTRAINT [CK_Watermark_LookbackSeconds]
            CHECK ([LookbackSeconds] >= (0)),

        CONSTRAINT [CK_Watermark_StrategyColumns]
            CHECK (
                ([ExtractionStrategy] = 'FULL_HASH')
                OR ([ExtractionStrategy] = 'COMPOSITE_TS_PK'
                    AND [PrimaryWatermarkCol] IS NOT NULL
                    AND [SecondaryKeyCol] IS NOT NULL)
                OR ([ExtractionStrategy] = 'MONOTONIC_PK'
                    AND [SecondaryKeyCol] IS NOT NULL)
            ),

        CONSTRAINT [CK_Watermark_ReconciledBatchRequired]
            CHECK (
                ([LastWatermarkUtc] IS NULL AND [LastSecondaryKey] IS NULL)
                OR [LastReconciledBatchID] IS NOT NULL
            )
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[Watermark]')
      AND name = N'IX_Watermark_LastReconciledBatchID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Watermark_LastReconciledBatchID]
        ON [ctl].[Watermark] ([LastReconciledBatchID] ASC)
        WHERE [LastReconciledBatchID] IS NOT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[Watermark]')
      AND name = N'IX_Watermark_PipelineID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Watermark_PipelineID]
        ON [ctl].[Watermark] ([PipelineID] ASC, [IsActive] ASC)
        INCLUDE ([SourceDatabase], [SourceSchema], [SourceTable], [ExtractionStrategy]);
END;
GO
