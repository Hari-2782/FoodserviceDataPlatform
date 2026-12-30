/*
    View DDL : [logistics].[vw_DeliveryReconciliation]
    Grain    : One row per [sales].[SalesOrderLine] (no join multiplication).
    Purpose  : Reconciles ordered quantities on [sales].[SalesOrderLine] against cumulative
               partial/full delivery quantities across [logistics].[Delivery] and
               [logistics].[DeliveryLine], with an exhaustive partition of all dispatched
               quantities across every non-cancelled DeliveryStatus.

    Business Rules & Assumptions:
        - Soft-deleted deliveries (d.IsDeleted = 1) and soft-deleted delivery lines
          (dl.IsDeleted = 1) are excluded from active fulfilment aggregations and counts.
        - Cancelled deliveries (d.DeliveryStatus = 'Cancelled') contribute ZERO to all
          quantity columns and are counted separately in CancelledDeliveryCount.
        - DispatchedQty is NEVER treated as DeliveredQty.
        - ReturnedQty reflects physically recorded ReturnedQuantity ONLY; it is NEVER
          inferred from DeliveryStatus = 'Returned' and is NOT added to DeliveredQty.
        - Undisposed dispatched stock (DispatchedQuantity - DeliveredQuantity - ReturnedQuantity)
          is exhaustively partitioned by status with NO overlap:
            * InTransitQty            : DeliveryStatus IN ('Dispatched', 'InTransit')
            * PendingRedeliveryQty    : DeliveryStatus = 'PartiallyDelivered'
            * AwaitingReturnQty       : DeliveryStatus = 'Failed'
            * UnreconciledReturnedQty : DeliveryStatus = 'Returned' (incomplete terminal return)
            * ResidualDispatchedQty   : Any other non-cancelled status (e.g., 'Planned', 'Picking',
                                        'Delivered' with residual undisposed dispatched stock)
        - Unconditional mathematical conservation identity across ALL non-cancelled deliveries:
            DispatchedQty = DeliveredQty + ReturnedQty + InTransitQty
                          + PendingRedeliveryQty + AwaitingReturnQty
                          + UnreconciledReturnedQty + ResidualDispatchedQty.
        - FulfilmentStatus precedence:
            1. Deleted / OrderCancelled
            2. ReturnException (never masked by PartiallyDelivered / Fulfilled)
            3. DispatchedException (residual dispatched stock on Planned / Picking / Delivered)
            4. OverDelivered / Fulfilled / PartiallyDelivered
            5. AwaitingReturn / PendingRedelivery / DispatchedPendingDelivery
            6. Returned / Planned / Unplanned
        - RemainingToDeliverQty = OrderedQuantity - DeliveredQty (negative if over-delivered).
        - Read-only view: does not modify SalesOrder, Delivery, or Inventory data.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER VIEW [logistics].[vw_DeliveryReconciliation]
AS
WITH DeliveryAgg AS
(
    SELECT
        dl.[SalesOrderLineID],
        COUNT_BIG(DISTINCT CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN d.[DeliveryID] END) AS [ActiveDeliveryCount],
        COUNT_BIG(DISTINCT CASE WHEN d.[DeliveryStatus] =  'Cancelled' THEN d.[DeliveryID] END) AS [CancelledDeliveryCount],
        CAST(ISNULL(SUM(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN dl.[PlannedQuantity]    ELSE 0 END), 0) AS DECIMAL(18,3)) AS [PlannedQty],
        CAST(ISNULL(SUM(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN dl.[DispatchedQuantity] ELSE 0 END), 0) AS DECIMAL(18,3)) AS [DispatchedQty],
        CAST(ISNULL(SUM(CASE
            WHEN d.[DeliveryStatus] IN ('Dispatched', 'InTransit')
            THEN dl.[DispatchedQuantity] - dl.[DeliveredQuantity] - dl.[ReturnedQuantity]
            ELSE 0
        END), 0) AS DECIMAL(18,3)) AS [InTransitQty],
        CAST(ISNULL(SUM(CASE
            WHEN d.[DeliveryStatus] = 'PartiallyDelivered'
            THEN dl.[DispatchedQuantity] - dl.[DeliveredQuantity] - dl.[ReturnedQuantity]
            ELSE 0
        END), 0) AS DECIMAL(18,3)) AS [PendingRedeliveryQty],
        CAST(ISNULL(SUM(CASE
            WHEN d.[DeliveryStatus] = 'Failed'
            THEN dl.[DispatchedQuantity] - dl.[DeliveredQuantity] - dl.[ReturnedQuantity]
            ELSE 0
        END), 0) AS DECIMAL(18,3)) AS [AwaitingReturnQty],
        CAST(ISNULL(SUM(CASE
            WHEN d.[DeliveryStatus] = 'Returned'
            THEN dl.[DispatchedQuantity] - dl.[DeliveredQuantity] - dl.[ReturnedQuantity]
            ELSE 0
        END), 0) AS DECIMAL(18,3)) AS [UnreconciledReturnedQty],
        CAST(ISNULL(SUM(CASE
            WHEN d.[DeliveryStatus] NOT IN ('Cancelled', 'Dispatched', 'InTransit', 'PartiallyDelivered', 'Failed', 'Returned')
            THEN dl.[DispatchedQuantity] - dl.[DeliveredQuantity] - dl.[ReturnedQuantity]
            ELSE 0
        END), 0) AS DECIMAL(18,3)) AS [ResidualDispatchedQty],
        CAST(ISNULL(SUM(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN dl.[DeliveredQuantity]  ELSE 0 END), 0) AS DECIMAL(18,3)) AS [DeliveredQty],
        CAST(ISNULL(SUM(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN dl.[ReturnedQuantity]   ELSE 0 END), 0) AS DECIMAL(18,3)) AS [ReturnedQty],
        MAX(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN d.[PlannedDeliveryDate] END) AS [LastPlannedDeliveryDate],
        MAX(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN d.[DispatchedAtUtc]     END) AS [LastDispatchedAtUtc],
        MAX(CASE WHEN d.[DeliveryStatus] <> 'Cancelled' THEN d.[DeliveredAtUtc]      END) AS [LastDeliveredAtUtc]
    FROM [logistics].[Delivery] AS d
    INNER JOIN [logistics].[DeliveryLine] AS dl
        ON d.[DeliveryID]   = dl.[DeliveryID]
       AND d.[SalesOrderID] = dl.[SalesOrderID]
    WHERE d.[IsDeleted]  = 0
      AND dl.[IsDeleted] = 0
    GROUP BY dl.[SalesOrderLineID]
)
SELECT
    so.[SalesOrderID],
    so.[OrderNumber],
    sol.[SalesOrderLineID],
    sol.[LineNumber] AS [SalesOrderLineNumber],
    so.[CustomerID],
    c.[CustomerCode],
    c.[CustomerName],
    so.[DistributionCentreID] AS [OrderDistributionCentreID],
    sol.[ProductID],
    p.[ProductCode],
    p.[ProductName],
    so.[OrderDate],
    so.[RequiredDeliveryDate],
    so.[OrderStatus],
    so.[IsDeleted] AS [IsOrderDeleted],
    sol.[IsDeleted] AS [IsOrderLineDeleted],
    sol.[OrderedQuantity],
    ISNULL(da.[ActiveDeliveryCount], 0)    AS [ActiveDeliveryCount],
    ISNULL(da.[CancelledDeliveryCount], 0) AS [CancelledDeliveryCount],
    CAST(ISNULL(da.[PlannedQty], 0)              AS DECIMAL(18,3)) AS [PlannedQty],
    CAST(ISNULL(da.[DispatchedQty], 0)           AS DECIMAL(18,3)) AS [DispatchedQty],
    CAST(ISNULL(da.[InTransitQty], 0)            AS DECIMAL(18,3)) AS [InTransitQty],
    CAST(ISNULL(da.[PendingRedeliveryQty], 0)    AS DECIMAL(18,3)) AS [PendingRedeliveryQty],
    CAST(ISNULL(da.[AwaitingReturnQty], 0)       AS DECIMAL(18,3)) AS [AwaitingReturnQty],
    CAST(ISNULL(da.[UnreconciledReturnedQty], 0) AS DECIMAL(18,3)) AS [UnreconciledReturnedQty],
    CAST(ISNULL(da.[ResidualDispatchedQty], 0)   AS DECIMAL(18,3)) AS [ResidualDispatchedQty],
    CAST(ISNULL(da.[DeliveredQty], 0)            AS DECIMAL(18,3)) AS [DeliveredQty],
    CAST(ISNULL(da.[ReturnedQty], 0)             AS DECIMAL(18,3)) AS [ReturnedQty],
    CAST(sol.[OrderedQuantity] - ISNULL(da.[DispatchedQty], 0) AS DECIMAL(18,3)) AS [RemainingToDispatchQty],
    CAST(sol.[OrderedQuantity] - ISNULL(da.[DeliveredQty], 0)  AS DECIMAL(18,3)) AS [RemainingToDeliverQty],
    CAST(CASE WHEN ISNULL(da.[DispatchedQty], 0) > sol.[OrderedQuantity] THEN 1 ELSE 0 END AS BIT) AS [IsOverDispatched],
    CAST(CASE WHEN ISNULL(da.[DeliveredQty], 0)  > sol.[OrderedQuantity] THEN 1 ELSE 0 END AS BIT) AS [IsOverDelivered],
    CASE
        WHEN sol.[IsDeleted] = 1 OR so.[IsDeleted] = 1               THEN 'Deleted'
        WHEN so.[OrderStatus] = 'Cancelled'                          THEN 'OrderCancelled'
        WHEN ISNULL(da.[UnreconciledReturnedQty], 0) > 0             THEN 'ReturnException'
        WHEN ISNULL(da.[ResidualDispatchedQty], 0) > 0               THEN 'DispatchedException'
        WHEN ISNULL(da.[DeliveredQty], 0) > sol.[OrderedQuantity]    THEN 'OverDelivered'
        WHEN ISNULL(da.[DeliveredQty], 0) = sol.[OrderedQuantity]    THEN 'Fulfilled'
        WHEN ISNULL(da.[DeliveredQty], 0) > 0                        THEN 'PartiallyDelivered'
        WHEN ISNULL(da.[AwaitingReturnQty], 0) > 0                   THEN 'AwaitingReturn'
        WHEN ISNULL(da.[PendingRedeliveryQty], 0) > 0                THEN 'PendingRedelivery'
        WHEN ISNULL(da.[InTransitQty], 0) > 0                        THEN 'DispatchedPendingDelivery'
        WHEN ISNULL(da.[ReturnedQty], 0) > 0                         THEN 'Returned'
        WHEN ISNULL(da.[PlannedQty], 0) > 0                          THEN 'Planned'
        ELSE 'Unplanned'
    END AS [FulfilmentStatus],
    da.[LastPlannedDeliveryDate],
    da.[LastDispatchedAtUtc],
    da.[LastDeliveredAtUtc]
FROM [sales].[SalesOrderLine] AS sol
INNER JOIN [sales].[SalesOrder] AS so
    ON sol.[SalesOrderID] = so.[SalesOrderID]
INNER JOIN [core].[Customer] AS c
    ON so.[CustomerID] = c.[CustomerID]
INNER JOIN [core].[Product] AS p
    ON sol.[ProductID] = p.[ProductID]
LEFT JOIN DeliveryAgg AS da
    ON sol.[SalesOrderLineID] = da.[SalesOrderLineID];
GO
