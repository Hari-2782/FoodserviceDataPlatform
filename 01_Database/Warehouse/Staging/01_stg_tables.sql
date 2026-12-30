/*
    Staging DDL : [stg].* (DE_FOOD_DW)
    Purpose     : Batch-retained landing mirrors for all Phase 4 dimensions and facts.
    Design      :
        - Every table includes BatchID, SourceDatabase, ExtractedAtUtc, and RowHash
          (split RowHashScd1/RowHashScd2 for Customer) to support incremental diffing.
        - ZERO foreign-key constraints in staging so malformed, orphan, duplicate, and
          late-arriving rows land cleanly for DQ routing into DE_FOOD_CONTROL.ctl.RejectQuarantine.
        - Multiple versions of the same business key across batches coexist cleanly because
          StagingID is the surrogate PK and business keys are indexed (not UNIQUE).
        - Retention policy: failed batches are retained indefinitely; succeeded batches are
          purged after 7 days by BatchID (DELETE WHERE BatchID IN (...)), never blind TRUNCATE.
        - Source precision/scale preserved; core.Product UnitCost/UnitPrice widen to DECIMAL(19,4).
    Safety      : Non-destructive. Creates tables and indexes only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* 1. stg.DistributionCentre */
IF OBJECT_ID(N'[stg].[DistributionCentre]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[DistributionCentre]
    (
        [StagingID]            BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]              BIGINT               NOT NULL,
        [SourceDatabase]       SYSNAME              NOT NULL,
        [ExtractedAtUtc]       DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_DC_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceCentreID]       INT                  NULL,
        [CentreCode]           VARCHAR(20)          NULL,
        [CentreName]           VARCHAR(150)         NULL,
        [City]                 VARCHAR(100)         NULL,
        [Province]             VARCHAR(100)         NULL,
        [Country]              VARCHAR(100)         NULL,
        [IsActive]             BIT                  NULL,
        [SourceCreatedAt]      DATETIME2(0)         NULL,
        [RowHash]              BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_DistributionCentre] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[DistributionCentre]') AND name = N'IX_stg_DC_BatchID_Code')
    CREATE NONCLUSTERED INDEX [IX_stg_DC_BatchID_Code] ON [stg].[DistributionCentre] ([BatchID] ASC, [CentreCode] ASC);
GO

/* 2. stg.Supplier */
IF OBJECT_ID(N'[stg].[Supplier]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[Supplier]
    (
        [StagingID]        BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]          BIGINT               NOT NULL,
        [SourceDatabase]   SYSNAME              NOT NULL,
        [ExtractedAtUtc]   DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_Supplier_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceSupplierID] INT                  NULL,
        [SupplierCode]     VARCHAR(30)          NULL,
        [SupplierName]     VARCHAR(200)         NULL,
        [ContactEmail]     VARCHAR(255)         NULL,
        [Phone]            VARCHAR(30)          NULL,
        [Country]          VARCHAR(100)         NULL,
        [IsActive]         BIT                  NULL,
        [SourceCreatedAt]  DATETIME2(0)         NULL,
        [RowHash]          BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_Supplier] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[Supplier]') AND name = N'IX_stg_Supplier_BatchID_Code')
    CREATE NONCLUSTERED INDEX [IX_stg_Supplier_BatchID_Code] ON [stg].[Supplier] ([BatchID] ASC, [SupplierCode] ASC);
GO

