/*
    Inventory schema - StockTransferLine
    A line tracks one source lot and the destination lot created/identified
    when the goods are received at the destination centre.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'inventory.StockTransferLine', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.StockTransferLine
    (
        StockTransferLineID       BIGINT IDENTITY(1,1) NOT NULL,
        StockTransferID           BIGINT NOT NULL,
        LineNumber                INT NOT NULL,
        SourceInventoryLotID      BIGINT NOT NULL,
        DestinationInventoryLotID BIGINT NULL,
        RequestedQuantity         DECIMAL(18,3) NOT NULL,
        ShippedQuantity           DECIMAL(18,3) NOT NULL
            CONSTRAINT DF_StockTransferLine_ShippedQuantity DEFAULT (0),
        ReceivedQuantity          DECIMAL(18,3) NOT NULL
            CONSTRAINT DF_StockTransferLine_ReceivedQuantity DEFAULT (0),
        CreatedAtUtc              DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockTransferLine_CreatedAtUtc DEFAULT (SYSUTCDATETIME()),
        ModifiedAtUtc             DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockTransferLine_ModifiedAtUtc DEFAULT (SYSUTCDATETIME()),
        RowVer                    ROWVERSION NOT NULL,
        CONSTRAINT PK_StockTransferLine PRIMARY KEY CLUSTERED (StockTransferLineID),
        CONSTRAINT FK_StockTransferLine_StockTransfer
            FOREIGN KEY (StockTransferID)
            REFERENCES inventory.StockTransfer(StockTransferID),
        CONSTRAINT FK_StockTransferLine_SourceLot
            FOREIGN KEY (SourceInventoryLotID)
            REFERENCES inventory.InventoryLot(InventoryLotID),
        CONSTRAINT FK_StockTransferLine_DestinationLot
            FOREIGN KEY (DestinationInventoryLotID)
            REFERENCES inventory.InventoryLot(InventoryLotID),
        CONSTRAINT UQ_StockTransferLine_TransferLine
            UNIQUE (StockTransferID, LineNumber),
        CONSTRAINT CK_StockTransferLine_LineNumber CHECK (LineNumber > 0),
        CONSTRAINT CK_StockTransferLine_RequestedQuantity CHECK (RequestedQuantity > 0),
        CONSTRAINT CK_StockTransferLine_ShippedQuantity
            CHECK (ShippedQuantity >= 0 AND ShippedQuantity <= RequestedQuantity),
        CONSTRAINT CK_StockTransferLine_ReceivedQuantity
            CHECK (ReceivedQuantity >= 0 AND ReceivedQuantity <= ShippedQuantity),
        CONSTRAINT CK_StockTransferLine_DestinationLotOnReceipt
            CHECK (ReceivedQuantity = 0 OR DestinationInventoryLotID IS NOT NULL)
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.StockTransferLine')
      AND name = N'IX_StockTransferLine_SourceLot'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_StockTransferLine_SourceLot
        ON inventory.StockTransferLine (SourceInventoryLotID)
        INCLUDE (StockTransferID, RequestedQuantity, ShippedQuantity, ReceivedQuantity);
END;
GO
