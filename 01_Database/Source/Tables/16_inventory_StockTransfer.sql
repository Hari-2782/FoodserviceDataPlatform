/*
    Inventory schema - StockTransfer
    Header records the movement between two distribution centres.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'inventory.StockTransfer', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.StockTransfer
    (
        StockTransferID          BIGINT IDENTITY(1,1) NOT NULL,
        TransferNumber           VARCHAR(40) NOT NULL,
        SourceDistributionCentreID INT NOT NULL,
        DestinationDistributionCentreID INT NOT NULL,
        TransferStatus           VARCHAR(20) NOT NULL
            CONSTRAINT DF_StockTransfer_TransferStatus DEFAULT ('Draft'),
        RequestedDate            DATE NOT NULL,
        ExpectedReceiptDate      DATE NULL,
        DispatchedAtUtc          DATETIME2(3) NULL,
        ReceivedAtUtc            DATETIME2(3) NULL,
        RequestedBy              NVARCHAR(128) NOT NULL
            CONSTRAINT DF_StockTransfer_RequestedBy DEFAULT (ORIGINAL_LOGIN()),
        CreatedAtUtc             DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockTransfer_CreatedAtUtc DEFAULT (SYSUTCDATETIME()),
        ModifiedAtUtc            DATETIME2(3) NOT NULL
            CONSTRAINT DF_StockTransfer_ModifiedAtUtc DEFAULT (SYSUTCDATETIME()),
        RowVer                   ROWVERSION NOT NULL,
        CONSTRAINT PK_StockTransfer PRIMARY KEY CLUSTERED (StockTransferID),
        CONSTRAINT UQ_StockTransfer_TransferNumber UNIQUE (TransferNumber),
        CONSTRAINT FK_StockTransfer_SourceCentre
            FOREIGN KEY (SourceDistributionCentreID)
            REFERENCES core.DistributionCentre(DistributionCentreID),
        CONSTRAINT FK_StockTransfer_DestinationCentre
            FOREIGN KEY (DestinationDistributionCentreID)
            REFERENCES core.DistributionCentre(DistributionCentreID),
        CONSTRAINT CK_StockTransfer_DifferentCentres
            CHECK (SourceDistributionCentreID <> DestinationDistributionCentreID),
        CONSTRAINT CK_StockTransfer_Status
            CHECK (TransferStatus IN
                ('Draft', 'Approved', 'InTransit', 'PartiallyReceived',
                 'Received', 'Cancelled')),
        CONSTRAINT CK_StockTransfer_ExpectedDate
            CHECK (ExpectedReceiptDate IS NULL OR ExpectedReceiptDate >= RequestedDate),
        CONSTRAINT CK_StockTransfer_DispatchDate
            CHECK
            (
                (TransferStatus IN ('InTransit', 'PartiallyReceived', 'Received')
                    AND DispatchedAtUtc IS NOT NULL)
                OR TransferStatus NOT IN ('InTransit', 'PartiallyReceived', 'Received')
            ),
        CONSTRAINT CK_StockTransfer_ReceiptDate
            CHECK
            (
                (TransferStatus = 'Received' AND ReceivedAtUtc IS NOT NULL)
                OR (TransferStatus <> 'Received' AND ReceivedAtUtc IS NULL)
            )
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'inventory.StockTransfer')
      AND name = N'IX_StockTransfer_StatusRequestedDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_StockTransfer_StatusRequestedDate
        ON inventory.StockTransfer (TransferStatus, RequestedDate)
        INCLUDE (SourceDistributionCentreID, DestinationDistributionCentreID);
END;
GO
