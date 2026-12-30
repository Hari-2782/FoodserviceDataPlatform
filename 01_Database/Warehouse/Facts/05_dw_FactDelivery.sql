/*
    Fact DDL      : [dw].[FactDelivery] (DE_FOOD_DW)
    Grain         : One row per [logistics].[DeliveryLine].
    Lineage       : Retains OrderNumber, SalesOrderID, and SalesOrderLineID as degenerate keys;
                    never join directly to FactSales without pre-aggregation (avoids fan-out).
    Idempotency   : UQ_FactDelivery_SourceKey (SourceSystemCode, SourceDeliveryLineID).
    Measures      : Additive (PlannedQuantity, DispatchedQuantity, DeliveredQuantity,
                    ReturnedQuantity, ShortQuantity); Non-additive (DispatchToDeliveryHours,
                    IsDeliveredOnTime, IsInFull, IsOTIF).
    SCD2 Lookup   : CustomerKey & ProductKey resolved as of COALESCE(DispatchedAtUtc, PlannedDeliveryDate).
    Note          : DistributionCentreKey represents the FULFILLING DC (Delivery.DistributionCentreID).
    Safety        : Non-destructive; ON DELETE NO ACTION on all FKs; rowstore first.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[FactDelivery]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[FactDelivery]
    (
        [DeliveryFactID]          BIGINT IDENTITY(1,1) NOT NULL,
        [PlannedDeliveryDateKey]  INT                  NOT NULL,
        [DispatchedDateKey]       INT                  NOT NULL,
        [DeliveredDateKey]        INT                  NOT NULL,
        [OrderDateKey]            INT                  NOT NULL,
        [CustomerKey]             BIGINT               NOT NULL,
        [ProductKey]              INT                  NOT NULL,
        [DistributionCentreKey]   INT                  NOT NULL,
        [CarrierKey]              INT                  NOT NULL,
        /* Degenerate dimensions */
        [SourceSystemCode]        VARCHAR(30)          NOT NULL,
        [DeliveryID]              BIGINT               NOT NULL,
        [DeliveryLineID]          BIGINT               NOT NULL,
        [DeliveryNumber]          VARCHAR(40)          NOT NULL,
        [SalesOrderID]            BIGINT               NOT NULL,
        [SalesOrderLineID]        BIGINT               NOT NULL,
        [OrderNumber]             VARCHAR(40)          NOT NULL,
        [SourceDeliveryLineID]    VARCHAR(60)          NOT NULL,
        [LineNumber]              INT                  NOT NULL,
        [RouteCode]               VARCHAR(30)          NULL,
        [StopSequence]            INT                  NULL,
        [VehicleCode]             VARCHAR(30)          NULL,
        [LotNumber]               VARCHAR(80)          NULL,
        [DeliveryStatus]          VARCHAR(25)          NOT NULL,
        [ProofOfDeliveryRef]      VARCHAR(120)         NULL,
        [ReceivedByName]          VARCHAR(120)         NULL,
        [FailureReason]           VARCHAR(200)         NULL,
        [LineExceptionReason]     VARCHAR(200)         NULL,
        [DispatchedAtUtc]         DATETIME2(3)         NULL,
        [DeliveredAtUtc]          DATETIME2(3)         NULL,
        [IsDeliveryDeleted]       BIT                  NOT NULL,
        [IsLineDeleted]           BIT                  NOT NULL,
        /* Measures */
        [PlannedQuantity]         DECIMAL(18,3)        NOT NULL,
        [DispatchedQuantity]      DECIMAL(18,3)        NOT NULL,
        [DeliveredQuantity]       DECIMAL(18,3)        NOT NULL,
        [ReturnedQuantity]        DECIMAL(18,3)        NOT NULL,
        [ShortQuantity]           DECIMAL(18,3)        NOT NULL,
        [DispatchToDeliveryHours] DECIMAL(10,2)        NULL,
        [IsDeliveredOnTime]       BIT                  NULL,
        [IsInFull]                BIT                  NULL,
        [IsOTIF]                  BIT                  NULL,
        /* Lineage & audit */
        [RowHash]                 BINARY(32)           NOT NULL,
        [BatchID]                 BIGINT               NOT NULL,
        [CreatedAtUtc]            DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactDelivery_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]           DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_FactDelivery_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_FactDelivery] PRIMARY KEY CLUSTERED ([DeliveryFactID] ASC),
        CONSTRAINT [UQ_FactDelivery_SourceKey] UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceDeliveryLineID] ASC),
        CONSTRAINT [FK_FactDelivery_PlannedDate] FOREIGN KEY ([PlannedDeliveryDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_DispatchedDate] FOREIGN KEY ([DispatchedDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_DeliveredDate] FOREIGN KEY ([DeliveredDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_OrderDate] FOREIGN KEY ([OrderDateKey]) REFERENCES [dw].[DimDate] ([DateKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_Customer] FOREIGN KEY ([CustomerKey]) REFERENCES [dw].[DimCustomer] ([CustomerKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_Product] FOREIGN KEY ([ProductKey]) REFERENCES [dw].[DimProduct] ([ProductKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_DC] FOREIGN KEY ([DistributionCentreKey]) REFERENCES [dw].[DimDistributionCentre] ([DistributionCentreKey]) ON DELETE NO ACTION,
        CONSTRAINT [FK_FactDelivery_Carrier] FOREIGN KEY ([CarrierKey]) REFERENCES [dw].[DimCarrier] ([CarrierKey]) ON DELETE NO ACTION,
        CONSTRAINT [CK_FactDelivery_OutcomeBalance] CHECK (([DeliveredQuantity] + [ReturnedQuantity]) <= [DispatchedQuantity])
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactDelivery]') AND name = N'IX_FactDelivery_PlannedDate_Carrier')
    CREATE NONCLUSTERED INDEX [IX_FactDelivery_PlannedDate_Carrier]
        ON [dw].[FactDelivery] ([PlannedDeliveryDateKey] ASC, [CarrierKey] ASC)
        INCLUDE ([DistributionCentreKey], [DeliveryStatus], [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity], [IsOTIF]);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dw].[FactDelivery]') AND name = N'IX_FactDelivery_SalesOrderLineID')
    CREATE NONCLUSTERED INDEX [IX_FactDelivery_SalesOrderLineID]
        ON [dw].[FactDelivery] ([SalesOrderLineID] ASC)
        INCLUDE ([DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity]);
GO
