/*
    Inventory schema - StockAdjustment
    One adjustment document represents one lot-level quantity correction.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'inventory.StockAdjustment', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.StockAdjustment
    (
        StockAdjustmentID BIGINT IDENTITY(1,1) NOT NULL,
        AdjustmentNumber  VARCHAR(40) NOT NULL,
        InventoryLotID    BIGINT NOT NULL,
        AdjustmentQuantity DECIMAL(18,3) NOT NULL,
        ReasonCode        VARCHAR(30) NOT NULL,
        ReasonDescription NVARCHAR(300) NULL,
        AdjustmentStatus  VARCHAR(20) NOT NULL
            CONSTRAINT DF_StockAdjustment_AdjustmentStatus DEFAULT ('Draft'),
        RequestedBy       NVARCHAR(128) NOT NULL
            CONSTRAINT DF_StockAdjustment_RequestedBy DEFAULT (ORIGINAL_LOGIN()),
        RequestedAtUtc    DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockAdjustment_RequestedAtUtc DEFAULT (SYSUTCDATETIME()),
        ApprovedBy        NVARCHAR(128) NULL,
        ApprovedAtUtc     DATETIME2(3) NULL,
        PostedAtUtc       DATETIME2(3) NULL,
        CreatedAtUtc      DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockAdjustment_CreatedAtUtc DEFAULT (SYSUTCDATETIME()),
        ModifiedAtUtc     DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockAdjustment_ModifiedAtUtc DEFAULT (SYSUTCDATETIME()),
        RowVer            ROWVERSION NOT NULL,
        CONSTRAINT PK_StockAdjustment PRIMARY KEY CLUSTERED (StockAdjustmentID),
        CONSTRAINT FK_StockAdjustment_InventoryLot
            FOREIGN KEY (InventoryLotID)
            REFERENCES inventory.InventoryLot(InventoryLotID),
        CONSTRAINT UQ_StockAdjustment_AdjustmentNumber UNIQUE (AdjustmentNumber),
        CONSTRAINT CK_StockAdjustment_QuantityNonZero
            CHECK (AdjustmentQuantity <> 0),
        CONSTRAINT CK_StockAdjustment_ReasonCode
            CHECK (LEN(LTRIM(RTRIM(ReasonCode))) > 0),
        CONSTRAINT CK_StockAdjustment_Status
            CHECK (AdjustmentStatus IN
                ('Draft', 'Submitted', 'Approved', 'Rejected', 'Posted', 'Cancelled')),
        CONSTRAINT CK_StockAdjustment_ApprovalFields
            CHECK
            (
                (AdjustmentStatus IN ('Approved', 'Posted')
                    AND ApprovedBy IS NOT NULL AND ApprovedAtUtc IS NOT NULL)
                OR AdjustmentStatus NOT IN ('Approved', 'Posted')
            ),
        CONSTRAINT CK_StockAdjustment_PostedAt
            CHECK
            (
                (AdjustmentStatus = 'Posted' AND PostedAtUtc IS NOT NULL)
                OR (AdjustmentStatus <> 'Posted' AND PostedAtUtc IS NULL)
            )
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.StockAdjustment')
      AND name = N'IX_StockAdjustment_StatusRequestedAt'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_StockAdjustment_StatusRequestedAt
        ON inventory.StockAdjustment (AdjustmentStatus, RequestedAtUtc)
        INCLUDE (InventoryLotID, AdjustmentQuantity, ReasonCode);
END;
GO