/* 3. stg.Product (flattened category + primary supplier; widened DECIMAL(19,4) pricing) */
IF OBJECT_ID(N'[stg].[Product]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[Product]
    (
        [StagingID]           BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]             BIGINT               NOT NULL,
        [SourceDatabase]      SYSNAME              NOT NULL,
        [ExtractedAtUtc]      DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_Product_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceProductID]     INT                  NULL,
        [ProductCode]         VARCHAR(30)          NULL,
        [ProductName]         VARCHAR(200)         NULL,
        [CategoryCode]        VARCHAR(30)          NULL,
        [CategoryName]        VARCHAR(100)         NULL,
        [ParentCategoryCode]  VARCHAR(30)          NULL,
        [ParentCategoryName]  VARCHAR(100)         NULL,
        [PrimarySupplierCode] VARCHAR(30)          NULL,
        [PrimarySupplierName] VARCHAR(200)         NULL,
        [UnitOfMeasure]       VARCHAR(20)          NULL,
        [UnitCost]            DECIMAL(19,4)        NULL,
        [UnitPrice]           DECIMAL(19,4)        NULL,
        [IsPerishable]        BIT                  NULL,
        [IsActive]            BIT                  NULL,
        [SourceCreatedAt]     DATETIME2(0)         NULL,
        [RowHash]             BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_Product] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[Product]') AND name = N'IX_stg_Product_BatchID_Code')
    CREATE NONCLUSTERED INDEX [IX_stg_Product_BatchID_Code] ON [stg].[Product] ([BatchID] ASC, [ProductCode] ASC);
GO

/* 4. stg.Customer (split RowHashScd1 / RowHashScd2 for hybrid SCD 1+2) */
IF OBJECT_ID(N'[stg].[Customer]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[Customer]
    (
        [StagingID]        BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]          BIGINT               NOT NULL,
        [SourceDatabase]   SYSNAME              NOT NULL,
        [ExtractedAtUtc]   DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_Customer_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceCustomerID] BIGINT               NULL,
        [CustomerCode]     VARCHAR(30)          NULL,
        [CustomerName]     VARCHAR(200)         NULL,
        [Email]            VARCHAR(255)         NULL,
        [Phone]            VARCHAR(30)          NULL,
        [CustomerType]     VARCHAR(30)          NULL,
        [City]             VARCHAR(100)         NULL,
        [Province]         VARCHAR(100)         NULL,
        [HomeCentreCode]   VARCHAR(20)          NULL,
        [HomeCentreName]   VARCHAR(150)         NULL,
        [IsActive]         BIT                  NULL,
        [SourceCreatedAt]  DATETIME2(0)         NULL,
        [RowHashScd1]      BINARY(32)           NOT NULL,
        [RowHashScd2]      BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_Customer] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[Customer]') AND name = N'IX_stg_Customer_BatchID_Code')
    CREATE NONCLUSTERED INDEX [IX_stg_Customer_BatchID_Code] ON [stg].[Customer] ([BatchID] ASC, [CustomerCode] ASC);
GO

/* 5. stg.Carrier */
IF OBJECT_ID(N'[stg].[Carrier]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[Carrier]
    (
        [StagingID]           BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]             BIGINT               NOT NULL,
        [SourceDatabase]      SYSNAME              NOT NULL,
        [ExtractedAtUtc]      DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_Carrier_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceCarrierID]     INT                  NULL,
        [CarrierCode]         VARCHAR(30)          NULL,
        [CarrierName]         VARCHAR(150)         NULL,
        [CarrierType]         VARCHAR(25)          NULL,
        [IsActive]            BIT                  NULL,
        [SourceModifiedAtUtc] DATETIME2(3)         NULL,
        [RowHash]             BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_Carrier] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[Carrier]') AND name = N'IX_stg_Carrier_BatchID_Code')
    CREATE NONCLUSTERED INDEX [IX_stg_Carrier_BatchID_Code] ON [stg].[Carrier] ([BatchID] ASC, [CarrierCode] ASC);
GO

