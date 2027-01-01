/*
    SQL Validation Queries — FoodserviceAnalytics Power BI Semantic Model
    Target Database : DE_FOOD_DW_TEST ONLY (read-only validation)
    Instance        : localhost\DEPROJECT_RE
    Baseline Batch  : BatchID = 978 (Status = 'Succeeded')
*/

-- 0. Row counts across all 11 semantic model tables
SELECT 'DimDate' AS TableName, COUNT(*) AS RowCount FROM DE_FOOD_DW_TEST.dw.DimDate
UNION ALL SELECT 'DimDistributionCentre', COUNT(*) FROM DE_FOOD_DW_TEST.dw.DimDistributionCentre
UNION ALL SELECT 'DimSupplier', COUNT(*) FROM DE_FOOD_DW_TEST.dw.DimSupplier
UNION ALL SELECT 'DimCarrier', COUNT(*) FROM DE_FOOD_DW_TEST.dw.DimCarrier
UNION ALL SELECT 'DimProduct', COUNT(*) FROM DE_FOOD_DW_TEST.dw.DimProduct
UNION ALL SELECT 'DimCustomer', COUNT(*) FROM DE_FOOD_DW_TEST.dw.DimCustomer
UNION ALL SELECT 'FactSales', COUNT(*) FROM DE_FOOD_DW_TEST.dw.FactSales
UNION ALL SELECT 'FactPurchase', COUNT(*) FROM DE_FOOD_DW_TEST.dw.FactPurchase
UNION ALL SELECT 'FactPurchaseReceipt', COUNT(*) FROM DE_FOOD_DW_TEST.dw.FactPurchaseReceipt
UNION ALL SELECT 'FactInventoryTransaction', COUNT(*) FROM DE_FOOD_DW_TEST.dw.FactInventoryTransaction
UNION ALL SELECT 'FactDelivery', COUNT(*) FROM DE_FOOD_DW_TEST.dw.FactDelivery;

-- 1. Sales Measures (Expect: Rev=23148227.1601, Net=20128893.1760, Tax=3019333.9841, Orders=530, Lines=2607, AOV=43675.9003)
SELECT
    SUM(LineTotalWithTax) AS TotalSalesRevenue,
    SUM(NetLineTotal) AS TotalSalesNet,
    SUM(AllocatedTaxAmount) AS TotalSalesTax,
    COUNT(DISTINCT SalesOrderID) AS SalesOrderCount,
    COUNT(*) AS SalesLineCount,
    CAST(SUM(LineTotalWithTax) / NULLIF(COUNT(DISTINCT SalesOrderID), 0) AS DECIMAL(19,4)) AS AverageOrderValue
FROM DE_FOOD_DW_TEST.dw.FactSales
WHERE IsOrderDeleted = 0 AND IsLineDeleted = 0;

-- 2. Procurement Measures (Expect: Purchase=114999512.1974, Net=99999627.9950, POs=216)
SELECT
    SUM(LineTotalWithTax) AS TotalPurchaseValue,
    SUM(NetLineTotal) AS TotalPurchaseNet,
    COUNT(DISTINCT PurchaseOrderID) AS PurchaseOrderCount
FROM DE_FOOD_DW_TEST.dw.FactPurchase
WHERE IsOrderDeleted = 0 AND IsLineDeleted = 0;

-- 3. Purchase Receipt Measures (Expect: Received=73620.600, Accepted=73352.600, Rejected=268.000)
SELECT
    SUM(ReceivedQuantity) AS ReceiptQuantity,
    SUM(AcceptedQuantity) AS AcceptedQuantity,
    SUM(RejectedQuantity) AS RejectedQuantity
FROM DE_FOOD_DW_TEST.dw.FactPurchaseReceipt
WHERE IsReceiptDeleted = 0 AND IsLineDeleted = 0 AND IsOrderDeleted = 0;

-- 4. Inventory Measures (Expect: Txns=3559, AbsMove=84689.600, NetMove=62009.600, In=73349.600, Out=11340.000)
SELECT
    COUNT(*) AS InventoryTransactionCount,
    SUM(AbsoluteQuantity) AS TotalMovementQuantity,
    SUM(QuantityChange) AS NetMovementQuantity,
    SUM(InboundQuantity) AS InboundQuantity,
    SUM(OutboundQuantity) AS OutboundQuantity
FROM DE_FOOD_DW_TEST.dw.FactInventoryTransaction;

-- 5. Delivery & OTIF Measures (Expect: Deliveries=530, Del=9854.000, Ret=549.000, OnTime=0.00%, InFull=83.47%, OTIF=0.00%, UnkCnt=434, UnkPct=17.24%)
SELECT
    COUNT(DISTINCT DeliveryID) AS TotalDeliveries,
    SUM(CASE WHEN IsDeliveryDeleted=0 AND IsLineDeleted=0 AND DeliveryStatus<>'Cancelled' THEN DeliveredQuantity ELSE 0 END) AS DeliveredQuantity,
    SUM(CASE WHEN IsDeliveryDeleted=0 AND IsLineDeleted=0 AND DeliveryStatus<>'Cancelled' THEN ReturnedQuantity ELSE 0 END) AS ReturnedQuantity,
    CAST(100.0 * SUM(CASE WHEN IsDeliveredOnTime=1 THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN IsDeliveredOnTime IS NOT NULL THEN 1 ELSE 0 END), 0) AS DECIMAL(5,2)) AS OnTimeRatePct,
    CAST(100.0 * SUM(CASE WHEN IsInFull=1 THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN IsInFull IS NOT NULL THEN 1 ELSE 0 END), 0) AS DECIMAL(5,2)) AS InFullRatePct,
    CAST(100.0 * SUM(CASE WHEN IsOTIF=1 THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN IsOTIF IS NOT NULL THEN 1 ELSE 0 END), 0) AS DECIMAL(5,2)) AS KnownOutcomeOTIFRatePct,
    SUM(CASE WHEN IsOTIF IS NULL AND DeliveryStatus NOT IN ('Cancelled','Planned','Picking','Dispatched','InTransit') AND IsDeliveryDeleted=0 AND IsLineDeleted=0 THEN 1 ELSE 0 END) AS UnknownOTIFLineCount,
    CAST(100.0 * SUM(CASE WHEN IsOTIF IS NULL AND DeliveryStatus NOT IN ('Cancelled','Planned','Picking','Dispatched','InTransit') AND IsDeliveryDeleted=0 AND IsLineDeleted=0 THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN DeliveryStatus<>'Cancelled' AND IsDeliveryDeleted=0 AND IsLineDeleted=0 THEN 1 ELSE 0 END), 0) AS DECIMAL(5,2)) AS UnknownOTIFPct
FROM DE_FOOD_DW_TEST.dw.FactDelivery;
