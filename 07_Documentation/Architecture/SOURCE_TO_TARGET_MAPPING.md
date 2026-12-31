# Source-to-Target Mapping (`DE_FOOD_SOURCE_DEV` → `DE_FOOD_DW`)

- **Status:** Design approved (Phase 4.2A) — **NOT YET IMPLEMENTED**
- **Source verified against:** Phase 4.1 live `DE_FOOD_SOURCE_DEV` metadata (`22` tables, `4` views, `16,677` rows)
- **Related documents:** [DW_ARCHITECTURE.md](DW_ARCHITECTURE.md), [DIMENSIONAL_MODEL.md](DIMENSIONAL_MODEL.md), [ETL_DESIGN.md](ETL_DESIGN.md)

---

## 1. Conventions Applied Across All Mappings

- **Zero invented columns:** Every source column referenced below was verified in live `DE_FOOD_SOURCE_DEV` (`sys.columns` / `sys.key_constraints` / `sys.indexes`).
- **Date sentinel rules:** `DATE` → `CONVERT(INT, FORMAT(d, 'yyyyMMdd'))` (or `YEAR(d)*10000 + MONTH(d)*100 + DAY(d)`). Non-nullable missing/invalid → `-1` (`19000101`); nullable optional (`ExpiryDate`, `DispatchedAtUtc`, `DeliveredAtUtc`) → `-2` (`99991231`).
- **Text trimming & normalization:** `LTRIM(RTRIM(...))` for business keys/codes; empty optional strings normalized to `NULL`; preserve case as sourced.
- **Monetary widening:** `core.Product.UnitCost` / `UnitPrice` (`DECIMAL(18,2)`) widen to `DECIMAL(19,4)` in `dw.DimProduct` to align with `SalesOrderLine`/`PurchaseOrderLine` precision without truncation.
- **Soft deletes:** Operational `IsDeleted` flags on `sales.*`, `procurement.*`, and `logistics.*` are **loaded into facts** (not silently dropped!) so historical counts reconcile to source and BI views can filter `IsDeleted = 0` cleanly.
- **Audit columns on every `dw.*` row:** `BatchID BIGINT NOT NULL`, `CreatedAtUtc DATETIME2(3) NOT NULL`, `ModifiedAtUtc DATETIME2(3) NOT NULL`.

---

## 2. Dimension Mappings

### 2.1 `core.DistributionCentre` (`14` rows) → `dw.DimDistributionCentre` (SCD1)
- **Source PK / UQ:** `DistributionCentreID` (`INT`) / `CentreCode` (`VARCHAR(20)`, UQ)
- **Extraction:** `FULL_HASH` *(no `ModifiedAtUtc`, `RowVer`, or `IsDeleted` on source)*

| Target Column | Source Column | Transformation / Null Rule | Key / Hash |
|---|---|---|---|
| `DistributionCentreKey` | *(generated)* | `INT IDENTITY(1,1)` (`-1`/`-2` seeded) | PK |
| `CentreCode` | `CentreCode` | `TRIM`; reject if blank | **BK (UQ)** |
| `CentreName` | `CentreName` | `TRIM` | Hash |
| `City` | `City` | `TRIM` | Hash |
| `Province` | `Province` | `TRIM` | Hash |
| `Country` | `Country` | `TRIM` | Hash |
| `IsActive` | `IsActive` | Pass-through `BIT` | Hash |
| `SourceCreatedAt` | `CreatedAt` (`DATETIME2(0)`) | Pass-through | Metadata |

### 2.2 `core.Supplier` (`61` rows) → `dw.DimSupplier` (SCD1)
- **Source PK / UQ:** `SupplierID` (`INT`) / `SupplierCode` (`VARCHAR(30)`, UQ)
- **Extraction:** `FULL_HASH` *(no `ModifiedAtUtc`, `RowVer`, or `IsDeleted` on source)*