/* 6. stg.SalesOrderLine */
IF OBJECT_ID(N'[stg].[SalesOrderLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[SalesOrderLine]
    (
        [StagingID]             BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]               BIGINT               NOT NULL,
        [SourceDatabase]        SYSNAME              NOT NULL,
        [ExtractedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_SalesOrderLine_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceSystemCode]      VARCHAR(30)          NULL,
        [SalesOrderID]          BIGINT               NULL,
        [SalesOrderLineID]      BIGINT               NULL,
        [OrderNumber]           VARCHAR(40)          NULL,
        [SourceOrderID]         VARCHAR(50)          NULL,
        [SourceOrderLineID]     VARCHAR(60)          NULL,
        [LineNumber]            INT                  NULL,
        [CustomerCode]          VARCHAR(30)          NULL,
        [ProductCode]           VARCHAR(30)          NULL,
        [OrderCentreCode]       VARCHAR(20)          NULL,
        [OrderDate]             DATE                 NULL,
        [RequiredDeliveryDate]  DATE                 NULL,
        [OrderStatus]           VARCHAR(20)          NULL,
        [CurrencyCode]          CHAR(3)              NULL,
        [OrderedQuantity]       DECIMAL(18,3)        NULL,
        [UnitPrice]             DECIMAL(19,4)        NULL,
        [DiscountRate]          DECIMAL(5,4)         NULL,
        [DiscountAmount]        DECIMAL(19,4)        NULL,
        [GrossLineAmount]       DECIMAL(19,4)        NULL,
        [NetLineTotal]          DECIMAL(19,4)        NULL,
        [HeaderTaxTotalAmount]  DECIMAL(19,4)        NULL,
        [HeaderOrderTotalAmount] DECIMAL(19,4)       NULL,
        [IsOrderDeleted]        BIT                  NULL,
        [IsLineDeleted]         BIT                  NULL,
        [SourceModifiedAtUtc]   DATETIME2(3)         NULL,
        [RowHash]               BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_SalesOrderLine] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[SalesOrderLine]') AND name = N'IX_stg_SalesOrderLine_BatchID_SourceKey')
    CREATE NONCLUSTERED INDEX [IX_stg_SalesOrderLine_BatchID_SourceKey] ON [stg].[SalesOrderLine] ([BatchID] ASC, [SourceSystemCode] ASC, [SourceOrderLineID] ASC);
GO

/* 7. stg.PurchaseOrderLine */
IF OBJECT_ID(N'[stg].[PurchaseOrderLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[PurchaseOrderLine]
    (
        [StagingID]                 BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]                   BIGINT               NOT NULL,
        [SourceDatabase]            SYSNAME              NOT NULL,
        [ExtractedAtUtc]            DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_POLine_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceSystemCode]          VARCHAR(30)          NULL,
        [PurchaseOrderID]           BIGINT               NULL,
        [PurchaseOrderLineID]       BIGINT               NULL,
        [PurchaseOrderNumber]       VARCHAR(40)          NULL,
        [SourcePurchaseOrderID]     VARCHAR(50)          NULL,
        [SourcePurchaseOrderLineID] VARCHAR(60)          NULL,
        [LineNumber]                INT                  NULL,
        [SupplierCode]              VARCHAR(30)          NULL,
        [ProductCode]               VARCHAR(30)          NULL,
        [OrderCentreCode]           VARCHAR(20)          NULL,
        [OrderDate]                 DATE                 NULL,
        [ExpectedDeliveryDate]      DATE                 NULL,
        [OrderStatus]               VARCHAR(25)          NULL,
        [CurrencyCode]              CHAR(3)              NULL,
        [OrderedQuantity]           DECIMAL(18,3)        NULL,
        [UnitCost]                  DECIMAL(19,4)        NULL,
        [DiscountRate]              DECIMAL(5,4)         NULL,
        [DiscountAmount]            DECIMAL(19,4)        NULL,
        [GrossLineAmount]           DECIMAL(19,4)        NULL,
        [NetLineTotal]              DECIMAL(19,4)        NULL,
        [HeaderTaxTotalAmount]      DECIMAL(19,4)        NULL,
        [HeaderOrderTotalAmount]    DECIMAL(19,4)        NULL,
        [IsOrderDeleted]            BIT                  NULL,
        [IsLineDeleted]             BIT                  NULL,
        [SourceModifiedAtUtc]       DATETIME2(3)         NULL,
        [RowHash]                   BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_PurchaseOrderLine] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[PurchaseOrderLine]') AND name = N'IX_stg_POLine_BatchID_SourceKey')
    CREATE NONCLUSTERED INDEX [IX_stg_POLine_BatchID_SourceKey] ON [stg].[PurchaseOrderLine] ([BatchID] ASC, [SourceSystemCode] ASC, [SourcePurchaseOrderLineID] ASC);
