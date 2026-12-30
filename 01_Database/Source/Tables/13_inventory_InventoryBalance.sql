/*
    Inventory schema - InventoryBalance
    One current-state row per inventory lot.
    AvailableQuantity is computed; it is never independently updated.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'inventory.InventoryBalance', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.InventoryBalance
    (
        InventoryLotID       BIGINT NOT NULL,
        OnHandQuantity       DECIMAL(18,3) NOT NULL
            CONSTRAINT DF_InventoryBalance_OnHandQuantity DEFAULT (0),
        ReservedQuantity     DECIMAL(18,3) NOT NULL
            CONSTRAINT DF_InventoryBalance_ReservedQuantity DEFAULT (0),
        AvailableQuantity    AS (OnHandQuantity - ReservedQuantity) PERSISTED,
        LastMovementAtUtc    DATETIME2(3) NULL,
        CreatedAtUtc         DATETIME2(3) NOT NULL
            CONSTRAINT DF_InventoryBalance_CreatedAtUtc DEFAULT (SYSUTCDATETIME()),
        ModifiedAtUtc        DATETIME2(3) NOT NULL
            CONSTRAINT DF_InventoryBalance_ModifiedAtUtc DEFAULT (SYSUTCDATETIME()),
        RowVer               ROWVERSION NOT NULL,
        CONSTRAINT PK_InventoryBalance PRIMARY KEY CLUSTERED (InventoryLotID),
        CONSTRAINT FK_InventoryBalance_InventoryLot
            FOREIGN KEY (InventoryLotID)
            REFERENCES inventory.InventoryLot(InventoryLotID),
        CONSTRAINT CK_InventoryBalance_OnHand_NonNegative
            CHECK (OnHandQuantity >= 0),
        CONSTRAINT CK_InventoryBalance_Reserved_NonNegative
            CHECK (ReservedQuantity >= 0),
        CONSTRAINT CK_InventoryBalance_Reserved_NotAboveOnHand
            CHECK (ReservedQuantity <= OnHandQuantity)
    );
END;
GO
