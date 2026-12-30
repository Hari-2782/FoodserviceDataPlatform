/*
    Dimension DDL : [dw].[DimDistributionCentre] (DE_FOOD_DW)
    Policy        : SCD Type 1 (RowHash BINARY(32) for change detection).
    Sentinels     : -1 = Unknown, -2 = Not Applicable (seeded by 07_seed_dimension_sentinels.sql).
    Safety        : Non-destructive. Source disappearances are quarantined, never auto-deleted.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimDistributionCentre]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimDistributionCentre]
    (
        [DistributionCentreKey] INT IDENTITY(1,1) NOT NULL,
        [CentreCode]            VARCHAR(20)       NOT NULL,
        [CentreName]            VARCHAR(150)      NOT NULL,
        [City]                  VARCHAR(100)      NOT NULL,
        [Province]              VARCHAR(100)      NOT NULL,
        [Country]               VARCHAR(100)      NOT NULL,
        [IsActive]              BIT               NOT NULL,
        [RowHash]               BINARY(32)        NOT NULL,
        [IsInferred]            BIT               NOT NULL
            CONSTRAINT [DF_DimDC_IsInferred] DEFAULT ((0)),
        [SourceCreatedAt]       DATETIME2(0)      NULL,
        [LastSeenBatchID]       BIGINT            NOT NULL,
        [CreatedAtUtc]          DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimDC_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]         DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimDC_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DimDistributionCentre] PRIMARY KEY CLUSTERED ([DistributionCentreKey] ASC),
        CONSTRAINT [UQ_DimDistributionCentre_Code] UNIQUE NONCLUSTERED ([CentreCode] ASC),
        CONSTRAINT [CK_DimDC_Code_NotBlank] CHECK (LEN(LTRIM(RTRIM([CentreCode]))) > (0))
    );
END;
GO
