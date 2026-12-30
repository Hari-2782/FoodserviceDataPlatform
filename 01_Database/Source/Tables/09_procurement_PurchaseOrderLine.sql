/*
    Table DDL    : [procurement].[PurchaseOrderLine]
    Deploy Order : 2 of 4 (depends on [procurement].[PurchaseOrder], [core].[Product])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Note         : Includes UQ_PurchaseOrderLine_OrderAndLine (PurchaseOrderID, PurchaseOrderLineID)
                   so [procurement].[PurchaseReceiptLine] can enforce cross-table order consistency
                   via a composite foreign key.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[procurement].[PurchaseOrderLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [procurement].[PurchaseOrderLine]
    (
        [PurchaseOrderLineID]       BIGINT IDENTITY(1,1) NOT NULL,
        [PurchaseOrderID]           BIGINT               NOT NULL,
        [LineNumber]                INT                  NOT NULL,
        [SourceSystemCode]          VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourcePurchaseOrderLineID] VARCHAR(60)          NOT NULL,
        [ProductID]                 INT                  NOT NULL,
        [OrderedQuantity]           DECIMAL(18,3)        NOT NULL,
        [UnitCost]                  DECIMAL(19,4)        NOT NULL,
        [DiscountRate]              DECIMAL(5,4)         NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_DiscountRate] DEFAULT ((0)),
        [DiscountAmount]            DECIMAL(19,4)        NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_DiscountAmount] DEFAULT ((0)),
        [GrossLineAmount]           AS (CAST(ROUND([OrderedQuantity] * [UnitCost], 4) AS DECIMAL(19,4))) PERSISTED,
        [NetLineTotal]              AS (CAST(ROUND(([OrderedQuantity] * [UnitCost]) - [DiscountAmount], 4) AS DECIMAL(19,4))) PERSISTED,
        [IsDeleted]                 BIT                  NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]              DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]             DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_PurchaseOrderLine_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]                    ROWVERSION           NOT NULL,

        CONSTRAINT [PK_PurchaseOrderLine]
            PRIMARY KEY CLUSTERED ([PurchaseOrderLineID] ASC),

        CONSTRAINT [UQ_PurchaseOrderLine_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourcePurchaseOrderLineID] ASC),

        CONSTRAINT [UQ_PurchaseOrderLine_OrderLineNumber]
            UNIQUE NONCLUSTERED ([PurchaseOrderID] ASC, [LineNumber] ASC),

        CONSTRAINT [UQ_PurchaseOrderLine_OrderAndLine]
            UNIQUE NONCLUSTERED ([PurchaseOrderID] ASC, [PurchaseOrderLineID] ASC),

        CONSTRAINT [FK_PurchaseOrderLine_PurchaseOrder]
            FOREIGN KEY ([PurchaseOrderID])
            REFERENCES [procurement].[PurchaseOrder] ([PurchaseOrderID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_PurchaseOrderLine_Product]
            FOREIGN KEY ([ProductID])
            REFERENCES [core].[Product] ([ProductID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_PurchaseOrderLine_LineNumber]
            CHECK ([LineNumber] > (0)),

        CONSTRAINT [CK_PurchaseOrderLine_OrderedQuantity]
            CHECK ([OrderedQuantity] > (0)),

        CONSTRAINT [CK_PurchaseOrderLine_UnitCost]
            CHECK ([UnitCost] >= (0)),

        CONSTRAINT [CK_PurchaseOrderLine_DiscountRate]
            CHECK ([DiscountRate] >= (0) AND [DiscountRate] <= (1)),

        CONSTRAINT [CK_PurchaseOrderLine_DiscountAmount]
            CHECK ([DiscountAmount] >= (0) AND [DiscountAmount] <= ROUND([OrderedQuantity] * [UnitCost], 4))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrderLine]')
      AND name = N'IX_PurchaseOrderLine_ProductID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrderLine_ProductID]
        ON [procurement].[PurchaseOrderLine] ([ProductID] ASC)
        INCLUDE ([OrderedQuantity], [NetLineTotal], [PurchaseOrderID]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[procurement].[PurchaseOrderLine]')
      AND name = N'IX_PurchaseOrderLine_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_PurchaseOrderLine_ModifiedAtUtc]
        ON [procurement].[PurchaseOrderLine] ([ModifiedAtUtc] ASC, [PurchaseOrderLineID] ASC);
END;
GO
