/*
    Table DDL    : [sales].[SalesOrderLine]
    Deploy Order : 2 of 2 (depends on [sales].[SalesOrder], [core].[Product])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Conventions  : Explicit deterministic constraint names; DECIMAL(19,4) financials;
                   PERSISTED computed GrossLineAmount and NetLineTotal for integrity;
                   DATETIME2(3) UTC audit timestamps; ROWVERSION for incremental ETL.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[sales].[SalesOrderLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [sales].[SalesOrderLine]
    (
        [SalesOrderLineID]  BIGINT IDENTITY(1,1) NOT NULL,
        [SalesOrderID]      BIGINT               NOT NULL,
        [LineNumber]        INT                  NOT NULL,
        [SourceSystemCode]  VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_SalesOrderLine_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceOrderLineID] VARCHAR(60)          NOT NULL,
        [ProductID]         INT                  NOT NULL,
        [OrderedQuantity]   DECIMAL(18,3)        NOT NULL,
        [UnitPrice]         DECIMAL(19,4)        NOT NULL,
        [DiscountRate]      DECIMAL(5,4)         NOT NULL
            CONSTRAINT [DF_SalesOrderLine_DiscountRate] DEFAULT ((0)),
        [DiscountAmount]    DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_SalesOrderLine_DiscountAmount] DEFAULT ((0)),
        [GrossLineAmount]   AS (CAST(ROUND([OrderedQuantity] * [UnitPrice], 4) AS DECIMAL(19,4))) PERSISTED,
        [NetLineTotal]      AS (CAST(ROUND(([OrderedQuantity] * [UnitPrice]) - [DiscountAmount], 4) AS DECIMAL(19,4))) PERSISTED,
        [IsDeleted]         BIT                  NOT NULL
            CONSTRAINT [DF_SalesOrderLine_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]      DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_SalesOrderLine_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]     DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_SalesOrderLine_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]            ROWVERSION           NOT NULL,

        CONSTRAINT [PK_SalesOrderLine]
            PRIMARY KEY CLUSTERED ([SalesOrderLineID] ASC),

        CONSTRAINT [UQ_SalesOrderLine_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceOrderLineID] ASC),

        CONSTRAINT [UQ_SalesOrderLine_OrderLineNumber]
            UNIQUE NONCLUSTERED ([SalesOrderID] ASC, [LineNumber] ASC),

        CONSTRAINT [UQ_SalesOrderLine_OrderAndLine]
            UNIQUE NONCLUSTERED ([SalesOrderID] ASC, [SalesOrderLineID] ASC),

        CONSTRAINT [FK_SalesOrderLine_SalesOrder]
            FOREIGN KEY ([SalesOrderID])
            REFERENCES [sales].[SalesOrder] ([SalesOrderID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_SalesOrderLine_Product]
            FOREIGN KEY ([ProductID])
            REFERENCES [core].[Product] ([ProductID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_SalesOrderLine_LineNumber]
            CHECK ([LineNumber] > (0)),

        CONSTRAINT [CK_SalesOrderLine_OrderedQuantity]
            CHECK ([OrderedQuantity] > (0)),

        CONSTRAINT [CK_SalesOrderLine_UnitPrice]
            CHECK ([UnitPrice] >= (0)),

        CONSTRAINT [CK_SalesOrderLine_DiscountRate]
            CHECK ([DiscountRate] >= (0) AND [DiscountRate] <= (1)),

        CONSTRAINT [CK_SalesOrderLine_DiscountAmount]
            CHECK ([DiscountAmount] >= (0) AND [DiscountAmount] <= ROUND([OrderedQuantity] * [UnitPrice], 4))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrderLine]')
      AND name = N'IX_SalesOrderLine_ProductID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrderLine_ProductID]
        ON [sales].[SalesOrderLine] ([ProductID] ASC)
        INCLUDE ([OrderedQuantity], [NetLineTotal], [SalesOrderID]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[sales].[SalesOrderLine]')
      AND name = N'IX_SalesOrderLine_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_SalesOrderLine_ModifiedAtUtc]
        ON [sales].[SalesOrderLine] ([ModifiedAtUtc] ASC, [SalesOrderLineID] ASC);
END;
GO
