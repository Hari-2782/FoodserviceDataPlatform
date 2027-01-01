# Semantic Model Data Model Diagram — Star Schema (`DE_FOOD_DW_TEST`)

- **Tables:** `6` dimensions + `5` facts + `1` centralized `_Measures` table (`12` TMDL tables total).
- **Relationships:** **`30`** one-to-many (`* → 1`), **all single-direction filtering** (`oneDirection`), matching all `30` trusted SQL Server foreign keys in `DE_FOOD_DW_TEST`.

```mermaid
erDiagram
    DimDate ||--o{ FactSales : "OrderDateKey (active) / RequiredDeliveryDateKey (inactive)"
    DimCustomer ||--o{ FactSales : "CustomerKey"
    DimProduct ||--o{ FactSales : "ProductKey"
    DimDistributionCentre ||--o{ FactSales : "DistributionCentreKey"

    DimDate ||--o{ FactPurchase : "OrderDateKey (active) / ExpectedDeliveryDateKey (inactive)"
    DimSupplier ||--o{ FactPurchase : "SupplierKey"
    DimProduct ||--o{ FactPurchase : "ProductKey"
    DimDistributionCentre ||--o{ FactPurchase : "DistributionCentreKey"

    DimDate ||--o{ FactPurchaseReceipt : "ReceiptDateKey (active) / Order, Expected, Expiry (inactive)"
    DimSupplier ||--o{ FactPurchaseReceipt : "SupplierKey"
    DimProduct ||--o{ FactPurchaseReceipt : "ProductKey"
    DimDistributionCentre ||--o{ FactPurchaseReceipt : "DistributionCentreKey"

    DimDate ||--o{ FactInventoryTransaction : "OccurredDateKey (active) / Posted, Expiry (inactive)"
    DimProduct ||--o{ FactInventoryTransaction : "ProductKey"
    DimDistributionCentre ||--o{ FactInventoryTransaction : "DistributionCentreKey"

    DimDate ||--o{ FactDelivery : "PlannedDeliveryDateKey (active) / Dispatched, Delivered, Order (inactive)"
    DimCustomer ||--o{ FactDelivery : "CustomerKey"
    DimProduct ||--o{ FactDelivery : "ProductKey"
    DimDistributionCentre ||--o{ FactDelivery : "DistributionCentreKey"
    DimCarrier ||--o{ FactDelivery : "CarrierKey"
```

## Fact Table Grains & Row Counts (`BatchID = 978`)

| Fact Table | Business Grain | Rows | Active Date FK | Inactive Role-Playing Date FKs |
|---|---|---:|---|---|
| `FactSales` | 1 row per `SalesOrderLineID` | `2,607` | `OrderDateKey` | `RequiredDeliveryDateKey` |
| `FactPurchase` | 1 row per `PurchaseOrderLineID` | `1,042` | `OrderDateKey` | `ExpectedDeliveryDateKey` |
| `FactPurchaseReceipt` | 1 row per `PurchaseReceiptLineID` | `1,044` | `ReceiptDateKey` | `OrderDateKey`, `ExpectedDeliveryDateKey`, `ExpiryDateKey` |
| `FactInventoryTransaction` | 1 row per `InventoryTransactionID` (append-only) | `3,559` | `OccurredDateKey` | `PostedDateKey`, `ExpiryDateKey` |
| `FactDelivery` | 1 row per `DeliveryLineID` | `2,607` | **`PlannedDeliveryDateKey`** | **`DispatchedDateKey`**, **`DeliveredDateKey`**, `OrderDateKey` |

## Dimension Tables & SCD Policies

| Dimension | SCD Policy | Total Rows | Real Rows | Sentinels | Notes |
|---|---|---:|---:|---:|---|
| `DimDate` | Static calendar | `4,020` | `4,018` | `2` | `2020-01-01`..`2030-12-31` + `1900-01-01`, `9999-12-31` (`IsSentinel = true`) |
| `DimDistributionCentre` | SCD Type 1 | `16` | `14` | `2` | `CentreCode` natural key |
| `DimSupplier` | SCD Type 1 | `63` | `61` | `2` | `SupplierCode` natural key |
| `DimCarrier` | SCD Type 1 | `9` | `7` | `2` | `CarrierCode` natural key |
| `DimProduct` | SCD Type 2 | `534` | `532` | `2` | `EffectiveFromUtc`, `EffectiveToUtc`, `IsCurrent` |
| `DimCustomer` | Hybrid SCD1 + SCD2 | `522` | `520` | `2` | `EffectiveFromUtc`, `EffectiveToUtc`, `IsCurrent` |

*Technical surrogate keys, `BatchID`, `IsInferred`, `CreatedAtUtc`, `ModifiedAtUtc`, and binary `RowHash*` columns are hidden or excluded from Import mode to keep the model clean for business users.*
