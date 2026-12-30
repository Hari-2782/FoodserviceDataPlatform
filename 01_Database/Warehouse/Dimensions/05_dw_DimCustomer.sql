/*
    Dimension DDL : [dw].[DimCustomer] (DE_FOOD_DW)
    Policy        : Hybrid SCD Type 1 + Type 2.
                    - SCD Type 1 (RowHashScd1 — updated in place across versions):
                      CustomerName, Email, Phone.
                    - SCD Type 2 (RowHashScd2 — expires current row & inserts new version):
                      CustomerType, City, Province, HomeCentreCode, HomeCentreName, IsActive.
    Versioning    : Baseline rows seed EffectiveFromUtc = '1900-01-01T00:00:00.000'.
                    Current rows have EffectiveToUtc = '9999-12-31T23:59:59.999' and IsCurrent = 1.
                    Filtered unique index enforces at most one current version per CustomerCode.
    Sentinels     : -1 = Unknown, -2 = Not Applicable (seeded by 07_seed_dimension_sentinels.sql).
    Safety        : Non-destructive. Source disappearances are quarantined, never auto-deleted.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimCustomer]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimCustomer]
    (
        [CustomerKey]      BIGINT IDENTITY(1,1) NOT NULL,
        [CustomerCode]     VARCHAR(30)          NOT NULL,
        /* SCD Type 1 attributes */
        [CustomerName]     VARCHAR(200)         NOT NULL,
        [Email]            VARCHAR(255)         NULL,
        [Phone]            VARCHAR(30)          NULL,
        /* SCD Type 2 attributes */
        [CustomerType]     VARCHAR(30)          NOT NULL,
        [City]             VARCHAR(100)         NOT NULL,
        [Province]         VARCHAR(100)         NOT NULL,
        [HomeCentreCode]   VARCHAR(20)          NOT NULL,
        [HomeCentreName]   VARCHAR(150)         NOT NULL,
        [IsActive]         BIT                  NOT NULL,
        /* Hashing & versioning */
        [RowHashScd1]      BINARY(32)           NOT NULL,
        [RowHashScd2]      BINARY(32)           NOT NULL,
        [EffectiveFromUtc] DATETIME2(3)         NOT NULL,
        [EffectiveToUtc]   DATETIME2(3)         NOT NULL,
        [IsCurrent]        BIT                  NOT NULL
            CONSTRAINT [DF_DimCustomer_IsCurrent] DEFAULT ((1)),
        [IsInferred]       BIT                  NOT NULL
            CONSTRAINT [DF_DimCustomer_IsInferred] DEFAULT ((0)),
        [SourceCreatedAt]  DATETIME2(0)         NULL,
        [LastSeenBatchID]  BIGINT               NOT NULL,
        [CreatedAtUtc]     DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DimCustomer_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]    DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DimCustomer_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DimCustomer] PRIMARY KEY CLUSTERED ([CustomerKey] ASC),
        CONSTRAINT [CK_DimCustomer_Code_NotBlank] CHECK (LEN(LTRIM(RTRIM([CustomerCode]))) > (0)),
        CONSTRAINT [CK_DimCustomer_EffectiveRange] CHECK ([EffectiveToUtc] > [EffectiveFromUtc])
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[DimCustomer]') AND name = N'IX_DimCustomer_Code_Current')
    CREATE UNIQUE NONCLUSTERED INDEX [IX_DimCustomer_Code_Current]
        ON [dw].[DimCustomer] ([CustomerCode] ASC)
        WHERE [IsCurrent] = (1);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[DimCustomer]') AND name = N'IX_DimCustomer_Code_Effective')
    CREATE NONCLUSTERED INDEX [IX_DimCustomer_Code_Effective]
        ON [dw].[DimCustomer] ([CustomerCode] ASC, [EffectiveFromUtc] ASC, [EffectiveToUtc] ASC)
        INCLUDE ([CustomerKey], [IsCurrent], [IsInferred]);
GO