GO

/* 8. stg.PurchaseReceiptLine */
IF OBJECT_ID(N'[stg].[PurchaseReceiptLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[PurchaseReceiptLine]
    (
        [StagingID]             BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]               BIGINT               NOT NULL,
        [SourceDatabase]        SYSNAME              NOT NULL,
        [ExtractedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_PRLine_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceSystemCode]      VARCHAR(30)          NULL,
        [PurchaseReceiptID]     BIGINT               NULL,
        [PurchaseReceiptLineID] BIGINT               NULL,
        [PurchaseOrderID]       BIGINT               NULL,
        [PurchaseOrderLineID]   BIGINT               NULL,
        [ReceiptNumber]         VARCHAR(40)          NULL,
        [PurchaseOrderNumber]   VARCHAR(40)          NULL,
        [SourceReceiptLineID]   VARCHAR(60)          NULL,
        [LineNumber]            INT                  NULL,
        [SupplierCode]          VARCHAR(30)          NULL,
        [ProductCode]           VARCHAR(30)          NULL,
        [OrderCentreCode]       VARCHAR(20)          NULL,
        [OrderDate]             DATE                 NULL,
        [ExpectedDeliveryDate]  DATE                 NULL,
        [ReceiptDate]           DATE                 NULL,
        [ExpiryDate]            DATE                 NULL,
        [LotNumber]             VARCHAR(50)          NULL,
        [ReceiptStatus]         VARCHAR(20)          NULL,
        [SupplierDeliveryNote]  VARCHAR(60)          NULL,
        [ReceivedQuantity]      DECIMAL(18,3)        NULL,
        [AcceptedQuantity]      DECIMAL(18,3)        NULL,
        [RejectedQuantity]      DECIMAL(18,3)        NULL,
        [RejectionReason]       VARCHAR(200)         NULL,
        [IsReceiptDeleted]      BIT                  NULL,
        [IsLineDeleted]         BIT                  NULL,
        [IsOrderDeleted]        BIT                  NULL,
        [SourceModifiedAtUtc]   DATETIME2(3)         NULL,
        [RowHash]               BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_PurchaseReceiptLine] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[PurchaseReceiptLine]') AND name = N'IX_stg_PRLine_BatchID_SourceKey')
    CREATE NONCLUSTERED INDEX [IX_stg_PRLine_BatchID_SourceKey] ON [stg].[PurchaseReceiptLine] ([BatchID] ASC, [SourceSystemCode] ASC, [SourceReceiptLineID] ASC);
GO

