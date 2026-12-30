/*
    View DDL : [procurement].[vw_PurchaseOrderReconciliation]
    Purpose  : Reconciles header financial totals against PO lines AND aggregates partial/full
               goods receipts (excluding deleted lines and cancelled receipts) per PurchaseOrderID.
               Flags over-accepted quantities (TotalAcceptedQty > TotalOrderedQty) and derives
               expected receiving status without row-by-row triggers.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER VIEW [procurement].[vw_PurchaseOrderReconciliation]
AS
WITH LineTotals AS
(
    SELECT
        l.[PurchaseOrderID],
        COUNT_BIG(*) AS [LineCount],
        CAST(ISNULL(SUM(l.[OrderedQuantity]), 0) AS DECIMAL(18,3)) AS [TotalOrderedQty],
        CAST(ISNULL(SUM(l.[GrossLineAmount]), 0) AS DECIMAL(19,4)) AS [LineSubTotalAmount],
        CAST(ISNULL(SUM(l.[DiscountAmount]), 0) AS DECIMAL(19,4))  AS [LineDiscountTotalAmount],
        CAST(ISNULL(SUM(l.[NetLineTotal]), 0) AS DECIMAL(19,4))    AS [LineNetTotalAmount]
    FROM [procurement].[PurchaseOrderLine] AS l
    WHERE l.[IsDeleted] = 0
    GROUP BY l.[PurchaseOrderID]
),
ReceiptTotals AS
(
    SELECT
        r.[PurchaseOrderID],
        COUNT_BIG(DISTINCT r.[PurchaseReceiptID]) AS [ReceiptCount],
        CAST(ISNULL(SUM(rl.[ReceivedQuantity]), 0) AS DECIMAL(18,3)) AS [TotalReceivedQty],
        CAST(ISNULL(SUM(rl.[AcceptedQuantity]), 0) AS DECIMAL(18,3)) AS [TotalAcceptedQty],
        CAST(ISNULL(SUM(rl.[RejectedQuantity]), 0) AS DECIMAL(18,3)) AS [TotalRejectedQty]
    FROM [procurement].[PurchaseReceipt] AS r
    JOIN [procurement].[PurchaseReceiptLine] AS rl
        ON r.[PurchaseReceiptID] = rl.[PurchaseReceiptID]
       AND r.[PurchaseOrderID]   = rl.[PurchaseOrderID]
    WHERE r.[IsDeleted] = 0
      AND r.[ReceiptStatus] <> 'Cancelled'
      AND rl.[IsDeleted] = 0
    GROUP BY r.[PurchaseOrderID]
)
SELECT
    po.[PurchaseOrderID],
    po.[PurchaseOrderNumber],
    po.[OrderStatus],
    po.[IsDeleted],
    ISNULL(lt.[LineCount], 0) AS [LineCount],
    po.[SubTotalAmount] AS [HeaderSubTotalAmount],
    ISNULL(lt.[LineSubTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [LineSubTotalAmount],
    po.[SubTotalAmount] - ISNULL(lt.[LineSubTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [SubTotalVariance],
    po.[DiscountTotalAmount] AS [HeaderDiscountTotalAmount],
    ISNULL(lt.[LineDiscountTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [LineDiscountTotalAmount],
    po.[DiscountTotalAmount] - ISNULL(lt.[LineDiscountTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [DiscountVariance],
    po.[TaxTotalAmount],
    po.[OrderTotalAmount] AS [HeaderOrderTotalAmount],
    CAST(ISNULL(lt.[LineNetTotalAmount], 0) + po.[TaxTotalAmount] AS DECIMAL(19,4)) AS [ExpectedOrderTotalAmount],
    po.[OrderTotalAmount] - CAST(ISNULL(lt.[LineNetTotalAmount], 0) + po.[TaxTotalAmount] AS DECIMAL(19,4)) AS [OrderTotalVariance],
    CASE
        WHEN po.[SubTotalAmount] = ISNULL(lt.[LineSubTotalAmount], 0)
         AND po.[DiscountTotalAmount] = ISNULL(lt.[LineDiscountTotalAmount], 0)
         AND po.[OrderTotalAmount] = ISNULL(lt.[LineNetTotalAmount], 0) + po.[TaxTotalAmount]
        THEN CAST(1 AS BIT)
        ELSE CAST(0 AS BIT)
    END AS [IsFinancialReconciled],
    ISNULL(rt.[ReceiptCount], 0) AS [ReceiptCount],
    ISNULL(lt.[TotalOrderedQty], CAST(0 AS DECIMAL(18,3))) AS [TotalOrderedQty],
    ISNULL(rt.[TotalReceivedQty], CAST(0 AS DECIMAL(18,3))) AS [TotalReceivedQty],
    ISNULL(rt.[TotalAcceptedQty], CAST(0 AS DECIMAL(18,3))) AS [TotalAcceptedQty],
    ISNULL(rt.[TotalRejectedQty], CAST(0 AS DECIMAL(18,3))) AS [TotalRejectedQty],
    CAST(ISNULL(lt.[TotalOrderedQty], 0) - ISNULL(rt.[TotalAcceptedQty], 0) AS DECIMAL(18,3)) AS [OutstandingQty],
    CASE
        WHEN ISNULL(rt.[TotalAcceptedQty], 0) > ISNULL(lt.[TotalOrderedQty], 0)
        THEN CAST(1 AS BIT)
        ELSE CAST(0 AS BIT)
    END AS [IsOverAccepted],
    CASE
        WHEN po.[OrderStatus] = 'Cancelled' THEN 'Cancelled'
        WHEN ISNULL(rt.[TotalAcceptedQty], 0) = 0 THEN 'NotReceived'
        WHEN ISNULL(rt.[TotalAcceptedQty], 0) < ISNULL(lt.[TotalOrderedQty], 0) THEN 'PartiallyReceived'
        WHEN ISNULL(rt.[TotalAcceptedQty], 0) = ISNULL(lt.[TotalOrderedQty], 0) THEN 'FullyReceived'
        ELSE 'OverAccepted'
    END AS [DerivedReceiptStatus]
FROM [procurement].[PurchaseOrder] AS po
LEFT JOIN LineTotals AS lt
    ON po.[PurchaseOrderID] = lt.[PurchaseOrderID]
LEFT JOIN ReceiptTotals AS rt
    ON po.[PurchaseOrderID] = rt.[PurchaseOrderID];
GO
