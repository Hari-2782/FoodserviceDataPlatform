/*
    Fact DDL      : [dw].[FactPurchaseReceipt] (DE_FOOD_DW)
    Grain         : One row per [procurement].[PurchaseReceiptLine].
    Idempotency   : UQ_FactPurchaseReceipt_SourceKey (SourceSystemCode, SourceReceiptLineID).
    Measures      : Additive (ReceivedQuantity, AcceptedQuantity, RejectedQuantity);
                    Non-additive (DeliveryVarianceDays, IsOnTime).
    SCD2 Lookup   : ProductKey resolved as of ReceiptDate.
    Safety        : Non-destructive; ON DELETE NO ACTION on all FKs; rowstore first.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[FactPurchaseReceipt]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[FactPurchaseReceipt]
    (
        [PurchaseReceiptFactID] BIGINT IDENTITY(1,1) NOT NULL,
        [ReceiptDateKey]        INT                  NOT NULL,
        [OrderDateKey]          INT                  NOT NULL,
        [ExpectedDeliveryDateKey] INT                NOT NULL,
        [ExpiryDateKey]         INT                  NOT NULL,
        [SupplierKey]           INT                  NOT NULL,
        [ProductKey]            INT                  NOT NULL,
        [DistributionCentreKey] INT                  NOT NULL,
        /* Degenerate dimensions */
        [SourceSystemCode]      VARCHAR(30)          NOT NULL,
        [PurchaseReceiptID]     BIGINT               NOT NULL,
        [PurchaseReceiptLineID] BIGINT               NOT NULL,
        [PurchaseOrderID]       BIGINT               NOT NULL,
        [PurchaseOrderLineID]   BIGINT               NOT NULL,
        [ReceiptNumber]         VARCHAR(40)          NOT NULL,
        [PurchaseOrderNumber]   VARCHAR(40)          NOT NULL,
        [SourceReceiptLineID]   VARCHAR(60)          NOT NULL,
        [LineNumber]            INT                  NOT NULL,
        [LotNumber]             VARCHAR(50)          NULL,
        [ReceiptStatus]         VARCHAR(20)          NOT NULL,
        [SupplierDeliveryNote]  VARCHAR(60)          NULL,
        [RejectionReason]       VARCHAR(200)         NULL,
        [IsReceiptDeleted]      BIT                  NOT NULL,
        [IsLineDeleted]         BIT                  NOT NULL,
        [IsOrderDeleted]        BIT                  NOT NULL,
        /* Measures */
        [ReceivedQuantity]      DECIMAL(18,3)        NOT NULL,
        [AcceptedQuantity]      DECIMAL(18,3)        NOT NULL,
        [RejectedQuantity]      DECIMAL(18,3)        NOT NULL,
        [DeliveryVarianceDays]  INT                  NOT NULL,
        [IsOnTime]              BIT                  NOT NULL,
        /* Lineage & audit */
        [RowHash]               BINARY(32)           NOT NULL,
        [BatchID]               BIGINT               NOT NULL,
        [CreatedAtUtc]          DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactPurchaseReceipt_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactPurchaseReceipt_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_FactPurchaseReceipt] PRIMARY KEY CLUSTERED ([PurchaseReceiptFactID] ASC),
        CONSTRAINT [UQ_FactPurchaseReceipt_SourceKey] UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceReceiptLineID] ASC),
        CONSTRAINT [FK_FactPR_ReceiptDate] FOREIGN KEY ([ReceiptDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_OrderDate] FOREIGN KEY ([OrderDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_ExpectedDate] FOREIGN KEY ([ExpectedDeliveryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_ExpiryDate] FOREIGN KEY ([ExpiryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_Supplier] FOREIGN KEY ([SupplierKey]) REFERENCES [dw].[DimSupplier] ([SupplierKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_Product] FOREIGN KEY ([ProductKey]) REFERENCES [dw].[DimProduct] ([ProductKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPR_DC] FOREIGN KEY ([DistributionCentreKey]) REFERENCES [dw].[DimDistributionCentre] ([DistributionCentreKey]) ON DELETE NO ACTION,
        CONSTRAINT [CK_FactPR_QtyBalance] CHECK ([ReceivedQuantity] = [AcceptedQuantity] + [RejectedQuantity])
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactPurchaseReceipt]') AND name = N'IX_FactPR_ReceiptDate_Supplier')
    CREATE NONCLUSTERED INDEX [IX_FactPR_ReceiptDate_Supplier]
        ON [dw].[FactPurchaseReceipt] ([ReceiptDateKey] ASC, [SupplierKey] ASC)
        INCLUDE ([ProductKey], [ReceivedQuantity], [AcceptedQuantity], [RejectedQuantity], [IsOnTime]);
GO
