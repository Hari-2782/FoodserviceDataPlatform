/*
    Table DDL    : [procurement].[PurchaseReceipt]
    Deploy Order : 3 of 4 (depends on [procurement].[PurchaseOrder])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Note         : Includes UQ_PurchaseReceipt_ReceiptAndOrder (PurchaseReceiptID, PurchaseOrderID)
                   so [procurement].[PurchaseReceiptLine] can enforce cross-table order consistency
                   via a composite foreign key.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[procurement].[PurchaseReceipt]', N'U') IS NULL
BEGIN
    CREATE TABLE [procurement].[PurchaseReceipt]
    (
        [PurchaseReceiptID]    BIGINT IDENTITY(1,1) NOT NULL,
        [SourceSystemCode]     VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_PurchaseReceipt_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceReceiptID]      VARCHAR(50)          NOT NULL,
        [ReceiptNumber]        VARCHAR(40)          NOT NULL,
        [PurchaseOrderID]      BIGINT               NOT NULL,
        [ReceiptDate]          DATE                 NOT NULL,
        [SupplierDeliveryNote] VARCHAR(60)          NULL,
        [ReceiptStatus]        VARCHAR(20)          NOT NULL
            CONSTRAINT [DF_PurchaseReceipt_ReceiptStatus] DEFAULT ('Received'),
        [IsDeleted]            BIT                  NOT NULL
            CONSTRAINT [DF_PurchaseReceipt_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseReceipt_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseReceipt_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]               ROWVERSION           NOT NULL,

        CONSTRAINT [PK_PurchaseReceipt]
            PRIMARY KEY CLUSTERED ([PurchaseReceiptID] ASC),

        CONSTRAINT [UQ_PurchaseReceipt_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceReceiptID] ASC),

        CONSTRAINT [UQ_PurchaseReceipt_Number]
            UNIQUE NONCLUSTERED ([ReceiptNumber] ASC),

        CONSTRAINT [UQ_PurchaseReceipt_ReceiptAndOrder]
            UNIQUE NONCLUSTERED ([PurchaseReceiptID] ASC, [PurchaseOrderID] ASC),

        CONSTRAINT [FK_PurchaseReceipt_PurchaseOrder]
            FOREIGN KEY ([PurchaseOrderID])
            REFERENCES [procurement].[PurchaseOrder] ([PurchaseOrderID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_PurchaseReceipt_ReceiptStatus]
            CHECK ([ReceiptStatus] IN ('Draft', 'Received', 'Inspected', 'Posted', 'Cancelled'))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseReceipt]')
      AND name = N'IX_PurchaseReceipt_PurchaseOrderID_ReceiptDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseReceipt_PurchaseOrderID_ReceiptDate]
        ON [procurement].[PurchaseReceipt] ([PurchaseOrderID] ASC, [ReceiptDate] DESC)
        INCLUDE ([ReceiptStatus]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseReceipt]')
      AND name = N'IX_PurchaseReceipt_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseReceipt_ModifiedAtUtc]
        ON [procurement].[PurchaseReceipt] ([ModifiedAtUtc] ASC, [PurchaseReceiptID] ASC);
END;
GO
