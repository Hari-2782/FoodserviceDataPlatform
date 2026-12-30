# Enterprise Dimensional Model (`DE_FOOD_DW`)

- **Status:** Design approved (Phase 4.2A) — **NOT YET IMPLEMENTED**
- **Schema:** `dw` (inside `DE_FOOD_DW`)
- **Methodology:** Kimball Bus Matrix & Conformed Star Schema
- **Related documents:** [DW_ARCHITECTURE.md](DW_ARCHITECTURE.md), [SOURCE_TO_TARGET_MAPPING.md](SOURCE_TO_TARGET_MAPPING.md), [ADR-003](adr/ADR-003-scd-policy.md), [ADR-005](adr/ADR-005-separate-fact-grains.md)

---

## 1. Bus Matrix (Conformed Dimensions × Facts)

| Fact Table | Exact Grain | Phase | `DimDate` | `DimProduct` | `DimCustomer` | `DimSupplier` | `DimDistributionCentre` | `DimCarrier` |
|---|---|---|---|---|---|---|---|---|
| `dw.FactSales` | 1 row / `sales.SalesOrderLine` | **4.2** | Order, RequiredDelivery | Yes (SCD2) | Yes (SCD2) | — | Order DC | — |
| `dw.FactPurchase` | 1 row / `procurement.PurchaseOrderLine` | **4.2** | Order, ExpectedDelivery | Yes (SCD2) | — | Yes | Order DC | — |
| `dw.FactPurchaseReceipt` | 1 row / `procurement.PurchaseReceiptLine` | **4.2** | Receipt, Expiry | Yes (SCD2) | — | Yes (via PO) | Order DC (via PO) | — |
| `dw.FactInventoryTransaction` | 1 row / `inventory.InventoryTransaction` | **4.2** | Occurred, Posted, Expiry | Yes (SCD2) | — | — | Lot DC | — |
| `dw.FactDelivery` | 1 row / `logistics.DeliveryLine` | **4.2** | PlannedDelivery, Dispatched, Delivered, Order | Yes (SCD2) | Yes (SCD2) | — | **Fulfilling DC** | Yes (`-2` pickup) |
| `dw.FactInventoryDailySnapshot` | 1 row / `SnapshotDateKey × InventoryLotID` | **Deferred** | Snapshot, Expiry | Yes (SCD2) | — | — | Lot DC | — |

> **Why `DimDeliveryStatus` is not a separate table:** Delivery statuses (9 values) and movement types (6 values) are stored as clean degenerate `VARCHAR` attributes (plus grouped category columns) to avoid unnecessary joins on the 5 GB SQL Server instance.

---

## 2. Star-Schema Diagram

