/*
    Table DDL    : [procurement].[PurchaseReceiptLine]
    Deploy Order : 4 of 4 (depends on [procurement].[PurchaseReceipt], [procurement].[PurchaseOrderLine])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Integrity    : Uses TWO composite foreign keys to guarantee mathematically that every receipt
                   line references a PurchaseOrderLine belonging to the exact same PurchaseOrderID
                   as its parent PurchaseReceipt header.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[procurement].[PurchaseReceiptLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [procurement].[PurchaseReceiptLine]
    (
        [PurchaseReceiptLineID] BIGINT IDENTITY(1,1) NOT NULL,
        [PurchaseReceiptID]     BIGINT               NOT NULL,
        [PurchaseOrderID]       BIGINT               NOT NULL,
        [PurchaseOrderLineID]   BIGINT               NOT NULL,
        [LineNumber]            INT                  NOT NULL,
        [SourceSystemCode]      VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_PurchaseReceiptLine_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceReceiptLineID]   VARCHAR(60)          NOT NULL,
        [ReceivedQuantity]      DECIMAL(18,3)        NOT NULL,
        [AcceptedQuantity]      DECIMAL(18,3)        NOT NULL,
        [RejectedQuantity]      DECIMAL(18,3)        NOT NULL,
        [RejectionReason]       VARCHAR(200)         NULL,
        [LotNumber]             VARCHAR(50)          NULL,
        [ExpiryDate]            DATE                 NULL,
        [IsDeleted]             BIT                  NOT NULL
            CONSTRAINT [DF_PurchaseReceiptLine_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]          DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseReceiptLine_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseReceiptLine_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]                ROWVERSION           NOT NULL,

        CONSTRAINT [PK_PurchaseReceiptLine]
            PRIMARY KEY CLUSTERED ([PurchaseReceiptLineID] ASC),

        CONSTRAINT [UQ_PurchaseReceiptLine_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceReceiptLineID] ASC),

        CONSTRAINT [UQ_PurchaseReceiptLine_ReceiptLineNumber]
            UNIQUE NONCLUSTERED ([PurchaseReceiptID] ASC, [LineNumber] ASC),

        CONSTRAINT [FK_PurchaseReceiptLine_ReceiptOrder]
            FOREIGN KEY ([PurchaseReceiptID], [PurchaseOrderID])
            REFERENCES [procurement].[PurchaseReceipt] ([PurchaseReceiptID], [PurchaseOrderID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_PurchaseReceiptLine_OrderLine]
            FOREIGN KEY ([PurchaseOrderID], [PurchaseOrderLineID])
            REFERENCES [procurement].[PurchaseOrderLine] ([PurchaseOrderID], [PurchaseOrderLineID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_PurchaseReceiptLine_LineNumber]
            CHECK ([LineNumber] > (0)),

        CONSTRAINT [CK_PurchaseReceiptLine_ReceivedQuantity]
            CHECK ([ReceivedQuantity] > (0)),

        CONSTRAINT [CK_PurchaseReceiptLine_AcceptedQuantity]
            CHECK ([AcceptedQuantity] >= (0)),

        CONSTRAINT [CK_PurchaseReceiptLine_RejectedQuantity]
            CHECK ([RejectedQuantity] >= (0)),

        CONSTRAINT [CK_PurchaseReceiptLine_QuantityBalance]
            CHECK ([ReceivedQuantity] = [AcceptedQuantity] + [RejectedQuantity])
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseReceiptLine]')
      AND name = N'IX_PurchaseReceiptLine_PurchaseOrderLineID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseReceiptLine_PurchaseOrderLineID]
        ON [procurement].[PurchaseReceiptLine] ([PurchaseOrderLineID] ASC)
        INCLUDE ([AcceptedQuantity], [RejectedQuantity], [ReceivedQuantity]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseReceiptLine]')
      AND name = N'IX_PurchaseReceiptLine_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseReceiptLine_ModifiedAtUtc]
        ON [procurement].[PurchaseReceiptLine] ([ModifiedAtUtc] ASC, [PurchaseReceiptLineID] ASC);
END;
GO