| Target Column | Source Column | Transformation / Null Rule | Key / Hash |
|---|---|---|---|
| `SupplierKey` | *(generated)* | `INT IDENTITY(1,1)` (`-1`/`-2` seeded) | PK |
| `SupplierCode` | `SupplierCode` | `TRIM`; reject if blank | **BK (UQ)** |
| `SupplierName` | `SupplierName` | `TRIM` | Hash |
| `ContactEmail` | `ContactEmail` | `NULLIF(TRIM(v), '')` | Hash |
| `Phone` | `Phone` | `NULLIF(TRIM(v), '')` | Hash |
| `Country` | `Country` | `COALESCE(NULLIF(TRIM(v), ''), 'Unknown')` | Hash |
| `IsActive` | `IsActive` | Pass-through `BIT` | Hash |
| `SourceCreatedAt` | `CreatedAt` (`DATETIME2(0)`) | Pass-through | Metadata |

### 2.3 `core.Product` (`532`) + `core.ProductCategory` (`31`) + `core.Supplier` (`61`) → `dw.DimProduct` (SCD2)
- **Source PK / UQ:** `Product.ProductID` (`INT`) / `Product.ProductCode` (`VARCHAR(30)`, UQ)
- **Source Join:** `Product p JOIN ProductCategory c ON p.ProductCategoryID = c.ProductCategoryID LEFT JOIN ProductCategory pc ON c.ParentCategoryID = pc.ProductCategoryID JOIN Supplier s ON p.PrimarySupplierID = s.SupplierID`
- **Extraction:** `FULL_HASH` *(`ProductCategory` has NO timestamps, NO `RowVer`, NO `IsDeleted`!)*

| Target Column | Source Column | Transformation / Null Rule | Key / Tracking |
|---|---|---|---|
| `ProductKey` | *(generated)* | `INT IDENTITY(1,1)` (`-1`/`-2` seeded) | PK |
| `ProductCode` | `p.ProductCode` | `TRIM`; reject if blank | **BK** (UQ where `IsCurrent=1`) |
| `ProductName` | `p.ProductName` | `TRIM` | **SCD2** |
| `CategoryCode` | `c.CategoryCode` | `TRIM` | **SCD2** |
| `CategoryName` | `c.CategoryName` | `TRIM` | **SCD2** |
| `ParentCategoryCode` | `pc.CategoryCode` | `COALESCE(TRIM(pc.CategoryCode), TRIM(c.CategoryCode))` | **SCD2** |
| `ParentCategoryName` | `pc.CategoryName` | `COALESCE(TRIM(pc.CategoryName), TRIM(c.CategoryName))` | **SCD2** |
| `PrimarySupplierCode` | `s.SupplierCode` | `TRIM` | **SCD2** |
| `PrimarySupplierName` | `s.SupplierName` | `TRIM` | **SCD2** |
| `UnitOfMeasure` | `p.UnitOfMeasure` | `TRIM` | **SCD2** |
| `UnitCost` | `p.UnitCost` (`DECIMAL(18,2)`) | `CAST(... AS DECIMAL(19,4))`; reject `< 0` | **SCD2** |
| `UnitPrice` | `p.UnitPrice` (`DECIMAL(18,2)`) | `CAST(... AS DECIMAL(19,4))`; reject `< 0` | **SCD2** |
| `IsPerishable` | `p.IsPerishable` | Pass-through `BIT` | **SCD2** |
| `IsActive` | `p.IsActive` | Pass-through `BIT` | **SCD2** |
| `SourceCreatedAt` | `p.CreatedAt` (`DATETIME2(0)`) | Pass-through | Metadata |

### 2.4 `core.Customer` (`520`) + `core.DistributionCentre` (`14`) → `dw.DimCustomer` (Hybrid SCD1+SCD2)
- **Source PK / UQ:** `Customer.CustomerID` (`BIGINT`) / `Customer.CustomerCode` (`VARCHAR(30)`, UQ)
- **Extraction:** `FULL_HASH` *(no `ModifiedAtUtc`, `RowVer`, or `IsDeleted` on source)*

