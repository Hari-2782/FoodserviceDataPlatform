# Logistics Data Model & Dictionary (`DE_FOOD_SOURCE`)

- **Schema:** `logistics`
- **Objects:** 5 tables (`Carrier`, `Vehicle`, `Delivery`, `DeliveryLine`, `DeliveryEvent`), 1 view (`vw_DeliveryReconciliation`)
- **Prerequisites:** `core` baseline, `sales` schema + additive migration `004a_sales_add_order_line_uq.sql`, and `inventory.InventoryLot`
- **Status:** DDL, migration, view, and verification implemented — **not yet deployed to SQL Server**

---

## 1. Entity Summary

| Table | PK | Responsibility |
|---|---|---|
| `logistics.Carrier` | `CarrierID INT IDENTITY(1,1)` | Internal fleet, third-party, and customer-pickup carriers |
| `logistics.Vehicle` | `VehicleID INT IDENTITY(1,1)` | Fleet/reefer vehicles scoped to carrier and home DC |
| `logistics.Delivery` | `DeliveryID BIGINT IDENTITY(1,1)` | Customer delivery header for one `SalesOrder` (supports partial deliveries) |
| `logistics.DeliveryLine` | `DeliveryLineID BIGINT IDENTITY(1,1)` | Line-level fulfilment (`Planned`, `Dispatched`, `Delivered`, `Returned`) + optional `InventoryLotID` |
| `logistics.DeliveryEvent` | `DeliveryEventID BIGINT IDENTITY(1,1)` | Append-only status, PoD, and exception audit trail |

---

## 2. Column-Level Data Dictionary

### 2.1 `logistics.Carrier` (8 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `CarrierID` | `int` | NO | `IDENTITY(1,1)` | `PK_Carrier` |
| 2 | `CarrierCode` | `varchar(30)` | NO | — | `UQ_Carrier_Code`, `CK_Carrier_Code_NotBlank` |
| 3 | `CarrierName` | `varchar(150)` | NO | — | `CK_Carrier_Name_NotBlank` |
| 4 | `CarrierType` | `varchar(25)` | NO | `'InternalFleet'` | `CK_Carrier_CarrierType` (`InternalFleet`, `ThirdParty`, `CustomerPickup`) |
| 5 | `IsActive` | `bit` | NO | `1` | — |
| 6 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 7 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC (explicit update required) |
| 8 | `RowVer` | `rowversion` | NO | Auto | Concurrency / change token |

### 2.2 `logistics.Vehicle` (10 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `VehicleID` | `int` | NO | `IDENTITY(1,1)` | `PK_Vehicle`, `UQ_Vehicle_VehicleCarrier` (1) |
| 2 | `VehicleCode` | `varchar(30)` | NO | — | `UQ_Vehicle_Code`, `CK_Vehicle_Code_NotBlank` |
| 3 | `CarrierID` | `int` | NO | — | `FK_Vehicle_Carrier`, `UQ_Vehicle_VehicleCarrier` (2) |
| 4 | `DistributionCentreID` | `int` | NO | — | `FK_Vehicle_DistributionCentre` (home DC) |
| 5 | `VehicleType` | `varchar(25)` | NO | `'Refrigerated'` | `CK_Vehicle_VehicleType` (`Dry`, `Refrigerated`, `Frozen`, `MultiTemp`) |
| 6 | `MaxPayloadKg` | `decimal(10,2)` | NO | — | `CK_Vehicle_MaxPayloadKg` (`> 0`) |
| 7 | `IsActive` | `bit` | NO | `1` | — |
| 8 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 9 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC |
| 10 | `RowVer` | `rowversion` | NO | Auto | Concurrency / change token |

