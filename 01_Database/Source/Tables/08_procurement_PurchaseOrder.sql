/*
    Table DDL    : [procurement].[PurchaseOrder]
    Deploy Order : 1 of 4 (depends on [core].[Supplier], [core].[DistributionCentre])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Conventions  : Explicit deterministic constraint names; DECIMAL(19,4) financials;
                   DATETIME2(3) UTC audit timestamps; ROWVERSION for incremental ETL.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[procurement].[PurchaseOrder]', N'U') IS NULL
BEGIN
    CREATE TABLE [procurement].[PurchaseOrder]
    (
        [PurchaseOrderID]       BIGINT IDENTITY(1,1) NOT NULL,
        [SourceSystemCode]      VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_PurchaseOrder_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourcePurchaseOrderID] VARCHAR(50)          NOT NULL,
        [PurchaseOrderNumber]   VARCHAR(40)          NOT NULL,
        [SupplierID]            INT                  NOT NULL,
        [DistributionCentreID]  INT                  NOT NULL,
        [OrderDate]             DATE                 NOT NULL,
        [ExpectedDeliveryDate]  DATE                 NOT NULL,
        [OrderStatus]           VARCHAR(25)          NOT NULL
            CONSTRAINT [DF_PurchaseOrder_OrderStatus] DEFAULT ('Draft'),
        [CurrencyCode]          CHAR(3)              NOT NULL
            CONSTRAINT [DF_PurchaseOrder_CurrencyCode] DEFAULT ('LKR'),
        [SubTotalAmount]        DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_PurchaseOrder_SubTotalAmount] DEFAULT ((0)),
        [DiscountTotalAmount]   DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_PurchaseOrder_DiscountTotalAmount] DEFAULT ((0)),
        [TaxTotalAmount]        DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_PurchaseOrder_TaxTotalAmount] DEFAULT ((0)),
        [OrderTotalAmount]      DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_PurchaseOrder_OrderTotalAmount] DEFAULT ((0)),
        [IsDeleted]             BIT                  NOT NULL
            CONSTRAINT [DF_PurchaseOrder_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]          DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseOrder_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseOrder_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]                ROWVERSION           NOT NULL,

        CONSTRAINT [PK_PurchaseOrder]
            PRIMARY KEY CLUSTERED ([PurchaseOrderID] ASC),

        CONSTRAINT [UQ_PurchaseOrder_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourcePurchaseOrderID] ASC),

        CONSTRAINT [UQ_PurchaseOrder_Number]
            UNIQUE NONCLUSTERED ([PurchaseOrderNumber] ASC),

        CONSTRAINT [FK_PurchaseOrder_Supplier]
            FOREIGN KEY ([SupplierID])
            REFERENCES [core].[Supplier] ([SupplierID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_PurchaseOrder_DistributionCentre]
            FOREIGN KEY ([DistributionCentreID])
            REFERENCES [core].[DistributionCentre] ([DistributionCentreID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_PurchaseOrder_ExpectedDeliveryDate]
            CHECK ([ExpectedDeliveryDate] >= [OrderDate]),

        CONSTRAINT [CK_PurchaseOrder_OrderStatus]
            CHECK ([OrderStatus] IN ('Draft', 'Submitted', 'Approved', 'PartiallyReceived', 'FullyReceived', 'Closed', 'Cancelled')),

        CONSTRAINT [CK_PurchaseOrder_CurrencyCode]
            CHECK (LEN([CurrencyCode]) = (3)),

        CONSTRAINT [CK_PurchaseOrder_SubTotalAmount]
            CHECK ([SubTotalAmount] >= (0)),

        CONSTRAINT [CK_PurchaseOrder_DiscountTotalAmount]
            CHECK ([DiscountTotalAmount] >= (0) AND [DiscountTotalAmount] <= [SubTotalAmount]),

        CONSTRAINT [CK_PurchaseOrder_TaxTotalAmount]
            CHECK ([TaxTotalAmount] >= (0)),

        CONSTRAINT [CK_PurchaseOrder_OrderTotalAmount]
            CHECK ([OrderTotalAmount] >= (0)),

        CONSTRAINT [CK_PurchaseOrder_HeaderTotalMath]
            CHECK ([OrderTotalAmount] = ([SubTotalAmount] - [DiscountTotalAmount]) + [TaxTotalAmount])
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrder]')
      AND name = N'IX_PurchaseOrder_OrderDate_Status'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrder_OrderDate_Status]
        ON [procurement].[PurchaseOrder] ([OrderDate] ASC, [OrderStatus] ASC)
        INCLUDE ([SupplierID], [DistributionCentreID], [OrderTotalAmount]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrder]')
      AND name = N'IX_PurchaseOrder_SupplierID_OrderDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrder_SupplierID_OrderDate]
        ON [procurement].[PurchaseOrder] ([SupplierID] ASC, [OrderDate] DESC)
        INCLUDE ([OrderStatus], [OrderTotalAmount]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrder]')
      AND name = N'IX_PurchaseOrder_DistributionCentreID_OrderDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrder_DistributionCentreID_OrderDate]
        ON [procurement].[PurchaseOrder] ([DistributionCentreID] ASC, [OrderDate] DESC);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrder]')
      AND name = N'IX_PurchaseOrder_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrder_ModifiedAtUtc]
        ON [procurement].[PurchaseOrder] ([ModifiedAtUtc] ASC, [PurchaseOrderID] ASC);
END;
GO
