/*
    View DDL : [sales].[vw_SalesOrderReconciliation]
    Purpose  : Reconciles header-level summary totals on [sales].[SalesOrder] against
               aggregated non-deleted line items on [sales].[SalesOrderLine].
               Used by ETL reconciliation and data-quality tests instead of row-by-row triggers.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER VIEW [sales].[vw_SalesOrderReconciliation]
AS
WITH LineTotals AS
(
    SELECT
        l.[SalesOrderID],
        COUNT_BIG(*) AS [LineCount],
        CAST(ISNULL(SUM(l.[GrossLineAmount]), 0) AS DECIMAL(19,4)) AS [LineSubTotalAmount],
        CAST(ISNULL(SUM(l.[DiscountAmount]), 0) AS DECIMAL(19,4))  AS [LineDiscountTotalAmount],
        CAST(ISNULL(SUM(l.[NetLineTotal]), 0) AS DECIMAL(19,4))    AS [LineNetTotalAmount]
    FROM [sales].[SalesOrderLine] AS l
    WHERE l.[IsDeleted] = 0
    GROUP BY l.[SalesOrderID]
)
SELECT
    o.[SalesOrderID],
    o.[OrderNumber],
    o.[OrderStatus],
    o.[IsDeleted],
    ISNULL(lt.[LineCount], 0) AS [LineCount],
    o.[SubTotalAmount] AS [HeaderSubTotalAmount],
    ISNULL(lt.[LineSubTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [LineSubTotalAmount],
    o.[SubTotalAmount] - ISNULL(lt.[LineSubTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [SubTotalVariance],
    o.[DiscountTotalAmount] AS [HeaderDiscountTotalAmount],
    ISNULL(lt.[LineDiscountTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [LineDiscountTotalAmount],
    o.[DiscountTotalAmount] - ISNULL(lt.[LineDiscountTotalAmount], CAST(0 AS DECIMAL(19,4))) AS [DiscountVariance],
    o.[TaxTotalAmount],
    o.[OrderTotalAmount] AS [HeaderOrderTotalAmount],
    CAST(ISNULL(lt.[LineNetTotalAmount], 0) + o.[TaxTotalAmount] AS DECIMAL(19,4)) AS [ExpectedOrderTotalAmount],
    o.[OrderTotalAmount] - CAST(ISNULL(lt.[LineNetTotalAmount], 0) + o.[TaxTotalAmount] AS DECIMAL(19,4)) AS [OrderTotalVariance],
    CASE
        WHEN o.[SubTotalAmount] = ISNULL(lt.[LineSubTotalAmount], 0)
         AND o.[DiscountTotalAmount] = ISNULL(lt.[LineDiscountTotalAmount], 0)
         AND o.[OrderTotalAmount] = ISNULL(lt.[LineNetTotalAmount], 0) + o.[TaxTotalAmount]
        THEN CAST(1 AS BIT)
        ELSE CAST(0 AS BIT)
    END AS [IsReconciled]
FROM [sales].[SalesOrder] AS o
LEFT JOIN LineTotals AS lt
    ON o.[SalesOrderID] = lt.[SalesOrderID];
GO
