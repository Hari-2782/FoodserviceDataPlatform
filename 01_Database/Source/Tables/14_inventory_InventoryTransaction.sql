/*
    Inventory schema - InventoryTransaction
    Append-only stock movement ledger. QuantityChange is signed:
      positive = inbound; negative = outbound.
    Posting procedures must insert ledger and update balance in one transaction.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'inventory.InventoryTransaction', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.InventoryTransaction
    (
        InventoryTransactionID BIGINT IDENTITY(1,1) NOT NULL,
        InventoryLotID         BIGINT NOT NULL,
        MovementType           VARCHAR(30) NOT NULL,
        QuantityChange         DECIMAL(18,3) NOT NULL,
        SourceDocumentType     VARCHAR(30) NOT NULL,
        SourceDocumentID       BIGINT NOT NULL,
        SourceDocumentLineID   BIGINT NULL,
        PostingReference       VARCHAR(120) NOT NULL,
        OccurredAtUtc          DATETIME2(3) NOT NULL,
        PostedAtUtc            DATETIME2(3) NOT NULL
            CONSTRAINT DF_InventoryTransaction_PostedAtUtc DEFAULT (SYSUTCDATETIME()),
        CreatedBy              NVARCHAR(128) NOT NULL
            CONSTRAINT DF_InventoryTransaction_CreatedBy DEFAULT (ORIGINAL_LOGIN()),
        Notes                  NVARCHAR(500) NULL,
        CONSTRAINT PK_InventoryTransaction
            PRIMARY KEY CLUSTERED (InventoryTransactionID),
        CONSTRAINT FK_InventoryTransaction_InventoryLot
            FOREIGN KEY (InventoryLotID)
            REFERENCES inventory.InventoryLot(InventoryLotID),
        CONSTRAINT UQ_InventoryTransaction_PostingReference
            UNIQUE (PostingReference),
        CONSTRAINT CK_InventoryTransaction_MovementType
            CHECK (MovementType IN
                ('Receipt', 'SalesFulfilment', 'AdjustmentIncrease',
                 'AdjustmentDecrease', 'TransferDispatch', 'TransferReceipt')),
        CONSTRAINT CK_InventoryTransaction_SourceDocumentType
            CHECK (SourceDocumentType IN
                ('PurchaseReceipt', 'SalesOrder', 'StockAdjustment', 'StockTransfer')),
        CONSTRAINT CK_InventoryTransaction_QuantityNonZero
            CHECK (QuantityChange <> 0),
        CONSTRAINT CK_InventoryTransaction_MovementSign
            CHECK
            (
                (MovementType IN ('Receipt', 'AdjustmentIncrease', 'TransferReceipt')
                    AND QuantityChange > 0)
                OR
                (MovementType IN ('SalesFulfilment', 'AdjustmentDecrease', 'TransferDispatch')
                    AND QuantityChange < 0)
            ),
        CONSTRAINT CK_InventoryTransaction_SourceLine
            CHECK (SourceDocumentID > 0
                AND (SourceDocumentLineID IS NULL OR SourceDocumentLineID > 0)),
        CONSTRAINT CK_InventoryTransaction_PostingReference
            CHECK (LEN(LTRIM(RTRIM(PostingReference))) > 0)
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.InventoryTransaction')
      AND name = N'IX_InventoryTransaction_LotPostedAt'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_InventoryTransaction_LotPostedAt
        ON inventory.InventoryTransaction (InventoryLotID, PostedAtUtc)
        INCLUDE (MovementType, QuantityChange, SourceDocumentType,
                 SourceDocumentID, SourceDocumentLineID);
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.InventoryTransaction')
      AND name = N'IX_InventoryTransaction_SourceDocument'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_InventoryTransaction_SourceDocument
        ON inventory.InventoryTransaction
            (SourceDocumentType, SourceDocumentID, SourceDocumentLineID);
END;
GO

/*
    Append-only protection is intentionally enforced through permissions and
    posting procedures in the security/deployment phase. Do not add a trigger
    that blocks legitimate maintenance or controlled archival operations.
*/
