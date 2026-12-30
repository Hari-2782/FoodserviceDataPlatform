/*
    Table DDL    : [logistics].[Vehicle]
    Deploy Order : 2 of 5 (depends on [logistics].[Carrier], [core].[DistributionCentre])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Conventions  : Explicit deterministic constraint names; DATETIME2(3) UTC audit; ROWVERSION.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[logistics].[Vehicle]', N'U') IS NULL
BEGIN
    CREATE TABLE [logistics].[Vehicle]
    (
        [VehicleID]            INT IDENTITY(1,1) NOT NULL,
        [VehicleCode]          VARCHAR(30)       NOT NULL,
        [CarrierID]            INT               NOT NULL,
        [DistributionCentreID] INT               NOT NULL,
        [VehicleType]          VARCHAR(25)       NOT NULL
            CONSTRAINT [DF_Vehicle_VehicleType] DEFAULT ('Refrigerated'),
        [MaxPayloadKg]         DECIMAL(10,2)     NOT NULL,
        [IsActive]             BIT               NOT NULL
            CONSTRAINT [DF_Vehicle_IsActive] DEFAULT ((1)),
        [CreatedAtUtc]         DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Vehicle_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]        DATETIME2(3)      NOT NULL
            CONSTRAINT [DF_Vehicle_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]               ROWVERSION        NOT NULL,

        CONSTRAINT [PK_Vehicle]
            PRIMARY KEY CLUSTERED ([VehicleID] ASC),

        CONSTRAINT [UQ_Vehicle_Code]
            UNIQUE NONCLUSTERED ([VehicleCode] ASC),

        CONSTRAINT [UQ_Vehicle_VehicleCarrier]
            UNIQUE NONCLUSTERED ([VehicleID] ASC, [CarrierID] ASC),

        CONSTRAINT [FK_Vehicle_Carrier]
            FOREIGN KEY ([CarrierID])
            REFERENCES [logistics].[Carrier] ([CarrierID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Vehicle_DistributionCentre]
            FOREIGN KEY ([DistributionCentreID])
            REFERENCES [core].[DistributionCentre] ([DistributionCentreID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_Vehicle_Code_NotBlank]
            CHECK (LEN(LTRIM(RTRIM([VehicleCode]))) > (0)),

        CONSTRAINT [CK_Vehicle_VehicleType]
            CHECK ([VehicleType] IN ('Dry', 'Refrigerated', 'Frozen', 'MultiTemp')),

        CONSTRAINT [CK_Vehicle_MaxPayloadKg]
            CHECK ([MaxPayloadKg] > (0))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[Vehicle]')
      AND name = N'IX_Vehicle_CarrierID_CentreID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Vehicle_CarrierID_CentreID]
        ON [logistics].[Vehicle] ([CarrierID] ASC, [DistributionCentreID] ASC)
        INCLUDE ([VehicleType], [IsActive]);
END;
GO
