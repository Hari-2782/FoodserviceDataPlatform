/*
    Dimension DDL : [dw].[DimSupplier] (DE_FOOD_DW)
    Policy        : SCD Type 1 (RowHash BINARY(32) retained for future SCD2 upgradeability).
    Sentinels     : -1 = Unknown, -2 = Not Applicable (seeded by 07_seed_dimension_sentinels.sql).
    Safety        : Non-destructive. Source disappearances are quarantined, never auto-deleted.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimSupplier]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimSupplier]
    (
        [SupplierKey]     INT IDENTITY(1,1) NOT NULL,
        [SupplierCode]    VARCHAR(30)       NOT NULL,
        [SupplierName]    VARCHAR(200)      NOT NULL,
        [ContactEmail]    VARCHAR(255)      NULL,
        [Phone]           VARCHAR(30)       NULL,
        [Country]         VARCHAR(100)      NOT NULL,
        [IsActive]        BIT               NOT NULL,
        [RowHash]         BINARY(32)        NOT NULL,
        [IsInferred]      BIT               NOT NULL
            CONSTRAINT [DF_DimSupplier_IsInferred] DEFAULT ((0)),
        [SourceCreatedAt] DATETIME2(0)      NULL,
        [LastSeenBatchID] BIGINT            NOT NULL,
        [CreatedAtUtc]    DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimSupplier_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]   DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimSupplier_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DimSupplier] PRIMARY KEY CLUSTERED ([SupplierKey] ASC),
        CONSTRAINT [UQ_DimSupplier_Code] UNIQUE NONCLUSTERED ([SupplierCode] ASC),
        CONSTRAINT [CK_DimSupplier_Code_NotBlank] CHECK (LEN(LTRIM(RTRIM([SupplierCode]))) > (0))
    );
END;
GO