### 2.3 `logistics.Delivery` (22 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `DeliveryID` | `bigint` | NO | `IDENTITY(1,1)` | `PK_Delivery`, `UQ_Delivery_DeliveryAndOrder` (1) |
| 2 | `SourceSystemCode` | `varchar(30)` | NO | `'ERP_OPS'` | `UQ_Delivery_SourceKey` (1) |
| 3 | `SourceDeliveryID` | `varchar(50)` | NO | — | `UQ_Delivery_SourceKey` (2) |
| 4 | `DeliveryNumber` | `varchar(40)` | NO | — | `UQ_Delivery_Number` |
| 5 | `SalesOrderID` | `bigint` | NO | — | `FK_Delivery_SalesOrderCustomer` (1), `UQ_Delivery_DeliveryAndOrder` (2) |
| 6 | `CustomerID` | `bigint` | NO | — | `FK_Delivery_SalesOrderCustomer` (2), `FK_Delivery_Customer` |
| 7 | `DistributionCentreID` | `int` | NO | — | `FK_Delivery_DistributionCentre` *(not locked to order DC)* |
| 8 | `CarrierID` | `int` | YES | — | `FK_Delivery_Carrier`, `FK_Delivery_VehicleCarrier` (2) |
| 9 | `VehicleID` | `int` | YES | — | `FK_Delivery_VehicleCarrier` (1), `CK_Delivery_VehicleRequiresCarrier` |
| 10 | `RouteCode` | `varchar(30)` | YES | — | Filtered index `IX_Delivery_Route_Stop` |
| 11 | `StopSequence` | `int` | YES | — | `CK_Delivery_StopSequence` (`NULL` or `> 0`) |
| 12 | `PlannedDeliveryDate` | `date` | NO | — | — |
| 13 | `DispatchedAtUtc` | `datetime2(3)` | YES | — | Required when dispatched/beyond |
| 14 | `DeliveredAtUtc` | `datetime2(3)` | YES | — | Required when `Delivered`; `>= DispatchedAtUtc` |
| 15 | `DeliveryStatus` | `varchar(25)` | NO | `'Planned'` | `CK_Delivery_DeliveryStatus` (9 states) |
| 16 | `ProofOfDeliveryRef` | `varchar(120)` | YES | — | External PoD reference |
| 17 | `ReceivedByName` | `varchar(120)` | YES | — | Receiving contact at customer dock |
| 18 | `FailureReason` | `varchar(200)` | YES | — | Required non-blank when `Failed` |
| 19 | `IsDeleted` | `bit` | NO | `0` | Soft-delete flag |
| 20 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 21 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC |
| 22 | `RowVer` | `rowversion` | NO | Auto | Concurrency / change token |

### 2.4 `logistics.DeliveryLine` (17 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `DeliveryLineID` | `bigint` | NO | `IDENTITY(1,1)` | `PK_DeliveryLine` |
| 2 | `DeliveryID` | `bigint` | NO | — | `FK_DeliveryLine_DeliveryOrder` (1), `UQ_DeliveryLine_DeliveryLineNumber` (1) |
| 3 | `SalesOrderID` | `bigint` | NO | — | `FK_DeliveryLine_DeliveryOrder` (2), `FK_DeliveryLine_SalesOrderLine` (1) |
| 4 | `SalesOrderLineID` | `bigint` | NO | — | `FK_DeliveryLine_SalesOrderLine` (2) |
| 5 | `LineNumber` | `int` | NO | — | `UQ_DeliveryLine_DeliveryLineNumber` (2), `CK_DeliveryLine_LineNumber` |
| 6 | `SourceSystemCode` | `varchar(30)` | NO | `'ERP_OPS'` | `UQ_DeliveryLine_SourceKey` (1) |
| 7 | `SourceDeliveryLineID` | `varchar(60)` | NO | — | `UQ_DeliveryLine_SourceKey` (2) |
| 8 | `InventoryLotID` | `bigint` | YES | — | `FK_DeliveryLine_InventoryLot` *(optional)* |
| 9 | `PlannedQuantity` | `decimal(18,3)` | NO | — | `CK_DeliveryLine_PlannedQuantity` (`> 0`) |
| 10 | `DispatchedQuantity` | `decimal(18,3)` | NO | `0` | `0 <= Dispatched <= Planned` |
| 11 | `DeliveredQuantity` | `decimal(18,3)` | NO | `0` | `>= 0` |
| 12 | `ReturnedQuantity` | `decimal(18,3)` | NO | `0` | `>= 0`; `Delivered + Returned <= Dispatched` |
| 13 | `LineExceptionReason` | `varchar(200)` | YES | — | Short-ship / refusal / damage notes |
| 14 | `IsDeleted` | `bit` | NO | `0` | Soft-delete flag |
| 15 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 16 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC |
| 17 | `RowVer` | `rowversion` | NO | Auto | Concurrency / change token |

