/*
    View DDL : [inventory].[vw_InventoryReconciliation]
    Purpose  : Reconciles current-state [inventory].[InventoryBalance] quantities against the
               signed aggregation of [inventory].[InventoryTransaction] per InventoryLotID.
               Handles missing balance rows and lots with balances but no ledger rows without
               duplicate aggregation.

    Assumptions:
        - Every change to InventoryBalance.OnHandQuantity is accompanied by a signed row in
          InventoryTransaction.QuantityChange:
            inbound  (+): Receipt, AdjustmentIncrease, TransferReceipt
            outbound (-): SalesFulfilment, AdjustmentDecrease, TransferDispatch
        - Initial OnHandQuantity before any movement is 0.
        - ReservedQuantity is tracked on InventoryBalance only and is NOT represented as a
          ledger QuantityChange; AvailableQuantity = OnHandQuantity - ReservedQuantity.
        - This view is read-only and modifies no business rules or stored data.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER VIEW [inventory].[vw_InventoryReconciliation]
AS
WITH LedgerByLot AS
(
    SELECT
        t.[InventoryLotID],
        COUNT_BIG(*) AS [TransactionCount],
        CAST(ISNULL(SUM(t.[QuantityChange]), 0) AS DECIMAL(18,3)) AS [LedgerNetQuantity],
        MAX(t.[PostedAtUtc]) AS [LastLedgerPostedAtUtc]
    FROM [inventory].[InventoryTransaction] AS t
    GROUP BY t.[InventoryLotID]
),
ReconciledLots AS
(
    SELECT
        COALESCE(b.[InventoryLotID], l.[InventoryLotID]) AS [InventoryLotID],
        CASE WHEN b.[InventoryLotID] IS NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS [IsMissingBalance],
        CASE WHEN l.[InventoryLotID] IS NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS [IsMissingTransactions],
        CAST(ISNULL(b.[OnHandQuantity], 0) AS DECIMAL(18,3)) AS [OnHandQuantity],
        CAST(ISNULL(b.[ReservedQuantity], 0) AS DECIMAL(18,3)) AS [ReservedQuantity],
        CAST(ISNULL(b.[AvailableQuantity], 0) AS DECIMAL(18,3)) AS [AvailableQuantity],
        ISNULL(l.[TransactionCount], 0) AS [TransactionCount],
        CAST(ISNULL(l.[LedgerNetQuantity], 0) AS DECIMAL(18,3)) AS [LedgerNetQuantity],
        CAST(ISNULL(b.[OnHandQuantity], 0) - ISNULL(l.[LedgerNetQuantity], 0) AS DECIMAL(18,3)) AS [VarianceQuantity],
        b.[LastMovementAtUtc],
        l.[LastLedgerPostedAtUtc]
    FROM [inventory].[InventoryBalance] AS b
    FULL OUTER JOIN LedgerByLot AS l
        ON b.[InventoryLotID] = l.[InventoryLotID]
)
SELECT
    r.[InventoryLotID],
    lot.[ProductID],
    lot.[DistributionCentreID],
    lot.[LotNumber],
    lot.[ExpiryDate],
    r.[IsMissingBalance],
    r.[IsMissingTransactions],
    r.[OnHandQuantity],
    r.[ReservedQuantity],
    r.[AvailableQuantity],
    r.[TransactionCount],
    r.[LedgerNetQuantity],
    r.[VarianceQuantity],
    r.[LastMovementAtUtc],
    r.[LastLedgerPostedAtUtc],
    CASE
        WHEN r.[IsMissingBalance] = 0
         AND r.[VarianceQuantity] = 0
        THEN CAST(1 AS BIT)
        ELSE CAST(0 AS BIT)
    END AS [IsReconciled]
FROM ReconciledLots AS r
LEFT JOIN [inventory].[InventoryLot] AS lot
    ON r.[InventoryLotID] = lot.[InventoryLotID];
GO
