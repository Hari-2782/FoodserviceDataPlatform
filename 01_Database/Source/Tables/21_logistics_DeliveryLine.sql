/*
    Table DDL    : [logistics].[DeliveryLine]
    Deploy Order : 4 of 5 (depends on [logistics].[Delivery], [sales].[SalesOrderLine],
                   [inventory].[InventoryLot])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Integrity    : Enforces BOTH composite foreign keys (Option A):
                     - FK_DeliveryLine_DeliveryOrder (DeliveryID, SalesOrderID)
                     - FK_DeliveryLine_SalesOrderLine (SalesOrderID, SalesOrderLineID)
                   guaranteeing structurally that every DeliveryLine belongs to the exact
                   same SalesOrderID as its parent Delivery header.
    Phase 2 Note : InventoryLotID is intentionally optional here. The future dispatch
                   procedure (logistics.usp_DispatchDelivery) must validate that:
                     1. InventoryLot belongs to the relevant ProductID.
                     2. InventoryLot belongs to Delivery.DistributionCentreID.
                     3. InventoryLot is eligible for fulfilment (e.g., not expired).
                     4. Dispatch cannot exceed AvailableQuantity and aggregate dispatched
                        quantity across deliveries cannot exceed OrderedQuantity.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[logistics].[DeliveryLine]', N'U') IS NULL
BEGIN
    CREATE TABLE [logistics].[DeliveryLine]
    (
        [DeliveryLineID]       BIGINT IDENTITY(1,1) NOT NULL,
        [DeliveryID]           BIGINT               NOT NULL,
        [SalesOrderID]         BIGINT               NOT NULL,
        [SalesOrderLineID]     BIGINT               NOT NULL,
        [LineNumber]           INT                  NOT NULL,
        [SourceSystemCode]     VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_DeliveryLine_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceDeliveryLineID] VARCHAR(60)          NOT NULL,
        [InventoryLotID]       BIGINT               NULL,
        [PlannedQuantity]      DECIMAL(18,3)        NOT NULL,
        [DispatchedQuantity]   DECIMAL(18,3)        NOT NULL
            CONSTRAINT [DF_DeliveryLine_DispatchedQuantity] DEFAULT ((0)),
        [DeliveredQuantity]    DECIMAL(18,3)        NOT NULL
            CONSTRAINT [DF_DeliveryLine_DeliveredQuantity] DEFAULT ((0)),
        [ReturnedQuantity]     DECIMAL(18,3)        NOT NULL
            CONSTRAINT [DF_DeliveryLine_ReturnedQuantity] DEFAULT ((0)),
        [LineExceptionReason]  VARCHAR(200)         NULL,
        [IsDeleted]            BIT                  NOT NULL
            CONSTRAINT [DF_DeliveryLine_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DeliveryLine_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DeliveryLine_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]               ROWVERSION           NOT NULL,

        CONSTRAINT [PK_DeliveryLine]
            PRIMARY KEY CLUSTERED ([DeliveryLineID] ASC),

        CONSTRAINT [UQ_DeliveryLine_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceDeliveryLineID] ASC),

        CONSTRAINT [UQ_DeliveryLine_DeliveryLineNumber]
            UNIQUE NONCLUSTERED ([DeliveryID] ASC, [LineNumber] ASC),

        CONSTRAINT [FK_DeliveryLine_DeliveryOrder]
            FOREIGN KEY ([DeliveryID], [SalesOrderID])
            REFERENCES [logistics].[Delivery] ([DeliveryID], [SalesOrderID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_DeliveryLine_SalesOrderLine]
            FOREIGN KEY ([SalesOrderID], [SalesOrderLineID])
            REFERENCES [sales].[SalesOrderLine] ([SalesOrderID], [SalesOrderLineID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_DeliveryLine_InventoryLot]
            FOREIGN KEY ([InventoryLotID])
            REFERENCES [inventory].[InventoryLot] ([InventoryLotID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_DeliveryLine_LineNumber]
            CHECK ([LineNumber] > (0)),

        CONSTRAINT [CK_DeliveryLine_PlannedQuantity]
            CHECK ([PlannedQuantity] > (0)),

        CONSTRAINT [CK_DeliveryLine_DispatchedQuantity]
            CHECK ([DispatchedQuantity] >= (0) AND [DispatchedQuantity] <= [PlannedQuantity]),

        CONSTRAINT [CK_DeliveryLine_DeliveredQuantity]
            CHECK ([DeliveredQuantity] >= (0)),

        CONSTRAINT [CK_DeliveryLine_ReturnedQuantity]
            CHECK ([ReturnedQuantity] >= (0)),

        CONSTRAINT [CK_DeliveryLine_OutcomeBalance]
            CHECK (([DeliveredQuantity] + [ReturnedQuantity]) <= [DispatchedQuantity])
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[DeliveryLine]')
      AND name = N'IX_DeliveryLine_SalesOrderLineID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DeliveryLine_SalesOrderLineID]
        ON [logistics].[DeliveryLine] ([SalesOrderLineID] ASC)
        INCLUDE ([DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[DeliveryLine]')
      AND name = N'IX_DeliveryLine_InventoryLotID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DeliveryLine_InventoryLotID]
        ON [logistics].[DeliveryLine] ([InventoryLotID] ASC)
        WHERE [InventoryLotID] IS NOT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[DeliveryLine]')
      AND name = N'IX_DeliveryLine_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DeliveryLine_ModifiedAtUtc]
        ON [logistics].[DeliveryLine] ([ModifiedAtUtc] ASC, [DeliveryLineID] ASC);
END;
GO
