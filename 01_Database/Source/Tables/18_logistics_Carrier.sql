/*
    Table DDL    : [logistics].[Carrier]
    Deploy Order : 1 of 5 (no outgoing foreign keys)
    Safety       : Non-destructive. Creates schema/table only if they do not exist.
    Conventions  : Explicit deterministic constraint names; DATETIME2(3) UTC audit; ROWVERSION.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF SCHEMA_ID(N'logistics') IS NULL
    EXEC(N'CREATE SCHEMA [logistics] AUTHORIZATION [dbo];');
GO

IF OBJECT_ID(N'[logistics].[Carrier]', N'U') IS NULL
BEGIN
    CREATE TABLE [logistics].[Carrier]
    (
        [CarrierID]     INT IDENTITY(1,1) NOT NULL,
        [CarrierCode]   VARCHAR(30)       NOT NULL,
        [CarrierName]   VARCHAR(150)      NOT NULL,
        [CarrierType]   VARCHAR(25)       NOT NULL
            CONSTRAINT [DF_Carrier_CarrierType] DEFAULT ('InternalFleet'),
        [IsActive]      BIT               NOT NULL
            CONSTRAINT [DF_Carrier_IsActive] DEFAULT ((1)),
        [CreatedAtUtc]  DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Carrier_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc] DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Carrier_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]        ROWVERSION        NOT NULL,

        CONSTRAINT [PK_Carrier]
            PRIMARY KEY CLUSTERED ([CarrierID] ASC),

        CONSTRAINT [UQ_Carrier_Code]
            UNIQUE NONCLUSTERED ([CarrierCode] ASC),

        CONSTRAINT [CK_Carrier_Code_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([CarrierCode]))) > (0)),

        CONSTRAINT [CK_Carrier_Name_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([CarrierName]))) > (0)),

        CONSTRAINT [CK_Carrier_CarrierType]
            CHECK ([CarrierType] IN ('InternalFleet', 'ThirdParty', 'CustomerPickup'))
    );
END;
GO
