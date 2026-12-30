/*
    Dimension DDL : [dw].[DimProduct] (DE_FOOD_DW)
    Policy        : SCD Type 2.
                    Tracked attributes (RowHash SHA-256): ProductName, flattened category
                    hierarchy (CategoryCode/Name, ParentCategoryCode/Name), PrimarySupplierCode/Name,
                    UnitOfMeasure, UnitCost/UnitPrice (widened DECIMAL(19,4)), IsPerishable, IsActive.
    Versioning    : Baseline rows seed EffectiveFromUtc = '1900-01-01T00:00:00.000'.
                    Current rows have EffectiveToUtc = '9999-12-31T23:59:59.999' and IsCurrent = 1.
                    Filtered unique index enforces at most one current version per ProductCode.
    Sentinels     : -1 = Unknown, -2 = Not Applicable (seeded by 07_seed_dimension_sentinels.sql).
    Safety        : Non-destructive. Source disappearances are quarantined, never auto-deleted.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimProduct]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimProduct]
    (
        [ProductKey]          INT IDENTITY(1,1) NOT NULL,
        [ProductCode]         VARCHAR(30)       NOT NULL,
        [ProductName]         VARCHAR(200)      NOT NULL,
        [CategoryCode]        VARCHAR(30)       NOT NULL,
        [CategoryName]        VARCHAR(100)      NOT NULL,
        [ParentCategoryCode]  VARCHAR(30)       NOT NULL,
        [ParentCategoryName]  VARCHAR(100)      NOT NULL,
        [PrimarySupplierCode] VARCHAR(30)       NOT NULL,
        [PrimarySupplierName] VARCHAR(200)      NOT NULL,
        [UnitOfMeasure]       VARCHAR(20)       NOT NULL,
        [UnitCost]            DECIMAL(19,4)     NOT NULL,
        [UnitPrice]           DECIMAL(19,4)     NOT NULL,
        [IsPerishable]        BIT               NOT NULL,
        [IsActive]            BIT               NOT NULL,
        [RowHash]             BINARY(32)        NOT NULL,
        [EffectiveFromUtc]    DATETIME2(3)      NOT NULL,
        [EffectiveToUtc]      DATETIME2(3)      NOT NULL,
        [IsCurrent]           BIT               NOT NULL
            CONSTRAINT [DF_DimProduct_IsCurrent] DEFAULT ((1)),
        [IsInferred]          BIT               NOT NULL
            CONSTRAINT [DF_DimProduct_IsInferred] DEFAULT ((0)),
        [SourceCreatedAt]     DATETIME2(0)      NULL,
        [LastSeenBatchID]     BIGINT            NOT NULL,
        [CreatedAtUtc]        DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimProduct_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]       DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimProduct_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DimProduct] PRIMARY KEY CLUSTERED ([ProductKey] ASC),
        CONSTRAINT [CK_DimProduct_Code_NotBlank] CHECK (LEN(LTRIM(RTRIM([ProductCode]))) > (0)),
        CONSTRAINT [CK_DimProduct_UnitCost_NonNeg] CHECK ([UnitCost] >= (0)),
        CONSTRAINT [CK_DimProduct_UnitPrice_NonNeg] CHECK ([UnitPrice] >= (0)),
        CONSTRAINT [CK_DimProduct_EffectiveRange] CHECK ([EffectiveToUtc] > [EffectiveFromUtc])
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[DimProduct]') AND name = N'IX_DimProduct_Code_Current')
    CREATE UNIQUE NONCLUSTERED INDEX [IX_DimProduct_Code_Current]
        ON [dw].[DimProduct] ([ProductCode] ASC)
        WHERE [IsCurrent] = (1);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[DimProduct]') AND name = N'IX_DimProduct_Code_Effective')
    CREATE NONCLUSTERED INDEX [IX_DimProduct_Code_Effective]
        ON [dw].[DimProduct] ([ProductCode] ASC, [EffectiveFromUtc] ASC, [EffectiveToUtc] ASC)
        INCLUDE ([ProductKey], [IsCurrent], [IsInferred]);
GO