/* 9. stg.InventoryTransaction (append-only ledger mirror) */
IF OBJECT_ID(N'[stg].[InventoryTransaction]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[InventoryTransaction]
    (
        [StagingID]              BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]                BIGINT               NOT NULL,
        [SourceDatabase]         SYSNAME              NOT NULL,
        [ExtractedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_InvTxn_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [InventoryTransactionID] BIGINT               NULL,
        [InventoryLotID]         BIGINT               NULL,
        [ProductCode]            VARCHAR(30)          NULL,
        [CentreCode]             VARCHAR(20)          NULL,
        [LotNumber]              VARCHAR(80)          NULL,
        [ExpiryDate]             DATE                 NULL,
        [IsSystemGeneratedLot]   BIT                  NULL,
        [MovementType]           VARCHAR(30)          NULL,
        [QuantityChange]         DECIMAL(18,3)        NULL,
        [SourceDocumentType]     VARCHAR(30)          NULL,
        [SourceDocumentID]       BIGINT               NULL,
        [SourceDocumentLineID]   BIGINT               NULL,
        [PostingReference]       VARCHAR(120)         NULL,
        [OccurredAtUtc]          DATETIME2(3)         NULL,
        [PostedAtUtc]            DATETIME2(3)         NULL,
        [CreatedBy]              NVARCHAR(128)        NULL,
        [Notes]                  NVARCHAR(500)        NULL,

        CONSTRAINT [PK_stg_InventoryTransaction] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[InventoryTransaction]') AND name = N'IX_stg_InvTxn_BatchID_TxnID')
    CREATE NONCLUSTERED INDEX [IX_stg_InvTxn_BatchID_TxnID] ON [stg].[InventoryTransaction] ([BatchID] ASC, [InventoryTransactionID] ASC);
GO

/* 10. stg.DeliveryLine */
IF OBJECT_ID(N'[stg].[DeliveryLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [stg].[DeliveryLine]
    (
        [StagingID]            BIGINT IDENTITY(1,1) NOT NULL,
        [BatchID]              BIGINT               NOT NULL,
        [SourceDatabase]       SYSNAME              NOT NULL,
        [ExtractedAtUtc]       DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_stg_DeliveryLine_ExtractedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [SourceSystemCode]     VARCHAR(30)          NULL,
        [DeliveryID]           BIGINT               NULL,
        [DeliveryLineID]       BIGINT               NULL,
        [DeliveryNumber]       VARCHAR(40)          NULL,
        [SalesOrderID]         BIGINT               NULL,
        [SalesOrderLineID]     BIGINT               NULL,
        [OrderNumber]          VARCHAR(40)          NULL,
        [SourceDeliveryLineID] VARCHAR(60)          NULL,
        [LineNumber]           INT                  NULL,
        [CustomerCode]         VARCHAR(30)          NULL,
        [ProductCode]          VARCHAR(30)          NULL,
        [FulfillingCentreCode] VARCHAR(20)          NULL,
        [CarrierCode]          VARCHAR(30)          NULL,
        [VehicleCode]          VARCHAR(30)          NULL,
        [LotNumber]            VARCHAR(80)          NULL,
        [RouteCode]            VARCHAR(30)          NULL,
        [StopSequence]         INT                  NULL,
        [OrderDate]            DATE                 NULL,
        [PlannedDeliveryDate]  DATE                 NULL,
        [DispatchedAtUtc]      DATETIME2(3)         NULL,
        [DeliveredAtUtc]       DATETIME2(3)         NULL,
        [DeliveryStatus]       VARCHAR(25)          NULL,
        [ProofOfDeliveryRef]   VARCHAR(120)         NULL,
        [ReceivedByName]       VARCHAR(120)         NULL,
        [FailureReason]        VARCHAR(200)         NULL,
        [LineExceptionReason]  VARCHAR(200)         NULL,
        [PlannedQuantity]      DECIMAL(18,3)        NULL,
        [DispatchedQuantity]   DECIMAL(18,3)        NULL,
        [DeliveredQuantity]    DECIMAL(18,3)        NULL,
        [ReturnedQuantity]     DECIMAL(18,3)        NULL,
        [IsDeliveryDeleted]    BIT                  NULL,
        [IsLineDeleted]        BIT                  NULL,
        [SourceModifiedAtUtc]  DATETIME2(3)         NULL,
        [RowHash]              BINARY(32)           NOT NULL,

        CONSTRAINT [PK_stg_DeliveryLine] PRIMARY KEY CLUSTERED ([StagingID] ASC)
    );
END;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[stg].[DeliveryLine]') AND name = N'IX_stg_DeliveryLine_BatchID_SourceKey')
    CREATE NONCLUSTERED INDEX [IX_stg_DeliveryLine_BatchID_SourceKey] ON [stg].[DeliveryLine] ([BatchID] ASC, [SourceSystemCode] ASC, [SourceDeliveryLineID] ASC);
GO