```mermaid
erDiagram
    DimDate ||--o{ FactSales : "Order / RequiredDate"
    DimProduct ||--o{ FactSales : "ProductKey (SCD2)"
    DimCustomer ||--o{ FactSales : "CustomerKey (SCD2)"
    DimDistributionCentre ||--o{ FactSales : "OrderDC"

    DimDate ||--o{ FactPurchase : "Order / ExpectedDate"
    DimProduct ||--o{ FactPurchase : "ProductKey (SCD2)"
    DimSupplier ||--o{ FactPurchase : "SupplierKey"
    DimDistributionCentre ||--o{ FactPurchase : "OrderDC"

    DimDate ||--o{ FactPurchaseReceipt : "Receipt / ExpiryDate"
    DimProduct ||--o{ FactPurchaseReceipt : "ProductKey (SCD2)"
    DimSupplier ||--o{ FactPurchaseReceipt : "SupplierKey"
    DimDistributionCentre ||--o{ FactPurchaseReceipt : "OrderDC"

    DimDate ||--o{ FactInventoryTransaction : "Occurred / Posted / Expiry"
    DimProduct ||--o{ FactInventoryTransaction : "ProductKey (SCD2)"
    DimDistributionCentre ||--o{ FactInventoryTransaction : "LotDC"

    DimDate ||--o{ FactDelivery : "Planned / Dispatched / Delivered / Order"
    DimProduct ||--o{ FactDelivery : "ProductKey (SCD2)"
    DimCustomer ||--o{ FactDelivery : "CustomerKey (SCD2)"
    DimDistributionCentre ||--o{ FactDelivery : "FulfillingDC"
    DimCarrier ||--o{ FactDelivery : "CarrierKey"

    DimDate {
        int DateKey PK
        date FullDate UK
        int CalendarYear
        int QuarterNumber
        int MonthNumber
        bit IsWeekend
    }
    DimProduct {
        int ProductKey PK
        varchar ProductCode
        varchar ProductName
        varchar CategoryName
        varchar ParentCategoryName
        decimal UnitCost
        decimal UnitPrice
        binary RowHash
        datetime2 EffectiveFromUtc
        datetime2 EffectiveToUtc
        bit IsCurrent
        bit IsInferred
    }
    DimCustomer {
        bigint CustomerKey PK
        varchar CustomerCode
        varchar CustomerName
        varchar CustomerType
        varchar City
        varchar Province
        varchar HomeCentreCode
        binary RowHashScd2
        datetime2 EffectiveFromUtc
        datetime2 EffectiveToUtc
        bit IsCurrent
        bit IsInferred
    }
    DimSupplier {
        int SupplierKey PK
        varchar SupplierCode UK
        varchar SupplierName
        varchar Country
        bit IsActive
        binary RowHash
    }
    DimDistributionCentre {
        int DistributionCentreKey PK
        varchar CentreCode UK
        varchar CentreName
        varchar City
        varchar Province
        varchar Country
        bit IsActive
        binary RowHash
    }
    DimCarrier {
        int CarrierKey PK
        varchar CarrierCode UK
        varchar CarrierName
        varchar CarrierType
        bit IsActive
        binary RowHash
    }
```

---

## 3. Dimension Specifications

### Sentinel / Special Members (Mandatory on Every Dimension)
| Key Value | Meaning | When Used |
|---:|---|---|
| `-1` (`19000101` for `DimDate`) | `Unknown` | Missing/unresolvable source value or unexpected NULL in non-optional lookup. Logged as DQ warning. |
| `-2` (`99991231` for `DimDate`) | `Not Applicable` | Structurally optional business attributes (e.g., `ExpiryDate = NULL` for dry goods, `DeliveredAtUtc = NULL` for cancelled/failed deliveries, `CarrierID = NULL` for customer pickup). |

### 3.1 `dw.DimDate` (Static Conformed Calendar)
- **Surrogate Key:** `DateKey INT` (`YYYYMMDD`, PK clustered).
- **Range:** `2020-01-01` (`20200101`) through `2030-12-31` (`20301231`), plus sentinel keys `19000101` (`Unknown`) and `99991231` (`Not Applicable`).
- **Attributes:** `FullDate DATE UNIQUE`, `DayOfMonth`, `DayOfWeek`, `DayName`, `WeekOfYear`, `MonthNumber`, `MonthName`, `MonthShortName`, `YearMonth` (`YYYY-MM`), `QuarterNumber`, `QuarterName`, `CalendarYear`, `FiscalYear`, `FiscalQuarter`, `IsWeekend`, `IsMonthEnd`, `IsQuarterEnd`, `IsYearEnd`.
- **Policy:** Pre-populated once via idempotent SQL seed script.

### 3.2 `dw.DimProduct` (SCD Type 2)
- **Surrogate Key:** `ProductKey INT IDENTITY(1,1)` (PK clustered).
- **Business Key:** `ProductCode VARCHAR(30)` (filtered unique index on `IsCurrent = 1`).
- **Flattened Hierarchy:** Joins `core.ProductCategory` twice (`cat` + optional `parent_cat`) into `CategoryCode`, `CategoryName`, `ParentCategoryCode`, `ParentCategoryName` (handles 1- or 2-level hierarchies; `ParentCategoryName` defaults to `CategoryName` for root categories).
- **SCD2 Tracked Attributes (`RowHash BINARY(32)` SHA-256):** `ProductName`, `CategoryCode`, `CategoryName`, `ParentCategoryCode`, `ParentCategoryName`, `PrimarySupplierCode`, `PrimarySupplierName`, `UnitOfMeasure`, `UnitCost` (`DECIMAL(19,4)` widened from `18,2`), `UnitPrice` (`DECIMAL(19,4)` widened from `18,2`), `IsPerishable`, `IsActive`.
- **Versioning Columns:** `EffectiveFromUtc DATETIME2(3)`, `EffectiveToUtc DATETIME2(3)` (`9999-12-31T23:59:59.999` when current), `IsCurrent BIT`, `IsInferred BIT`, `SourceCreatedAt DATETIME2(0) NULL`, `LastSeenBatchID BIGINT`, `CreatedAtUtc`, `ModifiedAtUtc`.