| Target Column | Source Column | Transformation / Null Rule | Key / Tracking |
|---|---|---|---|
| `CustomerKey` | *(generated)* | `BIGINT IDENTITY(1,1)` (`-1`/`-2` seeded) | PK |
| `CustomerCode` | `cu.CustomerCode` | `TRIM`; reject if blank | **BK** (UQ where `IsCurrent=1`) |
| `CustomerName` | `cu.CustomerName` | `TRIM` | **SCD1** (`RowHashScd1`) |
| `Email` | `cu.Email` | `NULLIF(TRIM(v), '')` | **SCD1** (`RowHashScd1`) |
| `Phone` | `cu.Phone` | `NULLIF(TRIM(v), '')` | **SCD1** (`RowHashScd1`) |
| `CustomerType` | `cu.CustomerType` | `TRIM` | **SCD2** (`RowHashScd2`) |
| `City` | `cu.City` | `COALESCE(NULLIF(TRIM(v), ''), 'Unknown')` | **SCD2** (`RowHashScd2`) |
| `Province` | `cu.Province` | `COALESCE(NULLIF(TRIM(v), ''), 'Unknown')` | **SCD2** (`RowHashScd2`) |
| `HomeCentreCode` | `dc.CentreCode` | `TRIM` | **SCD2** (`RowHashScd2`) |
| `HomeCentreName` | `dc.CentreName` | `TRIM` | **SCD2** (`RowHashScd2`) |
| `IsActive` | `cu.IsActive` | Pass-through `BIT` | **SCD2** (`RowHashScd2`) |
| `SourceCreatedAt` | `cu.CreatedAt` (`DATETIME2(0)`) | Pass-through | Metadata |

### 2.5 `logistics.Carrier` (`7` rows) → `dw.DimCarrier` (SCD1)
- **Source PK / UQ:** `CarrierID` (`INT`) / `CarrierCode` (`VARCHAR(30)`, UQ)
- **Extraction:** `FULL_HASH` *(small table with `ModifiedAtUtc` + `RowVer`, but full-hash is trivial and catches everything)*

| Target Column | Source Column | Transformation / Null Rule | Key / Hash |
|---|---|---|---|
| `CarrierKey` | *(generated)* | `INT IDENTITY(1,1)` (`-1` Unknown, `-2` Customer Pickup/Unassigned) | PK |
| `CarrierCode` | `CarrierCode` | `TRIM`; reject if blank | **BK (UQ)** |
| `CarrierName` | `CarrierName` | `TRIM` | Hash |
| `CarrierType` | `CarrierType` | `TRIM` | Hash |
| `IsActive` | `IsActive` | Pass-through `BIT` | Hash |
| `SourceModifiedAtUtc` | `ModifiedAtUtc` (`DATETIME2(3)`) | Pass-through | Metadata |

---

## 3. Fact Mappings

### 3.1 `sales.SalesOrder` (`530`) + `sales.SalesOrderLine` (`2,615`) → `dw.FactSales`
- **Extraction:** Composite watermark `(ModifiedAtUtc, SalesOrderLineID)` using `IX_SalesOrderLine_ModifiedAtUtc` + header changes via `IX_SalesOrder_ModifiedAtUtc` (union affected `SalesOrderID`s so header status/tax/delete updates propagate to every line!).
- **Grain / UQ:** `(SourceSystemCode, SourceOrderLineID)`.

