/*
    Table DDL    : [sales].[SalesOrder]
    Deploy Order : 1 of 2 (depends on [core].[Customer], [core].[DistributionCentre])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Conventions  : Explicit deterministic constraint names; DECIMAL(19,4) financials;
                   DATETIME2(3) UTC audit timestamps; ROWVERSION for incremental ETL.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[sales].[SalesOrder]', N'U') IS NULL
BEGIN
    CREATE TABLE [sales].[SalesOrder]
    (
        [SalesOrderID]         BIGINT IDENTITY(1,1) NOT NULL,
        [SourceSystemCode]     VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_SalesOrder_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceOrderID]        VARCHAR(50)          NOT NULL,
        [OrderNumber]          VARCHAR(40)          NOT NULL,
        [CustomerID]           BIGINT               NOT NULL,
        [DistributionCentreID] INT                  NOT NULL,
        [OrderDate]            DATE                 NOT NULL,
        [RequiredDeliveryDate] DATE                 NOT NULL,
        [OrderStatus]          VARCHAR(20)          NOT NULL
            CONSTRAINT [DF_SalesOrder_OrderStatus] DEFAULT ('Pending'),
        [CurrencyCode]         CHAR(3)              NOT NULL
            CONSTRAINT [DF_SalesOrder_CurrencyCode] DEFAULT ('LKR'),
        [SubTotalAmount]       DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_SalesOrder_SubTotalAmount] DEFAULT ((0)),
        [DiscountTotalAmount]  DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_SalesOrder_DiscountTotalAmount] DEFAULT ((0)),
        [TaxTotalAmount]       DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_SalesOrder_TaxTotalAmount] DEFAULT ((0)),
        [OrderTotalAmount]     DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_SalesOrder_OrderTotalAmount] DEFAULT ((0)),
        [IsDeleted]            BIT                  NOT NULL
            CONSTRAINT [DF_SalesOrder_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_SalesOrder_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_SalesOrder_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]               ROWVERSION           NOT NULL,

        CONSTRAINT [PK_SalesOrder]
            PRIMARY KEY CLUSTERED ([SalesOrderID] ASC),

        CONSTRAINT [UQ_SalesOrder_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceOrderID] ASC),

        CONSTRAINT [UQ_SalesOrder_OrderNumber]
            UNIQUE NONCLUSTERED ([OrderNumber] ASC),

        CONSTRAINT [UQ_SalesOrder_OrderCustomer]
            UNIQUE NONCLUSTERED ([SalesOrderID] ASC, [CustomerID] ASC),

        CONSTRAINT [FK_SalesOrder_Customer]
            FOREIGN KEY ([CustomerID])
            REFERENCES [core].[Customer] ([CustomerID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_SalesOrder_DistributionCentre]
            FOREIGN KEY ([DistributionCentreID])
            REFERENCES [core].[DistributionCentre] ([DistributionCentreID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_SalesOrder_RequiredDeliveryDate]
            CHECK ([RequiredDeliveryDate] >= [OrderDate]),

        CONSTRAINT [CK_SalesOrder_OrderStatus]
            CHECK ([OrderStatus] IN ('Pending', 'Confirmed', 'Picking', 'Dispatched', 'Delivered', 'Cancelled', 'Returned')),

        CONSTRAINT [CK_SalesOrder_CurrencyCode]
            CHECK (LEN([CurrencyCode]) = 3),

        CONSTRAINT [CK_SalesOrder_SubTotalAmount]
            CHECK ([SubTotalAmount] >= (0)),

        CONSTRAINT [CK_SalesOrder_DiscountTotalAmount]
            CHECK ([DiscountTotalAmount] >= (0) AND [DiscountTotalAmount] <= [SubTotalAmount]),

        CONSTRAINT [CK_SalesOrder_TaxTotalAmount]
            CHECK ([TaxTotalAmount] >= (0)),

        CONSTRAINT [CK_SalesOrder_OrderTotalAmount]
            CHECK ([OrderTotalAmount] >= (0)),

        CONSTRAINT [CK_SalesOrder_HeaderTotalMath]
            CHECK ([OrderTotalAmount] = ([SubTotalAmount] - [DiscountTotalAmount]) + [TaxTotalAmount])
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrder]')
      AND name = N'IX_SalesOrder_OrderDate_Status'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrder_OrderDate_Status]
        ON [sales].[SalesOrder] ([OrderDate] ASC, [OrderStatus] ASC)
        INCLUDE ([CustomerID], [DistributionCentreID], [OrderTotalAmount]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrder]')
      AND name = N'IX_SalesOrder_CustomerID_OrderDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrder_CustomerID_OrderDate]
        ON [sales].[SalesOrder] ([CustomerID] ASC, [OrderDate] DESC)
        INCLUDE ([OrderStatus], [OrderTotalAmount]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrder]')
      AND name = N'IX_SalesOrder_DistributionCentreID_OrderDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrder_DistributionCentreID_OrderDate]
        ON [sales].[SalesOrder] ([DistributionCentreID] ASC, [OrderDate] DESC);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrder]')
      AND name = N'IX_SalesOrder_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrder_ModifiedAtUtc]
        ON [sales].[SalesOrder] ([ModifiedAtUtc] ASC, [SalesOrderID] ASC);
END;
GO