### 3.3 `dw.DimCustomer` (Hybrid SCD Type 1 + Type 2)
- **Surrogate Key:** `CustomerKey BIGINT IDENTITY(1,1)` (sized `BIGINT` for target `100,000+` customers + SCD2 history).
- **Business Key:** `CustomerCode VARCHAR(30)` (filtered unique index on `IsCurrent = 1`).
- **SCD Type 2 Attributes (`RowHashScd2 BINARY(32)`):** `CustomerType`, `City`, `Province`, `HomeCentreCode`, `HomeCentreName`, `IsActive`. Changes expire the current version (`EffectiveToUtc = @ChangeUtc`, `IsCurrent = 0`) and insert a new version.
- **SCD Type 1 Attributes (`RowHashScd1 BINARY(32)`):** `CustomerName`, `Email`, `Phone`. Updated **in place across all versions** (or current version only — recommended: **all versions** for consistent contact typo fixes and customer name branding, documented in [ADR-003](adr/ADR-003-scd-policy.md)).
- **Versioning Columns:** `EffectiveFromUtc`, `EffectiveToUtc`, `IsCurrent`, `IsInferred`, `SourceCreatedAt`, `LastSeenBatchID`, `CreatedAtUtc`, `ModifiedAtUtc`.

### 3.4 `dw.DimSupplier` (SCD Type 1)
- **Surrogate Key:** `SupplierKey INT IDENTITY(1,1)`.
- **Business Key:** `SupplierCode VARCHAR(30)` (`UNIQUE`).
- **Attributes:** `SupplierName`, `ContactEmail`, `Phone`, `Country`, `IsActive`, `RowHash BINARY(32)`, `IsInferred BIT`, `SourceCreatedAt`, `LastSeenBatchID`, `CreatedAtUtc`, `ModifiedAtUtc`.

### 3.5 `dw.DimDistributionCentre` (SCD Type 1)
- **Surrogate Key:** `DistributionCentreKey INT IDENTITY(1,1)`.
- **Business Key:** `CentreCode VARCHAR(20)` (`UNIQUE`).
- **Attributes:** `CentreName`, `City`, `Province`, `Country`, `IsActive`, `RowHash BINARY(32)`, `IsInferred BIT`, `SourceCreatedAt`, `LastSeenBatchID`, `CreatedAtUtc`, `ModifiedAtUtc`.

### 3.6 `dw.DimCarrier` (SCD Type 1)
- **Surrogate Key:** `CarrierKey INT IDENTITY(1,1)`.
- **Business Key:** `CarrierCode VARCHAR(30)` (`UNIQUE`).
- **Attributes:** `CarrierName`, `CarrierType`, `IsActive`, `RowHash BINARY(32)`, `IsInferred BIT`, `SourceModifiedAtUtc`, `LastSeenBatchID`, `CreatedAtUtc`, `ModifiedAtUtc`.
- **Note:** Sentinel **`-2` (`Not Applicable / Customer Pickup`)** maps `logistics.Delivery.CarrierID IS NULL`.

---

## 4. Fact Table Specifications (Explicit Grains & Additivity)

