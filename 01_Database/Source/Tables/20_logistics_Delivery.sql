/*
    Table DDL    : [logistics].[Delivery]
    Deploy Order : 3 of 5 (depends on [sales].[SalesOrder], [core].[Customer],
                   [core].[DistributionCentre], [logistics].[Carrier], [logistics].[Vehicle])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Integrity    :
        - Exposes UQ_Delivery_DeliveryAndOrder (DeliveryID, SalesOrderID) so
          [logistics].[DeliveryLine] enforces cross-table order consistency via composite FK.
        - Enforces FK_Delivery_SalesOrderCustomer (SalesOrderID, CustomerID) so a delivery
          can never attach a SalesOrder to the wrong Customer.
        - Enforces FK_Delivery_VehicleCarrier (VehicleID, CarrierID) + CK_Delivery_VehicleRequiresCarrier
          so SQL Server MATCH SIMPLE nullability cannot bypass carrier/vehicle consistency.
        - DistributionCentreID is intentionally NOT locked to SalesOrder.DistributionCentreID
          to support alternate-DC/overflow/cross-DC fulfilment.
        - Vehicle.DistributionCentreID is intentionally NOT locked to Delivery.DistributionCentreID
          to allow cross-DC fleet borrowing.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[logistics].[Delivery]', N'U') IS NULL
BEGIN
    CREATE TABLE [logistics].[Delivery]
    (
        [DeliveryID]           BIGINT IDENTITY(1,1) NOT NULL,
        [SourceSystemCode]     VARCHAR(30)          NOT NULL
            CONSTRAINT [DF_Delivery_SourceSystemCode] DEFAULT ('ERP_OPS'),
        [SourceDeliveryID]     VARCHAR(50)          NOT NULL,
        [DeliveryNumber]       VARCHAR(40)          NOT NULL,
        [SalesOrderID]         BIGINT               NOT NULL,
        [CustomerID]           BIGINT               NOT NULL,
        [DistributionCentreID] INT                  NOT NULL,
        [CarrierID]            INT                  NULL,
        [VehicleID]            INT                  NULL,
        [RouteCode]            VARCHAR(30)          NULL,
        [StopSequence]         INT                  NULL,
        [PlannedDeliveryDate]  DATE                 NOT NULL,
        [DispatchedAtUtc]      DATETIME2(3)         NULL,
        [DeliveredAtUtc]       DATETIME2(3)         NULL,
        [DeliveryStatus]       VARCHAR(25)          NOT NULL
            CONSTRAINT [DF_Delivery_DeliveryStatus] DEFAULT ('Planned'),
        [ProofOfDeliveryRef]   VARCHAR(120)         NULL,
        [ReceivedByName]       VARCHAR(120)         NULL,
        [FailureReason]        VARCHAR(200)         NULL,
        [IsDeleted]            BIT                  NOT NULL
            CONSTRAINT [DF_Delivery_IsDeleted] DEFAULT ((0)),
        [CreatedAtUtc]         DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_Delivery_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [ModifiedAtUtc]        DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_Delivery_ModifiedAtUtc] DEFAULT (SYSUTCDATETIME()),
        [RowVer]               ROWVERSION           NOT NULL,

        CONSTRAINT [PK_Delivery]
            PRIMARY KEY CLUSTERED ([DeliveryID] ASC),

        CONSTRAINT [UQ_Delivery_SourceKey]
            UNIQUE NONCLUSTERED ([SourceSystemCode] ASC, [SourceDeliveryID] ASC),

        CONSTRAINT [UQ_Delivery_Number]
            UNIQUE NONCLUSTERED ([DeliveryNumber] ASC),

        CONSTRAINT [UQ_Delivery_DeliveryAndOrder]
            UNIQUE NONCLUSTERED ([DeliveryID] ASC, [SalesOrderID] ASC),

        CONSTRAINT [FK_Delivery_SalesOrderCustomer]
            FOREIGN KEY ([SalesOrderID], [CustomerID])
            REFERENCES [sales].[SalesOrder] ([SalesOrderID], [CustomerID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Delivery_Customer]
            FOREIGN KEY ([CustomerID])
            REFERENCES [core].[Customer] ([CustomerID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Delivery_DistributionCentre]
            FOREIGN KEY ([DistributionCentreID])
            REFERENCES [core].[DistributionCentre] ([DistributionCentreID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Delivery_Carrier]
            FOREIGN KEY ([CarrierID])
            REFERENCES [logistics].[Carrier] ([CarrierID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Delivery_VehicleCarrier]
            FOREIGN KEY ([VehicleID], [CarrierID])
            REFERENCES [logistics].[Vehicle] ([VehicleID], [CarrierID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_Delivery_VehicleRequiresCarrier]
            CHECK ([VehicleID] IS NULL OR [CarrierID] IS NOT NULL),

        CONSTRAINT [CK_Delivery_DeliveryStatus]
            CHECK ([DeliveryStatus] IN (
                'Planned', 'Picking', 'Dispatched', 'InTransit',
                'Delivered', 'PartiallyDelivered', 'Failed', 'Returned', 'Cancelled'
            )),

        CONSTRAINT [CK_Delivery_StopSequence]
            CHECK ([StopSequence] IS NULL OR [StopSequence] > (0)),

        CONSTRAINT [CK_Delivery_DispatchTimestamp]
            CHECK (
                ([DeliveryStatus] IN ('Dispatched', 'InTransit', 'Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
                    AND [DispatchedAtUtc] IS NOT NULL)
                OR [DeliveryStatus] NOT IN ('Dispatched', 'InTransit', 'Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
            ),

        CONSTRAINT [CK_Delivery_DeliveredTimestamp]
            CHECK (
                ([DeliveryStatus] = 'Delivered' AND [DeliveredAtUtc] IS NOT NULL)
                OR [DeliveryStatus] <> 'Delivered'
            ),

        CONSTRAINT [CK_Delivery_FailureReason]
            CHECK (
                ([DeliveryStatus] = 'Failed' AND [FailureReason] IS NOT NULL AND LEN(LTRIM(RTRIM([FailureReason]))) > (0))
                OR [DeliveryStatus] <> 'Failed'
            ),

        CONSTRAINT [CK_Delivery_TimestampOrder]
            CHECK ([DeliveredAtUtc] IS NULL OR [DispatchedAtUtc] IS NULL OR [DeliveredAtUtc] >= [DispatchedAtUtc])
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[Delivery]')
      AND name = N'IX_Delivery_PlannedDate_Status'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Delivery_PlannedDate_Status]
        ON [logistics].[Delivery] ([PlannedDeliveryDate] ASC, [DeliveryStatus] ASC)
        INCLUDE ([CustomerID], [DistributionCentreID], [CarrierID]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[Delivery]')
      AND name = N'IX_Delivery_SalesOrderID_PlannedDate'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Delivery_SalesOrderID_PlannedDate]
        ON [logistics].[Delivery] ([SalesOrderID] ASC, [PlannedDeliveryDate] DESC)
        INCLUDE ([DeliveryStatus]);
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[Delivery]')
      AND name = N'IX_Delivery_Route_Stop'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Delivery_Route_Stop]
        ON [logistics].[Delivery] ([RouteCode] ASC, [StopSequence] ASC)
        WHERE [RouteCode] IS NOT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[Delivery]')
      AND name = N'IX_Delivery_ModifiedAtUtc'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_Delivery_ModifiedAtUtc]
        ON [logistics].[Delivery] ([ModifiedAtUtc] ASC, [DeliveryID] ASC);
END;
GO