### 2.5 `logistics.DeliveryEvent` (7 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `DeliveryEventID` | `bigint` | NO | `IDENTITY(1,1)` | `PK_DeliveryEvent` |
| 2 | `DeliveryID` | `bigint` | NO | — | `FK_DeliveryEvent_Delivery` |
| 3 | `EventStatus` | `varchar(25)` | NO | — | `CK_DeliveryEvent_EventStatus` (9 states) |
| 4 | `OccurredAtUtc` | `datetime2(3)` | NO | — | Event occurrence timestamp (UTC) |
| 5 | `RecordedBy` | `nvarchar(128)` | NO | `ORIGINAL_LOGIN()` | Actor identifier |
| 6 | `Notes` | `varchar(300)` | YES | — | Exception / PoD context |
| 7 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |

*(Total across all 5 tables: **64 columns**.)*

---

## 3. Structural Integrity & Business Decisions

- **Order–Customer match:** `FK_Delivery_SalesOrderCustomer` (`(SalesOrderID, CustomerID)`) prevents assigning an order to a wrong customer.
- **Carrier–Vehicle match + NULL guard:** `FK_Delivery_VehicleCarrier` (`(VehicleID, CarrierID)`) paired with `CK_Delivery_VehicleRequiresCarrier` prevents `MATCH SIMPLE` bypass when `CarrierID IS NULL`, while keeping `(NULL, NULL)` and `(C1, NULL)` valid.
- **DeliveryLine–SalesOrderLine match:** Dual composite FKs (`FK_DeliveryLine_DeliveryOrder` + `FK_DeliveryLine_SalesOrderLine`) guarantee every delivery line belongs to the exact same `SalesOrderID` as its parent `Delivery`.
- **Distribution centre flexibility:** Neither `Delivery.DistributionCentreID` nor `Vehicle.DistributionCentreID` is hard-locked to `SalesOrder.DistributionCentreID` so alternate-DC/overflow fulfilment and cross-DC fleet borrowing remain possible.
- **Append-only `DeliveryEvent`:** Enforced via least-privilege permissions (no `UPDATE`/`DELETE` for app/ETL roles; writes via controlled procedures). No triggers added.

---

## 4. Reconciliation View (`logistics.vw_DeliveryReconciliation`)

- **Grain:** 1 row per `sales.SalesOrderLine` (pre-aggregates active deliveries inside CTE `DeliveryAgg` before joining, preventing join multiplication).
- **Exclusions:** Soft-deleted deliveries/lines (`IsDeleted = 1`) are excluded; `Cancelled` deliveries contribute `0` to all quantities and are counted separately in `CancelledDeliveryCount`.
- **Quantity separation (non-overlapping):**
  - `PlannedQty`: planned quantity across non-cancelled active deliveries.
  - `DispatchedQty`: dispatched quantity (never treated as delivered).
  - `InTransitQty`: `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` when status is `Dispatched` or `InTransit`.
  - `PendingRedeliveryQty`: `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` when status is `PartiallyDelivered`.
  - `AwaitingReturnQty`: `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` when status is `Failed`.
  - `UnreconciledReturnedQty`: `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` when status is `Returned` (incomplete terminal return exception).
  - `ResidualDispatchedQty`: `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` for any other non-cancelled status (`Planned`, `Picking`, `Delivered` with residual undisposed dispatched stock).
  - `DeliveredQty`: accepted/delivered quantity only.
  - `ReturnedQty`: physically recorded returned quantity only (never inferred from `DeliveryStatus = 'Returned'`).
- **Unconditional conservation identity:** `DispatchedQty = DeliveredQty + ReturnedQty + InTransitQty + PendingRedeliveryQty + AwaitingReturnQty + UnreconciledReturnedQty + ResidualDispatchedQty`.
- **Flags & status precedence:** `Deleted` / `OrderCancelled` → `ReturnException` → `DispatchedException` → `OverDelivered` / `Fulfilled` / `PartiallyDelivered` → `AwaitingReturn` / `PendingRedelivery` / `DispatchedPendingDelivery` → `Returned` / `Planned` / `Unplanned`.

---

## 5. Indexing Strategy