### 4.1 `dw.FactSales`
- **Grain:** **One row per `sales.SalesOrderLine`** (idempotent unique key: `(SourceSystemCode, SourceOrderLineID)`).
- **Dimension FKs:**
  - `OrderDateKey INT` → `DimDate` (role: order date)
  - `RequiredDeliveryDateKey INT` → `DimDate` (role: requested delivery date)
  - `CustomerKey BIGINT` → `DimCustomer` (SCD2 resolved as of `OrderDate`)
  - `ProductKey INT` → `DimProduct` (SCD2 resolved as of `OrderDate`)
  - `DistributionCentreKey INT` → `DimDistributionCentre` (`SalesOrder.DistributionCentreID`, **not** customer home DC)
- **Degenerate Dimensions:** `SourceSystemCode`, `SalesOrderID`, `SalesOrderLineID`, `OrderNumber`, `SourceOrderID`, `SourceOrderLineID`, `LineNumber`, `OrderStatus`, `CurrencyCode`, `IsOrderDeleted`, `IsLineDeleted`.
- **Measures:**
  | Measure | Type | Aggregation | Definition |
  |---|---|---|---|
  | `OrderedQuantity` | `DECIMAL(18,3)` | **Additive** | `SalesOrderLine.OrderedQuantity` |
  | `GrossLineAmount` | `DECIMAL(19,4)` | **Additive** | `SalesOrderLine.GrossLineAmount` (persisted computed) |
  | `DiscountAmount` | `DECIMAL(19,4)` | **Additive** | `SalesOrderLine.DiscountAmount` |
  | `NetLineTotal` | `DECIMAL(19,4)` | **Additive** | `SalesOrderLine.NetLineTotal` (persisted computed) |
  | `AllocatedTaxAmount` | `DECIMAL(19,4)` | **Additive** | Header `TaxTotalAmount` allocated pro-rata by `NetLineTotal / SUM(NetLineTotal)` (last non-deleted line absorbs rounding penny so line sum == header tax) |
  | `LineTotalWithTax` | `DECIMAL(19,4)` | **Additive** | `NetLineTotal + AllocatedTaxAmount` |
  | `UnitPrice` | `DECIMAL(19,4)` | **Non-additive** | `SalesOrderLine.UnitPrice` (never `SUM`; weighted average = `SUM(GrossLineAmount) / SUM(OrderedQuantity)`) |
  | `DiscountRate` | `DECIMAL(5,4)` | **Non-additive** | `SalesOrderLine.DiscountRate` |

### 4.2 `dw.FactPurchase`
- **Grain:** **One row per `procurement.PurchaseOrderLine`** (unique key: `(SourceSystemCode, SourcePurchaseOrderLineID)`).
- **Dimension FKs:** `OrderDateKey`, `ExpectedDeliveryDateKey`, `SupplierKey`, `ProductKey` (SCD2 as of `OrderDate`), `DistributionCentreKey` (`PurchaseOrder.DistributionCentreID`).
- **Degenerate Dimensions:** `SourceSystemCode`, `PurchaseOrderID`, `PurchaseOrderLineID`, `PurchaseOrderNumber`, `SourcePurchaseOrderID`, `SourcePurchaseOrderLineID`, `LineNumber`, `OrderStatus`, `CurrencyCode`, `IsOrderDeleted`, `IsLineDeleted`.
- **Measures:**
  - **Additive:** `OrderedQuantity`, `GrossLineAmount`, `DiscountAmount`, `NetLineTotal`, `AllocatedTaxAmount` (pro-rata), `LineTotalWithTax`.
  - **Non-additive:** `UnitCost`, `DiscountRate`.

