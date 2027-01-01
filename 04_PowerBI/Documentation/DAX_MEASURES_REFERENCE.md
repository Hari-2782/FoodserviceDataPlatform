# DAX Measures Reference — FoodserviceAnalytics (`DE_FOOD_DW_TEST`)

All `27` measures live in the centralized `_Measures` table (`04_PowerBI/Datasets/FoodserviceAnalytics.SemanticModel/definition/tables/_Measures.tmdl`) and were validated against live `DE_FOOD_DW_TEST` (`BatchID = 978`). Currency: **`LKR`**.

| Folder | Measure Name | Format | Exact DAX Formula | Live SQL Verified Value |
|---|---|---|---|---:|
| Sales | `Total Sales Revenue` | `"LKR" #,0.00` | `CALCULATE(SUM(FactSales['Line Total With Tax (LKR)']), FactSales['Is Order Deleted'] = FALSE(), FactSales['Is Line Deleted'] = FALSE())` | **`LKR 23,148,227.16`** |
| Sales | `Total Sales Net` | `"LKR" #,0.00` | `CALCULATE(SUM(FactSales['Net Line Total (LKR)']), ...)` | **`LKR 20,128,893.18`** |
| Sales | `Total Sales Tax` | `"LKR" #,0.00` | `CALCULATE(SUM(FactSales['Allocated Tax (LKR)']), ...)` | **`LKR 3,019,333.98`** |
| Sales | `Sales Order Count` | `#,0` | `CALCULATE(DISTINCTCOUNT(FactSales['Sales Order ID']), ...)` | **`530`** |
| Sales | `Sales Line Count` | `#,0` | `CALCULATE(COUNTROWS(FactSales), ...)` | **`2,607`** |
| Sales | `Average Order Value` | `"LKR" #,0.00` | `DIVIDE([Total Sales Revenue], [Sales Order Count], BLANK())` | **`LKR 43,675.90`** |
| Procurement | `Total Purchase Value` | `"LKR" #,0.00` | `CALCULATE(SUM(FactPurchase['Line Total With Tax (LKR)']), FactPurchase['Is Order Deleted'] = FALSE(), FactPurchase['Is Line Deleted'] = FALSE())` | **`LKR 114,999,512.20`** |
| Procurement | `Total Purchase Net` | `"LKR" #,0.00` | `CALCULATE(SUM(FactPurchase['Net Line Total (LKR)']), ...)` | **`LKR 99,999,628.00`** |
| Procurement | `Purchase Order Count` | `#,0` | `CALCULATE(DISTINCTCOUNT(FactPurchase['Purchase Order ID']), ...)` | **`216`** |
| Procurement | `Receipt Quantity` | `#,0.000` | `CALCULATE(SUM(FactPurchaseReceipt['Received Quantity']), IsReceiptDeleted=FALSE, IsLineDeleted=FALSE, IsOrderDeleted=FALSE)` | **`73,620.600`** |
| Procurement | `Accepted Quantity` | `#,0.000` | `CALCULATE(SUM(FactPurchaseReceipt['Accepted Quantity']), ...)` | **`73,352.600`** |
| Procurement | `Rejected Quantity` | `#,0.000` | `CALCULATE(SUM(FactPurchaseReceipt['Rejected Quantity']), ...)` | **`268.000`** |
| Inventory | `Inventory Transaction Count` | `#,0` | `COUNTROWS(FactInventoryTransaction)` | **`3,559`** |
| Inventory | `Total Movement Quantity` | `#,0.000` | `SUM(FactInventoryTransaction['Absolute Movement Qty'])` | **`84,689.600`** |
| Inventory | `Net Movement Quantity` | `#,0.000` | `SUM(FactInventoryTransaction['Net Quantity Change'])` | **`62,009.600`** |
| Inventory | `Inbound Quantity` | `#,0.000` | `SUM(FactInventoryTransaction['Inbound Quantity'])` | **`73,349.600`** |
| Inventory | `Outbound Quantity` | `#,0.000` | `SUM(FactInventoryTransaction['Outbound Quantity'])` | **`11,340.000`** |
| Delivery & OTIF | `Total Deliveries` | `#,0` | `CALCULATE(DISTINCTCOUNT(FactDelivery['Delivery ID']), IsDeliveryDeleted=FALSE, IsLineDeleted=FALSE)` | **`530`** |
| Delivery & OTIF | `Delivered Quantity` | `#,0.000` | `CALCULATE(SUM(FactDelivery['Delivered Quantity']), IsDeliveryDeleted=FALSE, IsLineDeleted=FALSE, DeliveryStatus<>"Cancelled")` | **`9,854.000`** |
| Delivery & OTIF | `Returned Quantity` | `#,0.000` | `CALCULATE(SUM(FactDelivery['Returned Quantity']), ...)` | **`549.000`** |
| Delivery & OTIF | `On-Time Delivery Rate` | `0.00%` | `DIVIDE(COUNTROWS(IsOnTime=TRUE), COUNTROWS(NOT ISBLANK(IsOnTime)), BLANK())` | **`0.00%`** (`0/1,667`)* |
| Delivery & OTIF | `In-Full Delivery Rate` | `0.00%` | `DIVIDE(COUNTROWS(IsInFull=TRUE), COUNTROWS(NOT ISBLANK(IsInFull)), BLANK())` | **`83.47%`** (`2,101/2,517`) |
| Delivery & OTIF | `Known-Outcome OTIF Rate` | `0.00%` | `DIVIDE(COUNTROWS(IsOTIF=TRUE), COUNTROWS(NOT ISBLANK(IsOTIF)), BLANK())` | **`0.00%`** (`0/2,083`)* |
| Delivery & OTIF | `Unknown OTIF Line Count` | `#,0` | `COUNTROWS(ISBLANK(IsOTIF), final non-cancelled, non-deleted)` | **`434`** |
| Delivery & OTIF | `Unknown OTIF Percentage` | `0.00%` | `DIVIDE([Unknown OTIF Line Count], non-cancelled active lines, 0)` | **`17.24%`** (`434/2,517`) |
| Delivery & OTIF | `Delivered Qty (By Delivered Date)` | `#,0.000` | `CALCULATE([Delivered Quantity], USERELATIONSHIP(FactDelivery[DeliveredDateKey], DimDate[DateKey]))` | `9,854.000` |
| Delivery & OTIF | `Delivered Qty (By Dispatched Date)` | `#,0.000` | `CALCULATE([Delivered Quantity], USERELATIONSHIP(FactDelivery[DispatchedDateKey], DimDate[DateKey]))` | `9,854.000` |

> *\*Synthetic-data limitation (`SML02`):* All `1,667` `Delivered` lines have `PlannedDeliveryDate` in `2026-07-04`–`2026-12-18`, while `DeliveredAtUtc` was stamped on `2026-12-30`–`2026-12-31` by `logistics.usp_ConfirmDelivery`. Every delivered line is therefore `100%` In Full (`1,667/1,667`) and `0%` On Time (`0/1,667`). Unknown outcomes (`434` `PartiallyDelivered` in-full lines with `NULL` `DeliveredAtUtc`) are **never** counted as pass or fail per `ADR-011`.
