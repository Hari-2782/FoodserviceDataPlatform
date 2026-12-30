/*
    Table DDL    : [ctl].[RejectQuarantine]
    Database     : DE_FOOD_CONTROL
    Deploy Order : 5 of 5 (depends on [ctl].[BatchRun])
    Purpose      : Preserves rejected, duplicate, orphan, late-arriving, and disappeared core
                   records without silent loss or mandatory JSON pre-parsing.
    Payload Model:
        - 'Json'        : Valid JSON stored inline in [PayloadJson] (ISJSON = 1).
        - 'RawText'     : Malformed JSON, CSV, or raw text preserved verbatim in [RawPayload].
        - 'ExternalUri' : Oversized payloads (> 1 MB recommended threshold) persisted outside
                          the database (e.g., 03_Data/Archive/) and referenced via [PayloadUri].
        Exactly one storage column is populated, matching [PayloadFormat].
    Safety       : Non-destructive. Creates table and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[ctl].[RejectQuarantine]', N'U') IS NULL
BEGIN
    CREATE TABLE [ctl].[RejectQuarantine]
    (
        [QuarantineID]     BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]          BIGINT               NOT NULL,
        [SourceTable]      VARCHAR(128)         NOT NULL,
        [BusinessKey]      VARCHAR(200)         NOT NULL,
        [IssueType]        VARCHAR(30)          NOT NULL,
        [Severity]         VARCHAR(15)          NOT NULL,
        [Reason]           NVARCHAR(500)        NOT NULL,
        [PayloadFormat]    VARCHAR(20)          NOT NULL
            CONSTRAINT [DF_RejectQuarantine_PayloadFormat] DEFAULT ('Json'),
        [PayloadJson]      NVARCHAR(MAX)        NULL,
        [RawPayload]       NVARCHAR(MAX)        NULL,
        [PayloadUri]       NVARCHAR(500)        NULL,
        [ResolutionStatus] VARCHAR(20)          NOT NULL
            CONSTRAINT [DF_RejectQuarantine_ResolutionStatus] DEFAULT ('Open'),
        [ResolutionNotes]  NVARCHAR(500)        NULL,
        [CreatedAtUtc]     DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_RejectQuarantine_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ResolvedAtUtc]    DATETIME2(3)         NULL,
        [ResolvedBy]       NVARCHAR(128)        NULL,

        CONSTRAINT [PK_RejectQuarantine]
            PRIMARY KEY CLUSTERED ([QuarantineID] ASC),

        CONSTRAINT [FK_RejectQuarantine_BatchRun]
            FOREIGN KEY ([BatchID])
            REFERENCES [ctl].[BatchRun] ([BatchID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_RejectQuarantine_IssueType]
            CHECK ([IssueType] IN ('DqViolation', 'CoreDisappearance', 'OrphanFk', 'DuplicateKey', 'LateArriving')),

        CONSTRAINT [CK_RejectQuarantine_Severity]
            CHECK ([Severity] IN ('Warning', 'Error', 'Critical')),

        CONSTRAINT [CK_RejectQuarantine_PayloadFormat]
            CHECK ([PayloadFormat] IN ('Json', 'RawText', 'ExternalUri')),

        CONSTRAINT [CK_RejectQuarantine_PayloadJson]
            CHECK ([PayloadJson] IS NULL OR ISJSON([PayloadJson]) = (1)),

        CONSTRAINT [CK_RejectQuarantine_PayloadStorage]
            CHECK (
                ([PayloadFormat] = 'Json'
                    AND [PayloadJson] IS NOT NULL
                    AND [RawPayload] IS NULL
                    AND [PayloadUri] IS NULL)
                OR ([PayloadFormat] = 'RawText'
                    AND [RawPayload] IS NOT NULL
                    AND [PayloadJson] IS NULL
                    AND [PayloadUri] IS NULL)
                OR ([PayloadFormat] = 'ExternalUri'
                    AND [PayloadUri] IS NOT NULL
                    AND LEN(LTRIM(RTRIM([PayloadUri]))) > (0)
                    AND [PayloadJson] IS NULL
                    AND [RawPayload] IS NULL)
            ),

        CONSTRAINT [CK_RejectQuarantine_ResolutionStatus]
            CHECK ([ResolutionStatus] IN ('Open', 'Resolved', 'Ignored')),

        CONSTRAINT [CK_RejectQuarantine_ResolutionTime]
            CHECK (
                ([ResolutionStatus] = 'Open' AND [ResolvedAtUtc] IS NULL AND [ResolvedBy] IS NULL)
                OR ([ResolutionStatus] IN ('Resolved', 'Ignored')
                    AND [ResolvedAtUtc] IS NOT NULL
                    AND [ResolvedAtUtc] >= [CreatedAtUtc]
                    AND [ResolvedBy] IS NOT NULL
                    AND LEN(LTRIM(RTRIM([ResolvedBy]))) > (0))
            )
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[RejectQuarantine]')
      AND name = N'IX_RejectQuarantine_Status_CreatedAt'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_RejectQuarantine_Status_CreatedAt]
        ON [ctl].[RejectQuarantine] ([ResolutionStatus] ASC, [CreatedAtUtc] DESC)
        INCLUDE ([SourceTable], [IssueType], [Severity], [BusinessKey], [PayloadFormat]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[ctl].[RejectQuarantine]')
      AND name = N'IX_RejectQuarantine_BatchID_IssueType'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_RejectQuarantine_BatchID_IssueType]
        ON [ctl].[RejectQuarantine] ([BatchID] ASC, [IssueType] ASC)
        INCLUDE ([SourceTable], [Severity], [ResolutionStatus], [PayloadFormat]);
END;
GO