### 4.3 `dw.FactPurchaseReceipt`
- **Grain:** **One row per `procurement.PurchaseReceiptLine`** (unique key: `(SourceSystemCode, SourceReceiptLineID)`).
- **Why separate from `FactPurchase`:** One `PurchaseOrderLine` may receive **multiple partial receipts** over time. Keeping separate facts prevents double-counting `OrderedQuantity` and `NetLineTotal` (see [ADR-005](adr/ADR-005-separate-fact-grains.md)).
- **Dimension FKs:** `ReceiptDateKey`, `OrderDateKey` (from parent PO), `ExpectedDeliveryDateKey` (from parent PO), `ExpiryDateKey` (`-2` if `NULL`), `SupplierKey` (via PO), `ProductKey` (SCD2 as of `ReceiptDate`, via POL), `DistributionCentreKey` (via PO).
- **Degenerate Dimensions:** `SourceSystemCode`, `PurchaseReceiptID`, `PurchaseReceiptLineID`, `PurchaseOrderID`, `PurchaseOrderLineID`, `ReceiptNumber`, `PurchaseOrderNumber`, `SourceReceiptLineID`, `LineNumber`, `LotNumber`, `ReceiptStatus`, `RejectionReason`, `SupplierDeliveryNote`, `IsReceiptDeleted`, `IsLineDeleted`, `IsOrderDeleted`.
- **Measures:**
  - **Additive:** `ReceivedQuantity`, `AcceptedQuantity`, `RejectedQuantity` (`ReceivedQuantity = AcceptedQuantity + RejectedQuantity`).
  - **Non-additive / Derived:** `DeliveryVarianceDays` (`DATEDIFF(DAY, ExpectedDeliveryDate, ReceiptDate)` — negative = early, positive = late), `IsOnTime` (`BIT`: `ReceiptDate <= ExpectedDeliveryDate`). Rejection rate computed in BI as `SUM(RejectedQuantity) / NULLIF(SUM(ReceivedQuantity), 0)`.

### 4.4 `dw.FactInventoryTransaction`
- **Grain:** **One row per `inventory.InventoryTransaction`** (unique key: `PostingReference` / `InventoryTransactionID`).
- **Dimension FKs:** `OccurredDateKey`, `PostedDateKey`, `ExpiryDateKey` (`-2` if `NULL`, via `InventoryLot`), `ProductKey` (SCD2 as of `OccurredAtUtc`, via `InventoryLot`), `DistributionCentreKey` (`InventoryLot.DistributionCentreID`).
- **Degenerate Dimensions:** `InventoryTransactionID`, `InventoryLotID`, `PostingReference`, `LotNumber`, `IsSystemGeneratedLot`, `MovementType` (all 6 source values supported: `Receipt`, `SalesFulfilment`, `AdjustmentIncrease`, `AdjustmentDecrease`, `TransferDispatch`, `TransferReceipt`), `SourceDocumentType`, `SourceDocumentID`, `SourceDocumentLineID`, `CreatedBy`, `Notes`.
- **Measures:**
  - **Additive:** `QuantityChange` (`DECIMAL(18,3)`, signed: inbound `+`, outbound `-`), `AbsoluteQuantity`, `InboundQuantity` (`CASE WHEN QuantityChange > 0 THEN QuantityChange ELSE 0 END`), `OutboundQuantity` (`CASE WHEN QuantityChange < 0 THEN ABS(QuantityChange) ELSE 0 END`).

### 4.5 `dw.FactInventoryDailySnapshot` *(Deferred — Architecture Only)*
- **Status:** **Deferred to a later phase** (not created in Phase 4.2B).
- **Planned Grain:** One row per **`SnapshotDateKey × InventoryLotID`**.
- **Planned FKs:** `SnapshotDateKey`, `ExpiryDateKey`, `ProductKey` (SCD2 as of `SnapshotDate`), `DistributionCentreKey`.
- **Planned Measures (Semi-Additive):** `OnHandQuantity`, `ReservedQuantity`, `AvailableQuantity` — additive across `Product` and `DistributionCentre`, **non-additive across `Date`** (use last non-empty / period-end balance in BI).
- **Note:** `inventory.InventoryBalance` holds current state only, so daily snapshots capture point-in-time history forward from the day the snapshot job is enabled.

