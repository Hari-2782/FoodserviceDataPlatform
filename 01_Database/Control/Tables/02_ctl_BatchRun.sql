/*
    Table DDL    : [ctl].[BatchRun]
    Database     : DE_FOOD_CONTROL
    Deploy Order : 2 of 5 (depends on [ctl].[Pipeline]; self-FK for retry lineage)
    Purpose      : Persistent execution ledger for every ETL batch run, tracking row counts,
                   status transitions, staging retention, errors, and retry lineage.
    Retention    : Failed, Running, and Cancelled batches retain staging data
                   (StagingRetainedUntilUtc = NULL); succeeded batches record a 7-day purge
                   eligibility timestamp (>= EndedAtUtc).
    Lifecycle    : CHECK constraints enforce structural validity, non-self retry, same-pipeline
                   retry, and status/timestamp pairing. Terminal-state immutability (blocking
                   Succeeded -> Running transitions) MUST be enforced by restricted ETL
                   permissions or controlled stored procedures rather than CHECK constraints.
    Safety       : Non-destructive. Creates table and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[ctl].[BatchRun]', N'U') IS NULL
BEGIN
    CREATE TABLE [ctl].[BatchRun]
    (
        [BatchID]                 BIGINT IDENTITY(1,1) NOT NULL,
        [PipelineID]              INT                  NOT NULL,
        [RunGuid]                 UNIQUEIDENTIFIER     NOT NULL
            CONSTRAINT [DF_BatchRun_RunGuid] DEFAULT (NEWID()),
        [RetryOfBatchID]          BIGINT               NULL,
        [SourceDatabase]          SYSNAME              NOT NULL,
        [TargetDatabase]          SYSNAME              NOT NULL,
        [Status]                  VARCHAR(20)          NOT NULL
            CONSTRAINT [DF_BatchRun_Status] DEFAULT ('Running'),
        [TriggerSource]           VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_BatchRun_TriggerSource] DEFAULT ('Manual'),
        [StartedAtUtc]            DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_BatchRun_StartedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [EndedAtUtc]              DATETIME2(3)         NULL,
        [RowsExtracted]           BIGINT               NOT NULL
            CONSTRAINT [DF_BatchRun_RowsExtracted] DEFAULT ((0)),
        [RowsStaged]              BIGINT               NOT NULL
            CONSTRAINT [DF_BatchRun_RowsStaged] DEFAULT ((0)),
        [RowsInserted]            BIGINT               NOT NULL
            CONSTRAINT [DF_BatchRun_RowsInserted] DEFAULT ((0)),
        [RowsUpdated]             BIGINT               NOT NULL
            CONSTRAINT [DF_BatchRun_RowsUpdated] DEFAULT ((0)),
        [RowsRejected]            BIGINT               NOT NULL
            CONSTRAINT [DF_BatchRun_RowsRejected] DEFAULT ((0)),
        [StagingRetainedUntilUtc] DATETIME2(3)         NULL,
        [ErrorCode]               INT                  NULL,
        [ErrorMessage]            NVARCHAR(2000)       NULL,
        [HostName]                NVARCHAR(128)        NOT NULL
            CONSTRAINT [DF_BatchRun_HostName] DEFAULT (HOST_NAME()),
        [ExecutedBy]              NVARCHAR(128)        NOT NULL
            CONSTRAINT [DF_BatchRun_ExecutedBy] DEFAULT (ORIGINAL_LOGIN()),
        [CreatedAtUtc]            DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_BatchRun_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]           DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_BatchRun_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_BatchRun]
            PRIMARY KEY CLUSTERED ([BatchID] ASC),

        CONSTRAINT [UQ_BatchRun_RunGuid]
            UNIQUE NONCLUSTERED ([RunGuid] ASC),

        CONSTRAINT [UQ_BatchRun_BatchAndPipeline]
            UNIQUE NONCLUSTERED ([BatchID] ASC, [PipelineID] ASC),

        CONSTRAINT [FK_BatchRun_Pipeline]
            FOREIGN KEY ([PipelineID])
            REFERENCES [ctl].[Pipeline] ([PipelineID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_BatchRun_RetryOfBatch]
            FOREIGN KEY ([RetryOfBatchID], [PipelineID])
            REFERENCES [ctl].[BatchRun] ([BatchID], [PipelineID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_BatchRun_SourceDatabase_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([SourceDatabase]))) > (0)),

        CONSTRAINT [CK_BatchRun_TargetDatabase_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([TargetDatabase]))) > (0)),

        CONSTRAINT [CK_BatchRun_NoSelfRetry]
            CHECK ([RetryOfBatchID] IS NULL OR [RetryOfBatchID] <> [BatchID]),

        CONSTRAINT [CK_BatchRun_RetryRequiresRef]
            CHECK ([TriggerSource] <> 'Retry' OR [RetryOfBatchID] IS NOT NULL),

        CONSTRAINT [CK_BatchRun_Status]
            CHECK ([Status] IN ('Running', 'Succeeded', 'Failed', 'Cancelled')),

        CONSTRAINT [CK_BatchRun_TriggerSource]
            CHECK ([TriggerSource] IN ('Manual', 'Scheduled', 'Retry', 'Backfill', 'Test')),

        CONSTRAINT [CK_BatchRun_TimestampOrder]
            CHECK ([EndedAtUtc] IS NULL OR [EndedAtUtc] >= [StartedAtUtc]),

        CONSTRAINT [CK_BatchRun_StatusEndTime]
            CHECK (
                ([Status] = 'Running' AND [EndedAtUtc] IS NULL)
                OR ([Status] IN ('Succeeded', 'Failed', 'Cancelled') AND [EndedAtUtc] IS NOT NULL)
            ),

        CONSTRAINT [CK_BatchRun_StagingRetention]
            CHECK (
                ([Status] = 'Succeeded' AND [StagingRetainedUntilUtc] IS NOT NULL AND [StagingRetainedUntilUtc] >= [EndedAtUtc])
                OR ([Status] IN ('Running', 'Failed', 'Cancelled') AND [StagingRetainedUntilUtc] IS NULL)
            ),

        CONSTRAINT [CK_BatchRun_RowCounts_NonNegative]
            CHECK (
                [RowsExtracted] >= (0)
                AND [RowsStaged] >= (0)
                AND [RowsInserted] >= (0)
                AND [RowsUpdated] >= (0)
                AND [RowsRejected] >= (0)
            )
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[BatchRun]')
      AND name = N'IX_BatchRun_PipelineID_StartedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_BatchRun_PipelineID_StartedAtUtc]
        ON [ctl].[BatchRun] ([PipelineID] ASC, [StartedAtUtc] DESC)
        INCLUDE ([Status], [EndedAtUtc], [RowsInserted], [RowsUpdated], [RowsRejected]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[BatchRun]')
      AND name = N'IX_BatchRun_Status_StartedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_BatchRun_Status_StartedAtUtc]
        ON [ctl].[BatchRun] ([Status] ASC, [StartedAtUtc] DESC)
        INCLUDE ([PipelineID], [TargetDatabase], [ErrorCode]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[BatchRun]')
      AND name = N'IX_BatchRun_RetryOfBatchID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_BatchRun_RetryOfBatchID]
        ON [ctl].[BatchRun] ([RetryOfBatchID] ASC)
        WHERE [RetryOfBatchID] IS NOT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[BatchRun]')
      AND name = N'IX_BatchRun_StagingPurge'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_BatchRun_StagingPurge]
        ON [ctl].[BatchRun] ([StagingRetainedUntilUtc] ASC)
        WHERE [StagingRetainedUntilUtc] IS NOT NULL AND [Status] = 'Succeeded';
END;
GO