| Target Column | Source Column(s) | Transformation / Rule |
|---|---|---|
| `OrderDateKey` | `so.OrderDate` | `YYYYMMDD`; reject if NULL |
| `RequiredDeliveryDateKey` | `so.RequiredDeliveryDate` | `YYYYMMDD`; reject if `< OrderDate` |
| `CustomerKey` | `cu.CustomerCode` → `dw.DimCustomer` | SCD2 lookup as of `so.OrderDate` (else inferred `-1`/stub) |
| `ProductKey` | `p.ProductCode` → `dw.DimProduct` | SCD2 lookup as of `so.OrderDate` (else inferred stub) |
| `DistributionCentreKey` | `dc.CentreCode` → `dw.DimDistributionCentre` | From `so.DistributionCentreID` (order DC) |
| `OrderNumber`, `SourceOrderID`, `SourceOrderLineID`, `LineNumber`, `OrderStatus`, `CurrencyCode`, `IsOrderDeleted`, `IsLineDeleted` | `so.*`, `sol.*` | Degenerate attributes |
| `OrderedQuantity` | `sol.OrderedQuantity` | `DECIMAL(18,3)`; reject `<= 0` |
| `UnitPrice`, `DiscountRate`, `DiscountAmount` | `sol.*` | Pass-through exact precision |
| `GrossLineAmount`, `NetLineTotal` | `sol.*` (persisted computed) | Pass-through; DQ verifies `Gross - Discount = Net` |
| `AllocatedTaxAmount` | `so.TaxTotalAmount` | Pro-rata by `NetLineTotal / NULLIF(OrderNetSum, 0)` for non-deleted lines; rounding residual assigned to max `LineNumber` non-deleted line; `0` if `IsLineDeleted = 1` or `OrderNetSum = 0` |
| `LineTotalWithTax` | Computed | `NetLineTotal + AllocatedTaxAmount` (header check: sum == `so.OrderTotalAmount`) |

### 3.2 `procurement.PurchaseOrder` (`216`) + `procurement.PurchaseOrderLine` (`1,042`) → `dw.FactPurchase`
- **Extraction:** Composite watermark `(ModifiedAtUtc, PurchaseOrderLineID)` via `IX_PurchaseOrderLine_ModifiedAtUtc` + header changes via `IX_PurchaseOrder_ModifiedAtUtc`.
- **Grain / UQ:** `(SourceSystemCode, SourcePurchaseOrderLineID)`.
- **Mapping:** Mirrors `FactSales`, replacing `CustomerKey` → `SupplierKey` (`po.SupplierID`), `RequiredDeliveryDateKey` → `ExpectedDeliveryDateKey` (`po.ExpectedDeliveryDate`), and `UnitPrice` → `UnitCost`.

### 3.3 `procurement.PurchaseReceipt` (`217`) + `PurchaseReceiptLine` (`1,044`) + `PurchaseOrder` + `PurchaseOrderLine` → `dw.FactPurchaseReceipt`
- **Extraction:** Composite watermark `(ModifiedAtUtc, PurchaseReceiptLineID)` via `IX_PurchaseReceiptLine_ModifiedAtUtc` + receipt header changes via `IX_PurchaseReceipt_ModifiedAtUtc` + PO header changes via `IX_PurchaseOrder_ModifiedAtUtc`.
- **Grain / UQ:** `(SourceSystemCode, SourceReceiptLineID)`.

| Target Column | Source Column(s) | Transformation / Rule |
|---|---|---|
| `ReceiptDateKey` | `pr.ReceiptDate` | `YYYYMMDD` |
| `OrderDateKey` / `ExpectedDeliveryDateKey` | `po.OrderDate` / `po.ExpectedDeliveryDate` | `YYYYMMDD` |
| `ExpiryDateKey` | `rl.ExpiryDate` | `YYYYMMDD` or **`99991231` (`-2` N/A)** when `NULL` |
| `SupplierKey` / `DistributionCentreKey` | `po.SupplierID` / `po.DistributionCentreID` | Natural-key lookup |
| `ProductKey` | `pol.ProductID` → `ProductCode` | SCD2 lookup as of `pr.ReceiptDate` |
| `ReceivedQuantity`, `AcceptedQuantity`, `RejectedQuantity` | `rl.*` | DQ asserts `Received = Accepted + Rejected` and `>= 0` |
| `DeliveryVarianceDays` | `po.ExpectedDeliveryDate`, `pr.ReceiptDate` | `DATEDIFF(DAY, ExpectedDeliveryDate, ReceiptDate)` |
| `IsOnTime` | Derived | `CASE WHEN pr.ReceiptDate <= po.ExpectedDeliveryDate THEN 1 ELSE 0 END` |
| `LotNumber`, `RejectionReason`, `SupplierDeliveryNote`, `ReceiptStatus`, `Is*Deleted` | `pr.*`, `rl.*`, `po.IsDeleted` | Degenerate attributes |