### 4.6 `dw.FactDelivery`
- **Grain:** **One row per `logistics.DeliveryLine`** (unique key: `(SourceSystemCode, SourceDeliveryLineID)`).
- **Lineage to `FactSales`:** Stores `OrderNumber`, `SalesOrderID`, `SalesOrderLineID`, and `SourceOrderLineID` as degenerate lineage keys. **Never** join `FactDelivery` directly to `FactSales` in Power BI star-schema relationships without pre-aggregation (avoids fan-out when one order line has multiple partial deliveries).
- **Dimension FKs:**
  - `PlannedDeliveryDateKey` (`Delivery.PlannedDeliveryDate`)
  - `DispatchedDateKey` (`-2` if `DispatchedAtUtc IS NULL`)
  - `DeliveredDateKey` (`-2` if `DeliveredAtUtc IS NULL`)
  - `OrderDateKey` (from `sales.SalesOrder.OrderDate`)
  - `CustomerKey` (SCD2 as of `PlannedDeliveryDate` / `OrderDate`)
  - `ProductKey` (SCD2 as of `PlannedDeliveryDate` / `OrderDate`, via `SalesOrderLine`)
  - `DistributionCentreKey` (**`Delivery.DistributionCentreID`** — fulfilling DC, which may differ from order DC!)
  - `CarrierKey` (`-2` when `Delivery.CarrierID IS NULL`)
- **Degenerate Dimensions:** `SourceSystemCode`, `DeliveryID`, `DeliveryLineID`, `DeliveryNumber`, `OrderNumber`, `SalesOrderID`, `SalesOrderLineID`, `SourceDeliveryLineID`, `LineNumber`, `RouteCode`, `StopSequence`, `VehicleCode` (resolved via `logistics.Vehicle`), `DeliveryStatus`, `FailureReason`, `LineExceptionReason`, `LotNumber` (resolved via optional `InventoryLotID`), `ProofOfDeliveryRef`, `ReceivedByName`, `IsDeliveryDeleted`, `IsLineDeleted`.
- **Measures:**
  - **Additive:** `PlannedQuantity`, `DispatchedQuantity`, `DeliveredQuantity`, `ReturnedQuantity`, `ShortQuantity` (`DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` for non-cancelled deliveries; `0` for cancelled).
  - **Non-additive / Derived:** `DispatchToDeliveryHours` (`DATEDIFF(MINUTE, DispatchedAtUtc, DeliveredAtUtc) / 60.0` when both non-null), `IsDeliveredOnTime` (`BIT`: `DeliveredAtUtc IS NOT NULL AND CAST(DeliveredAtUtc AS DATE) <= PlannedDeliveryDate`), `IsInFull` (`BIT`: `DeliveredQuantity = PlannedQuantity AND DeliveryStatus = 'Delivered'`), `IsOTIF` (`BIT`: both).

---

## 5. Historical SCD2 Lookup & Late-Arriving Member Policy

1. **Business-event date lookup (Approved Decision #12):**
   - `FactSales` → `OrderDate`
   - `FactPurchase` → `OrderDate`
   - `FactPurchaseReceipt` → `ReceiptDate`
   - `FactInventoryTransaction` → `CAST(OccurredAtUtc AS DATE)` (exact UTC timestamp)
   - `FactDelivery` → `COALESCE(CAST(DispatchedAtUtc AS DATE), PlannedDeliveryDate)`
   - Predicate: `EventUtc >= d.EffectiveFromUtc AND EventUtc < d.EffectiveToUtc`.
2. **Baseline load behavior:** On initial full load (when no prior DW history exists), SCD2 rows are seeded with `EffectiveFromUtc = '1900-01-01T00:00:00.000'`, guaranteeing every historical source transaction matches the baseline dimension version cleanly.
3. **Late-arriving / missing dimension member:** If a fact arrives with a business key absent from `dw.Dim*`:
   - Insert an **inferred stub row** (`IsInferred = 1`, `EffectiveFromUtc = '1900-01-01T00:00:00.000'`, `EffectiveToUtc = '9999-12-31T23:59:59.999'`, default `'Unknown (Inferred)'` attributes) and log an `LATE_ARRIVING` event in `DE_FOOD_CONTROL.ctl.RejectQuarantine` (`WARNING`).
   - Subsequent dimension loads hydrate the stub in place without changing its surrogate key.
4. **Core disappearance rule (Approved Decision #7):** If a previously loaded `core.*` business key disappears from a full extract, **do NOT delete or auto-deactivate** the `dw.Dim*` row; insert a `CORE_DISAPPEARANCE` record into `ctl.RejectQuarantine` for investigation.
