/*
    Table DDL    : [ctl].[Pipeline]
    Database     : DE_FOOD_CONTROL
    Deploy Order : 1 of 5 (no outgoing FKs)
    Purpose      : Registry of managed ETL pipelines and their target layer/source contracts.
    Safety       : Non-destructive. Creates table and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[ctl].[Pipeline]', N'U') IS NULL
BEGIN
    CREATE TABLE [ctl].[Pipeline]
    (
        [PipelineID]     INT IDENTITY(1,1) NOT NULL,
        [PipelineCode]   VARCHAR(40)       NOT NULL,
        [PipelineName]   VARCHAR(150)      NOT NULL,
        [TargetLayer]    VARCHAR(20)       NOT NULL,
        [SourceDatabase] SYSNAME           NOT NULL,
        [TargetDatabase] SYSNAME           NOT NULL,
        [IsEnabled]      BIT               NOT NULL
            CONSTRAINT [DF_Pipeline_IsEnabled] DEFAULT ((1)),
        [Description]    NVARCHAR(500)     NULL,
        [CreatedAtUtc]   DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Pipeline_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]  DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Pipeline_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_Pipeline]
            PRIMARY KEY CLUSTERED ([PipelineID] ASC),

        CONSTRAINT [UQ_Pipeline_Code]
            UNIQUE NONCLUSTERED ([PipelineCode] ASC),

        CONSTRAINT [UQ_Pipeline_Name]
            UNIQUE NONCLUSTERED ([PipelineName] ASC),

        CONSTRAINT [CK_Pipeline_Code_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([PipelineCode]))) > (0)),

        CONSTRAINT [CK_Pipeline_TargetLayer]
            CHECK ([TargetLayer] IN ('Staging', 'Dimension', 'Fact', 'Snapshot', 'Mart', 'Orchestration')),

        CONSTRAINT [CK_Pipeline_SourceDatabase_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([SourceDatabase]))) > (0)),

        CONSTRAINT [CK_Pipeline_TargetDatabase_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([TargetDatabase]))) > (0))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[Pipeline]')
      AND name = N'IX_Pipeline_TargetLayer_Enabled'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Pipeline_TargetLayer_Enabled]
        ON [ctl].[Pipeline] ([TargetLayer] ASC, [IsEnabled] ASC)
        INCLUDE ([PipelineCode], [SourceDatabase], [TargetDatabase]);
END;
GO