### 3.4 `inventory.InventoryTransaction` (`3,568`) + `inventory.InventoryLot` (`1,042`) → `dw.FactInventoryTransaction`
- **Extraction:** **Monotonic PK watermark** `it.InventoryTransactionID > @LastID` (append-only ledger; clustered PK seek!).
- **Grain / UQ:** `InventoryTransactionID` (also `PostingReference` unique).

| Target Column | Source Column(s) | Transformation / Rule |
|---|---|---|
| `OccurredDateKey` | `it.OccurredAtUtc` | `YYYYMMDD` from UTC date |
| `PostedDateKey` | `it.PostedAtUtc` | `YYYYMMDD` from UTC date |
| `ExpiryDateKey` | `il.ExpiryDate` | `YYYYMMDD` or `99991231` (`-2` N/A) when `NULL` |
| `ProductKey` | `il.ProductID` → `ProductCode` | SCD2 lookup as of `it.OccurredAtUtc` |
| `DistributionCentreKey` | `il.DistributionCentreID` → `CentreCode` | Lot's physical DC |
| `QuantityChange` | `it.QuantityChange` | Signed `DECIMAL(18,3)` (`+` inbound, `-` outbound) |
| `AbsoluteQuantity`, `InboundQuantity`, `OutboundQuantity` | Derived | Non-negative split for additive BI slicing |
| `MovementType`, `SourceDocumentType`, `SourceDocumentID`, `SourceDocumentLineID`, `PostingReference`, `LotNumber`, `IsSystemGeneratedLot`, `CreatedBy`, `Notes` | `it.*`, `il.*` | Degenerate attributes |

### 3.5 `logistics.Delivery` (`530`) + `DeliveryLine` (`2,615`) + `SalesOrder` + `SalesOrderLine` + optional `Vehicle` / `InventoryLot` → `dw.FactDelivery`
- **Extraction:** Composite watermark `(ModifiedAtUtc, DeliveryLineID)` via `IX_DeliveryLine_ModifiedAtUtc` + delivery header changes via `IX_Delivery_ModifiedAtUtc` (propagating header status/timestamps/failure reasons to all lines).
- **Grain / UQ:** `(SourceSystemCode, SourceDeliveryLineID)`.

