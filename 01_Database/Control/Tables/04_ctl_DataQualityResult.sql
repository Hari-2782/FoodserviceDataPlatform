/*
    Table DDL    : [ctl].[DataQualityResult]
    Database     : DE_FOOD_CONTROL
    Deploy Order : 4 of 5 (depends on [ctl].[BatchRun])
    Purpose      : Records every DQ rule and source-to-DW reconciliation outcome per batch,
                   including DiscrepancyPct to enforce the >5% core-disappearance critical gate.
    Safety       : Non-destructive. Creates table and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[ctl].[DataQualityResult]', N'U') IS NULL
BEGIN
    CREATE TABLE [ctl].[DataQualityResult]
    (
        [ResultID]       BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]        BIGINT               NOT NULL,
        [RuleCode]       VARCHAR(40)          NOT NULL,
        [RuleName]       VARCHAR(150)         NOT NULL,
        [TargetObject]   VARCHAR(128)         NOT NULL,
        [Severity]       VARCHAR(15)          NOT NULL,
        [ExpectedValue]  NVARCHAR(200)        NULL,
        [ActualValue]    NVARCHAR(200)        NULL,
        [DiscrepancyPct] DECIMAL(9,4)         NULL,
        [Passed]         BIT                  NOT NULL,
        [Details]        NVARCHAR(1000)       NULL,
        [CheckedAtUtc]   DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DataQualityResult_CheckedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DataQualityResult]
            PRIMARY KEY CLUSTERED ([ResultID] ASC),

        CONSTRAINT [FK_DataQualityResult_BatchRun]
            FOREIGN KEY ([BatchID])
            REFERENCES [ctl].[BatchRun] ([BatchID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_DataQualityResult_Severity]
            CHECK ([Severity] IN ('Info', 'Warning', 'Error', 'Critical')),

        CONSTRAINT [CK_DataQualityResult_RuleCode_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([RuleCode]))) > (0)),

        CONSTRAINT [CK_DataQualityResult_DiscrepancyPct]
            CHECK ([DiscrepancyPct] IS NULL OR [DiscrepancyPct] >= (0))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[DataQualityResult]')
      AND name = N'IX_DataQualityResult_BatchID_Passed'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DataQualityResult_BatchID_Passed]
        ON [ctl].[DataQualityResult] ([BatchID] ASC, [Passed] ASC, [Severity] ASC)
        INCLUDE ([RuleCode], [TargetObject], [DiscrepancyPct]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[DataQualityResult]')
      AND name = N'IX_DataQualityResult_RuleCode_CheckedAt'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DataQualityResult_RuleCode_CheckedAt]
        ON [ctl].[DataQualityResult] ([RuleCode] ASC, [CheckedAtUtc] DESC)
        INCLUDE ([Passed], [Severity], [DiscrepancyPct]);
END;
GO