| Table | Index | Definition | Access Pattern |
|---|---|---|---|
| `Vehicle` | `IX_Vehicle_CarrierID_CentreID` | `(CarrierID, DistributionCentreID)` INCLUDE `(VehicleType, IsActive)` | Fleet assignment by carrier/DC |
| `Delivery` | `IX_Delivery_PlannedDate_Status` | `(PlannedDeliveryDate, DeliveryStatus)` INCLUDE `(CustomerID, DistributionCentreID, CarrierID)` | Daily dispatch & dashboard |
| `Delivery` | `IX_Delivery_SalesOrderID_PlannedDate` | `(SalesOrderID, PlannedDeliveryDate DESC)` INCLUDE `(DeliveryStatus)` | Order fulfilment history |
| `Delivery` | `IX_Delivery_Route_Stop` | `(RouteCode, StopSequence)` `WHERE RouteCode IS NOT NULL` | Route stop sheet |
| `Delivery` | `IX_Delivery_ModifiedAtUtc` | `(ModifiedAtUtc, DeliveryID)` | Incremental ETL watermark |
| `DeliveryLine` | `IX_DeliveryLine_SalesOrderLineID` | `(SalesOrderLineID)` INCLUDE `(DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)` | Reconciliation & FK lookup |
| `DeliveryLine` | `IX_DeliveryLine_InventoryLotID` | `(InventoryLotID)` `WHERE InventoryLotID IS NOT NULL` | Lot recall / traceability |
| `DeliveryLine` | `IX_DeliveryLine_ModifiedAtUtc` | `(ModifiedAtUtc, DeliveryLineID)` | Incremental ETL watermark |
| `DeliveryEvent` | `IX_DeliveryEvent_Delivery_OccurredAt` | `(DeliveryID, OccurredAtUtc)` | Delivery timeline history |

---

## 6. Deployment Sequence & Commands

Run from repository root (after approval):

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\004_logistics_schema_deploy.sql"
```

*(Note: `004a_sales_add_order_line_uq.sql` is single-transaction atomic; overall `004_logistics_schema_deploy.sql` is fail-fast and idempotently rerunnable, not single-transaction atomic across `GO` batches.)*

---

## 7. Implemented Phase 2 Procedures

- **`logistics.usp_DispatchDelivery`** (`004_logistics_DispatchDelivery.sql`, errors `52001–52029`):
  - Lock hierarchy: `Delivery` → `SalesOrder` → `SalesOrderLine (ASC)` → `InventoryLot (ASC)` → `InventoryBalance (ASC)` → `InventoryTransaction`.
  - Pre-aggregates by `SalesOrderLineID` and `InventoryLotID` (handles multiple `DeliveryLine` rows sharing the same lot/order line).
  - Validates lot existence, `ProductID`, `DistributionCentreID`, expiry (`@AllowExpiredLot = 0`), cumulative dispatch `<= OrderedQuantity`, and `AvailableQuantity >= DispatchedQuantity` (protects `ReservedQuantity`).
  - Deducts `OnHandQuantity` atomically, inserts negative `SalesFulfilment` rows (`SourceDocumentType = 'SalesOrder'`, `PostingReference = 'DLV:<DeliveryID>:<DeliveryLineID>'`), updates status to `Dispatched`, and appends `DeliveryEvent`.
  - Hardened idempotency: verifies exact ledger parity on retry before returning `AlreadyDispatched` (throws `52010` on mismatch; throws `52011` on orphan rows).
- **`logistics.usp_ConfirmDelivery`** (`005_logistics_ConfirmDelivery.sql`, errors `52030–52059`):
  - Supports `Delivered`, `PartiallyDelivered`, `Failed`, and `Returned` (**never** writes to `inventory` tables).
  - Strict JSON validation on raw strings before casting (rejects malformed JSON, non-arrays, empty arrays, missing/non-numeric keys, duplicate/unknown/foreign/missing IDs, negatives, >3 decimal places, and `Delivered + Returned > Dispatched`).
  - Strict idempotency: verifies header details (when supplied) and line quantities (when JSON supplied) match identically before returning `AlreadyConfirmed` (`52036` on mismatch; `52035` on conflicting terminal status).

Deploy from repository root:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\005_logistics_workflows_deploy.sql"
```
