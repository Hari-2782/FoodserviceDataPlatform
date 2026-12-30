/*
    Dimension DDL : [dw].[DimCarrier] (DE_FOOD_DW)
    Policy        : SCD Type 1 (RowHash BINARY(32) for change detection).
    Sentinels     : -1 = Unknown, -2 = Not Applicable / Customer Pickup
                    (seeded by 07_seed_dimension_sentinels.sql).
    Safety        : Non-destructive. Source disappearances are quarantined, never auto-deleted.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimCarrier]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimCarrier]
    (
        [CarrierKey]          INT IDENTITY(1,1) NOT NULL,
        [CarrierCode]         VARCHAR(30)       NOT NULL,
        [CarrierName]         VARCHAR(150)      NOT NULL,
        [CarrierType]         VARCHAR(25)       NOT NULL,
        [IsActive]            BIT               NOT NULL,
        [RowHash]             BINARY(32)        NOT NULL,
        [IsInferred]          BIT               NOT NULL
            CONSTRAINT [DF_DimCarrier_IsInferred] DEFAULT ((0)),
        [SourceModifiedAtUtc] DATETIME2(3)      NULL,
        [LastSeenBatchID]     BIGINT            NOT NULL,
        [CreatedAtUtc]        DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimCarrier_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]       DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_DimCarrier_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DimCarrier] PRIMARY KEY CLUSTERED ([CarrierKey] ASC),
        CONSTRAINT [UQ_DimCarrier_Code] UNIQUE NONCLUSTERED ([CarrierCode] ASC),
        CONSTRAINT [CK_DimCarrier_Code_NotBlank] CHECK (LEN(LTRIM(RTRIM([CarrierCode]))) > (0))
    );
END;
GO