| Target Column | Source Column(s) | Transformation / Rule |
|---|---|---|
| `PlannedDeliveryDateKey` | `d.PlannedDeliveryDate` | `YYYYMMDD` |
| `DispatchedDateKey` | `d.DispatchedAtUtc` | `YYYYMMDD` or `99991231` (`-2` N/A) when `NULL` |
| `DeliveredDateKey` | `d.DeliveredAtUtc` | `YYYYMMDD` or `99991231` (`-2` N/A) when `NULL` |
| `OrderDateKey` | `so.OrderDate` | `YYYYMMDD` |
| `CustomerKey` | `d.CustomerID` → `CustomerCode` | SCD2 lookup as of `COALESCE(CAST(d.DispatchedAtUtc AS DATE), d.PlannedDeliveryDate)` |
| `ProductKey` | `sol.ProductID` → `ProductCode` | SCD2 lookup as of same event date |
| `DistributionCentreKey` | `d.DistributionCentreID` → `CentreCode` | **Fulfilling DC** (may differ from `so.DistributionCentreID`!) |
| `CarrierKey` | `d.CarrierID` → `CarrierCode` | **`-2` (Customer Pickup / Unassigned)** when `NULL` |
| `PlannedQuantity`, `DispatchedQuantity`, `DeliveredQuantity`, `ReturnedQuantity` | `dl.*` | Pass-through `DECIMAL(18,3)` |
| `ShortQuantity` | Derived (`DECIMAL(18,3) NULL`) | `Planned`/`Picking`/`Dispatched`/`InTransit`: `NULL`; `Cancelled`: `0`; `Delivered`/`PartiallyDelivered`/`Failed`/`Returned`: `dl.DispatchedQuantity - dl.DeliveredQuantity - dl.ReturnedQuantity` (quarantine `Failed`/`Returned` lines where `DeliveredAtUtc IS NULL` and `DeliveredQuantity <> 0`) |
| `DispatchToDeliveryHours` | `d.DispatchedAtUtc`, `d.DeliveredAtUtc` | `CAST(DATEDIFF(MINUTE, d.DispatchedAtUtc, d.DeliveredAtUtc) AS DECIMAL(10,2)) / 60.0` (else `NULL`) |
| `IsDeliveredOnTime`, `IsInFull`, `IsOTIF` | Derived `BIT NULL` | Ordered 5-rule precedence per [ETL_DESIGN.md](ETL_DESIGN.md) Section 7 (Item 7): Deleted/Cancelled → `NULL`; Failed/Returned without `DeliveredAtUtc` → `NULL`/`0`/`0`; PartiallyDelivered without `DeliveredAtUtc` → `NULL`, `IsInFull` from line quantities, `IsOTIF = 0` when short / `NULL` when in-full; non-final → `NULL`; Delivered with `DeliveredAtUtc` → Sri Lanka (`Asia/Colombo`) business-date comparison |
| `DeliveryNumber`, `OrderNumber`, `SalesOrderID`, `SalesOrderLineID`, `SourceDeliveryLineID`, `RouteCode`, `StopSequence`, `VehicleCode`, `LotNumber`, `DeliveryStatus`, `FailureReason`, `LineExceptionReason`, `ProofOfDeliveryRef`, `ReceivedByName`, `Is*Deleted` | `d.*`, `dl.*`, `v.VehicleCode`, `il.LotNumber` | Degenerate attributes (`VehicleCode`/`LotNumber` nullable) |

---

## 4. Duplicate, Quarantine & Late-Arriving Scenarios

| Scenario | Detection | Action |
|---|---|---|
| Duplicate business key inside staging batch | `GROUP BY (BK)` `HAVING COUNT(*) > 1` | Route duplicates to `ctl.RejectQuarantine` (`DUPLICATE_KEY`), fail or quarantine per rule severity; never silently `TOP 1`. |
| Missing/deleted `core.*` row compared to previous full extract | `LEFT JOIN` current `dw.Dim*` (`IsCurrent=1`, `IsInferred=0`) against `stg.*` | Keep dimension row intact; insert `CORE_DISAPPEARANCE` into `ctl.RejectQuarantine` (`WARNING`). |
| Fact references missing dimension BK | Lookup misses `dw.Dim*` | Create inferred stub (`IsInferred=1`), log `LATE_ARRIVING` in `ctl.RejectQuarantine` (`WARNING`), load fact cleanly. |
| Invalid quantity / negative money / broken math | DQ SQL check on `stg.*` | Route offending row to `ctl.RejectQuarantine` (`DQ_VIOLATION`); fail batch on `CRITICAL` violations. |
| Header tax / total mismatch vs source reconciliation views | Post-load reconciliation against `DE_FOOD_SOURCE_DEV` 4 views | Hold watermark, log `ERROR` in `ctl.DataQualityResult`, mark `BatchRun = FAILED`. |
