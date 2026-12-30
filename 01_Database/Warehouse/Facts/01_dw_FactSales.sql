/*
    Fact DDL      : [dw].[FactSales] (DE_FOOD_DW)
    Grain         : One row per [sales].[SalesOrderLine].
    Idempotency   : UQ_FactSales_SourceKey (SourceSystemCode, SourceOrderLineID).
    Measures      : Additive (OrderedQuantity, GrossLineAmount, DiscountAmount, NetLineTotal,
                    AllocatedTaxAmount, LineTotalWithTax); Non-additive (UnitPrice, DiscountRate).
    SCD2 Lookup   : CustomerKey and ProductKey resolved as of OrderDate.
    Safety        : Non-destructive; ON DELETE NO ACTION on all FKs; rowstore first.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[FactSales]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[FactSales]
    (
        [SalesFactID]             BIGINT IDENTITY(1,1) NOT NULL,
        [OrderDateKey]            INT                  NOT NULL,
        [RequiredDeliveryDateKey] INT                  NOT NULL,
        [CustomerKey]             BIGINT               NOT NULL,
        [ProductKey]              INT                  NOT NULL,
        [DistributionCentreKey]   INT                  NOT NULL,
        /* Degenerate dimensions */
        [SourceSystemCode]        VARCHAR(30)          NOT NULL,
        [SalesOrderID]            BIGINT               NOT NULL,
        [SalesOrderLineID]        BIGINT               NOT NULL,
        [OrderNumber]             VARCHAR(40)          NOT NULL,
        [SourceOrderID]           VARCHAR(50)          NOT NULL,
        [SourceOrderLineID]       VARCHAR(60)          NOT NULL,
        [LineNumber]              INT                  NOT NULL,
        [OrderStatus]             VARCHAR(20)          NOT NULL,
        [CurrencyCode]            CHAR(3)              NOT NULL,
        [IsOrderDeleted]          BIT                  NOT NULL,
        [IsLineDeleted]           BIT                  NOT NULL,
        /* Measures */
        [OrderedQuantity]         DECIMAL(18,3)        NOT NULL,
        [UnitPrice]               DECIMAL(19,4)        NOT NULL,
        [DiscountRate]            DECIMAL(5,4)         NOT NULL,
        [DiscountAmount]          DECIMAL(19,4)        NOT NULL,
        [GrossLineAmount]         DECIMAL(19,4)        NOT NULL,
        [NetLineTotal]            DECIMAL(19,4)        NOT NULL,
        [AllocatedTaxAmount]      DECIMAL(19,4)        NOT NULL,
        [LineTotalWithTax]        DECIMAL(19,4)        NOT NULL,
        /* Lineage & audit */
        [RowHash]                 BINARY(32)           NOT NULL,
        [BatchID]                 BIGINT               NOT NULL,
        [CreatedAtUtc]            DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactSales_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]           DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactSales_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_FactSales] PRIMARY KEY CLUSTERED ([SalesFactID] ASC),
        CONSTRAINT [UQ_FactSales_SourceKey] UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceOrderLineID] ASC),
        CONSTRAINT [FK_FactSales_OrderDate] FOREIGN KEY ([OrderDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactSales_RequiredDate] FOREIGN KEY ([RequiredDeliveryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactSales_Customer] FOREIGN KEY ([CustomerKey]) REFERENCES [dw].[DimCustomer] ([CustomerKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactSales_Product] FOREIGN KEY ([ProductKey]) REFERENCES [dw].[DimProduct] ([ProductKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactSales_DC] FOREIGN KEY ([DistributionCentreKey]) REFERENCES [dw].[DimDistributionCentre] ([DistributionCentreKey]) ON DELETE NO ACTION,
        CONSTRAINT [CK_FactSales_OrderedQty] CHECK ([OrderedQuantity] > (0))
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactSales]') AND name = N'IX_FactSales_OrderDate_Product')
    CREATE NONCLUSTERED INDEX [IX_FactSales_OrderDate_Product]
        ON [dw].[FactSales] ([OrderDateKey] ASC, [ProductKey] ASC)
        INCLUDE ([CustomerKey], [DistributionCentreKey], [OrderedQuantity], [NetLineTotal], [IsOrderDeleted], [IsLineDeleted]);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactSales]') AND name = N'IX_FactSales_Customer_OrderDate')
    CREATE NONCLUSTERED INDEX [IX_FactSales_Customer_OrderDate]
        ON [dw].[FactSales] ([CustomerKey] ASC, [OrderDateKey] DESC)
        INCLUDE ([NetLineTotal], [LineTotalWithTax]);
GO
