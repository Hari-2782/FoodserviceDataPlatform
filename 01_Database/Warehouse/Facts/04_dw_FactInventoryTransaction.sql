/*
    Fact DDL      : [dw].[FactInventoryTransaction] (DE_FOOD_DW)
    Grain         : One row per [inventory].[InventoryTransaction] (append-only ledger).
    Idempotency   : UQ_FactInvTxn_SourceID (InventoryTransactionID) &
                    UQ_FactInvTxn_PostingRef (PostingReference).
    Measures      : Additive (QuantityChange signed, AbsoluteQuantity, InboundQuantity,
                    OutboundQuantity). Daily on-hand snapshots belong in deferred
                    FactInventoryDailySnapshot (semi-additive), NOT mixed here.
    SCD2 Lookup   : ProductKey resolved as of CAST(OccurredAtUtc AS DATE).
    Safety        : Non-destructive; ON DELETE NO ACTION on all FKs; rowstore first.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[FactInventoryTransaction]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[FactInventoryTransaction]
    (
        [InventoryTxnFactID]     BIGINT IDENTITY(1,1) NOT NULL,
        [OccurredDateKey]        INT                  NOT NULL,
        [PostedDateKey]          INT                  NOT NULL,
        [ExpiryDateKey]          INT                  NOT NULL,
        [ProductKey]             INT                  NOT NULL,
        [DistributionCentreKey]  INT                  NOT NULL,
        /* Degenerate dimensions */
        [InventoryTransactionID] BIGINT               NOT NULL,
        [InventoryLotID]         BIGINT               NOT NULL,
        [PostingReference]       VARCHAR(120)         NOT NULL,
        [LotNumber]              VARCHAR(80)          NOT NULL,
        [IsSystemGeneratedLot]   BIT                  NOT NULL,
        [MovementType]           VARCHAR(30)          NOT NULL,
        [SourceDocumentType]     VARCHAR(30)          NOT NULL,
        [SourceDocumentID]       BIGINT               NOT NULL,
        [SourceDocumentLineID]   BIGINT               NULL,
        [OccurredAtUtc]          DATETIME2(3)         NOT NULL,
        [PostedAtUtc]            DATETIME2(3)         NOT NULL,
        [CreatedBy]              NVARCHAR(128)        NOT NULL,
        [Notes]                  NVARCHAR(500)        NULL,
        /* Measures */
        [QuantityChange]         DECIMAL(18,3)        NOT NULL,
        [AbsoluteQuantity]       DECIMAL(18,3)        NOT NULL,
        [InboundQuantity]        DECIMAL(18,3)        NOT NULL,
        [OutboundQuantity]       DECIMAL(18,3)        NOT NULL,
        /* Audit */
        [BatchID]                BIGINT               NOT NULL,
        [CreatedAtUtc]           DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactInvTxn_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_FactInventoryTransaction] PRIMARY KEY CLUSTERED ([InventoryTxnFactID] ASC),
        CONSTRAINT [UQ_FactInvTxn_SourceID] UNIQUE NONCLUSTERED ([InventoryTransactionID] ASC),
        CONSTRAINT [UQ_FactInvTxn_PostingRef] UNIQUE NONCLUSTERED ([PostingReference] ASC),
        CONSTRAINT [FK_FactInvTxn_OccurredDate] FOREIGN KEY ([OccurredDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactInvTxn_PostedDate] FOREIGN KEY ([PostedDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactInvTxn_ExpiryDate] FOREIGN KEY ([ExpiryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactInvTxn_Product] FOREIGN KEY ([ProductKey]) REFERENCES [dw].[DimProduct] ([ProductKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactInvTxn_DC] FOREIGN KEY ([DistributionCentreKey]) REFERENCES [dw].[DimDistributionCentre] ([DistributionCentreKey]) ON DELETE NO ACTION,
        CONSTRAINT [CK_FactInvTxn_MovementType] CHECK ([MovementType] IN ('Receipt', 'SalesFulfilment', 'AdjustmentIncrease', 'AdjustmentDecrease', 'TransferDispatch', 'TransferReceipt')),
        CONSTRAINT [CK_FactInvTxn_QtySplit] CHECK ([QuantityChange] = [InboundQuantity] - [OutboundQuantity])
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactInventoryTransaction]') AND name = N'IX_FactInvTxn_OccurredDate_Product')
    CREATE NONCLUSTERED INDEX [IX_FactInvTxn_OccurredDate_Product]
        ON [dw].[FactInventoryTransaction] ([OccurredDateKey] ASC, [ProductKey] ASC)
        INCLUDE ([DistributionCentreKey], [MovementType], [QuantityChange], [InboundQuantity], [OutboundQuantity]);
GO
