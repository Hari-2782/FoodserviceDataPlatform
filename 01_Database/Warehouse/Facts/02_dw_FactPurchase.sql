/*
    Fact DDL      : [dw].[FactPurchase] (DE_FOOD_DW)
    Grain         : One row per [procurement].[PurchaseOrderLine].
    Idempotency   : UQ_FactPurchase_SourceKey (SourceSystemCode, SourcePurchaseOrderLineID).
    Measures      : Additive (OrderedQuantity, GrossLineAmount, DiscountAmount, NetLineTotal,
                    AllocatedTaxAmount, LineTotalWithTax); Non-additive (UnitCost, DiscountRate).
    SCD2 Lookup   : ProductKey resolved as of OrderDate.
    Note          : Separate from FactPurchaseReceipt to prevent partial-receipt fan-out.
    Safety        : Non-destructive; ON DELETE NO ACTION on all FKs; rowstore first.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[FactPurchase]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[FactPurchase]
    (
        [PurchaseFactID]            BIGINT IDENTITY(1,1) NOT NULL,
        [OrderDateKey]              INT                  NOT NULL,
        [ExpectedDeliveryDateKey]   INT                  NOT NULL,
        [SupplierKey]               INT                  NOT NULL,
        [ProductKey]                INT                  NOT NULL,
        [DistributionCentreKey]     INT                  NOT NULL,
        /* Degenerate dimensions */
        [SourceSystemCode]          VARCHAR(30)          NOT NULL,
        [PurchaseOrderID]           BIGINT               NOT NULL,
        [PurchaseOrderLineID]       BIGINT               NOT NULL,
        [PurchaseOrderNumber]       VARCHAR(40)          NOT NULL,
        [SourcePurchaseOrderID]     VARCHAR(50)          NOT NULL,
        [SourcePurchaseOrderLineID] VARCHAR(60)          NOT NULL,
        [LineNumber]                INT                  NOT NULL,
        [OrderStatus]               VARCHAR(25)          NOT NULL,
        [CurrencyCode]              CHAR(3)              NOT NULL,
        [IsOrderDeleted]            BIT                  NOT NULL,
        [IsLineDeleted]             BIT                  NOT NULL,
        /* Measures */
        [OrderedQuantity]           DECIMAL(18,3)        NOT NULL,
        [UnitCost]                  DECIMAL(19,4)        NOT NULL,
        [DiscountRate]              DECIMAL(5,4)         NOT NULL,
        [DiscountAmount]            DECIMAL(19,4)        NOT NULL,
        [GrossLineAmount]           DECIMAL(19,4)        NOT NULL,
        [NetLineTotal]              DECIMAL(19,4)        NOT NULL,
        [AllocatedTaxAmount]        DECIMAL(19,4)        NOT NULL,
        [LineTotalWithTax]          DECIMAL(19,4)        NOT NULL,
        /* Lineage & audit */
        [RowHash]                   BINARY(32)           NOT NULL,
        [BatchID]                   BIGINT               NOT NULL,
        [CreatedAtUtc]              DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactPurchase_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]             DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactPurchase_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_FactPurchase] PRIMARY KEY CLUSTERED ([PurchaseFactID] ASC),
        CONSTRAINT [UQ_FactPurchase_SourceKey] UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourcePurchaseOrderLineID] ASC),
        CONSTRAINT [FK_FactPurchase_OrderDate] FOREIGN KEY ([OrderDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPurchase_ExpectedDate] FOREIGN KEY ([ExpectedDeliveryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPurchase_Supplier] FOREIGN KEY ([SupplierKey]) REFERENCES [dw].[DimSupplier] ([SupplierKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPurchase_Product] FOREIGN KEY ([ProductKey]) REFERENCES [dw].[DimProduct] ([ProductKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactPurchase_DC] FOREIGN KEY ([DistributionCentreKey]) REFERENCES [dw].[DimDistributionCentre] ([DistributionCentreKey]) ON DELETE NO ACTION,
        CONSTRAINT [CK_FactPurchase_OrderedQty] CHECK ([OrderedQuantity] > (0))
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactPurchase]') AND name = N'IX_FactPurchase_OrderDate_Supplier')
    CREATE NONCLUSTERED INDEX [IX_FactPurchase_OrderDate_Supplier]
        ON [dw].[FactPurchase] ([OrderDateKey] ASC, [SupplierKey] ASC)
        INCLUDE ([ProductKey], [DistributionCentreKey], [OrderedQuantity], [NetLineTotal], [IsOrderDeleted], [IsLineDeleted]);
GO
