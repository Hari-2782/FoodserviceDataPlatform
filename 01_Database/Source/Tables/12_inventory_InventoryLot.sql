/*
    Inventory schema - InventoryLot
    Target: DE_FOOD_SOURCE_DEV
    Purpose: Product/centre lot identity and expiry traceability.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF SCHEMA_ID(N'inventory') IS NULL
    EXEC(N'CREATE SCHEMA inventory AUTHORIZATION dbo;');
GO

IF OBJECT_ID(N'inventory.InventoryLot', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.InventoryLot
    (
        InventoryLotID       BIGINT IDENTITY(1,1) NOT NULL,
        ProductID            INT NOT NULL,
        DistributionCentreID INT NOT NULL,
        LotNumber            VARCHAR(80) NOT NULL,
        ExpiryDate           DATE NULL,
        IsSystemGenerated    BIT NOT NULL
            CONSTRAINT DF_InventoryLot_IsSystemGenerated DEFAULT (0),
        CreatedAtUtc         DATETIME2(3) NOT NULL
            CONSTRAINT DF_InventoryLot_CreatedAtUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_InventoryLot PRIMARY KEY CLUSTERED (InventoryLotID),
        CONSTRAINT FK_InventoryLot_Product
            FOREIGN KEY (ProductID) REFERENCES core.Product(ProductID),
        CONSTRAINT FK_InventoryLot_DistributionCentre
            FOREIGN KEY (DistributionCentreID)
            REFERENCES core.DistributionCentre(DistributionCentreID),
        CONSTRAINT UQ_InventoryLot_ProductCentreLot
            UNIQUE (ProductID, DistributionCentreID, LotNumber),
        CONSTRAINT CK_InventoryLot_LotNumber_NotBlank
            CHECK (LEN(LTRIM(RTRIM(LotNumber))) > 0)
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.InventoryLot')
      AND name = N'IX_InventoryLot_CentreProductExpiry'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_InventoryLot_CentreProductExpiry
        ON inventory.InventoryLot
        (DistributionCentreID, ProductID, ExpiryDate)
        INCLUDE (LotNumber, IsSystemGenerated);
END;
GO
