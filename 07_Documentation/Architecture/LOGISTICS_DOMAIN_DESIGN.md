# Logistics Domain Architecture Design (`DE_FOOD_SOURCE`)

- **Schema:** `logistics`
- **Status:** Architecture proposal — **no SQL implemented yet**
- **Branch:** `feature/logistics-schema` (off `main` at `ed7a24a`)
- **Planned scale:** ~500,000 deliveries / ~1,000,000 delivery lines (`MASTER_PROJECT_SPECIFICATION.md`)
- **Existing dependencies:** `core`, `sales`, `inventory`

---

## 1. Business Context

GlobalFood Distribution dispatches chilled, frozen, and ambient foodservice products from distribution centres to restaurant, hotel, retail, and institutional customers. Logistics owns the operational handoff between an approved `sales.SalesOrder` and physical fulfilment at the customer's receiving dock.

### In Scope
- Carrier and vehicle reference management (internal fleet and third-party carriers).
- Delivery planning against `sales.SalesOrder` and `sales.SalesOrderLine` (including partial deliveries and backorders).
- Lightweight route/stop grouping (`RouteCode`, `StopSequence`) without full TMS bloat.
- Dispatch lifecycle, stock deduction handoff to `inventory`, and delivery confirmation.
- Proof of delivery (PoD) reference capture.
- Failed delivery attempts, exceptions, and partial/full delivery returns.
- Append-only status/exception audit trail (`DeliveryEvent`).
- Header-vs-order delivery reconciliation view (`logistics.vw_DeliveryReconciliation`).

### Explicitly Out of Scope (Deferred)
- Real-time GPS telemetry / geofencing.
- Automated route optimization / VRP solvers.
- Freight billing, fuel surcharge rating, and carrier invoice settlement.
- Customer signature binary blob storage (store external PoD reference URI/ID only).
- Full multi-leg cross-dock hub-and-spoke shipment orchestration.

---

## 2. Existing Architecture Integration

| Existing Module | Objects Consumed by `logistics` | Integration Pattern |
|---|---|---|
| `core` | `DistributionCentre`, `Customer`, `Product` (via `SalesOrderLine` / `InventoryLot`) | Read-only FK references — zero duplication of master data. |
| `sales` | `SalesOrder`, `SalesOrderLine` | `Delivery` fulfils one `SalesOrder`; `DeliveryLine` fulfils one `SalesOrderLine`. Supports multiple partial deliveries per order. |
| `inventory` | `InventoryLot`, `InventoryBalance`, `InventoryTransaction` | Optional lot-level traceability on `DeliveryLine`. Dispatch procedure writes negative `MovementType = 'SalesFulfilment'` ledger entries (`SourceDocumentType = 'SalesOrder'`). |
| `procurement` | None directly | Indirectly supplies stock into `inventory` prior to sales fulfilment. |

---

## 3. Proposed Domain Entities (5 Tables)

| # | Table | PK Type | Responsibility |
|---:|---|---|---|
| 1 | `logistics.Carrier` | `INT IDENTITY(1,1)` | Internal fleet and third-party carrier master (`CarrierCode`, `CarrierName`, `CarrierType`, `IsActive`). |
| 2 | `logistics.Vehicle` | `INT IDENTITY(1,1)` | Delivery vehicle master scoped to carrier and home DC (`Dry`, `Refrigerated`, `Frozen`, `MultiTemp`, `MaxPayloadKg`). |
| 3 | `logistics.Delivery` | `BIGINT IDENTITY(1,1)` | Delivery header for one `SalesOrder` from one `DistributionCentre` to one `Customer`, with optional `CarrierID`, `VehicleID`, `RouteCode`, `StopSequence`, planned/actual timestamps, `DeliveryStatus`, PoD reference, and failure reason. |
| 4 | `logistics.DeliveryLine` | `BIGINT IDENTITY(1,1)` | Line-level fulfilment tracking `PlannedQuantity`, `DispatchedQuantity`, `DeliveredQuantity`, `ReturnedQuantity`, and optional `InventoryLotID`. |
| 5 | `logistics.DeliveryEvent` | `BIGINT IDENTITY(1,1)` | Append-only event/exception log recording every status transition, PoD capture, and failed delivery attempt. |

---

## 4. Mermaid Entity Relationship Diagram

```mermaid
erDiagram
    DistributionCentre ||--o{ Vehicle : "home DC"
    Carrier ||--o{ Vehicle : "operates"
    Carrier ||--o{ Delivery : "carries"
    Vehicle ||--o{ Delivery : "assigned to"
    DistributionCentre ||--o{ Delivery : "dispatches"
    Customer ||--o{ Delivery : "receives"
    SalesOrder ||--o{ Delivery : "fulfilled by"
    Delivery ||--|{ DeliveryLine : "contains"
    SalesOrderLine ||--o{ DeliveryLine : "delivered via"
    InventoryLot ||--o{ DeliveryLine : "picked from"
    Delivery ||--o{ DeliveryEvent : "audit trail"

    Carrier {
        int CarrierID PK
        varchar(30) CarrierCode UK
        varchar(150) CarrierName
        varchar(25) CarrierType
        bit IsActive
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    Vehicle {
        int VehicleID PK
        varchar(30) VehicleCode UK
        int CarrierID FK
        int DistributionCentreID FK
        varchar(25) VehicleType
        decimal(10_2) MaxPayloadKg
        bit IsActive
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    Delivery {
        bigint DeliveryID PK
        varchar(30) SourceSystemCode UK
        varchar(50) SourceDeliveryID UK
        varchar(40) DeliveryNumber UK
        bigint SalesOrderID FK
        bigint CustomerID FK
        int DistributionCentreID FK
        int CarrierID FK
        int VehicleID FK
        varchar(30) RouteCode
        int StopSequence
        date PlannedDeliveryDate
        datetime2(3) DispatchedAtUtc
        datetime2(3) DeliveredAtUtc
        varchar(25) DeliveryStatus
        varchar(120) ProofOfDeliveryRef
        varchar(120) ReceivedByName
        varchar(200) FailureReason
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    DeliveryLine {
        bigint DeliveryLineID PK
        bigint DeliveryID FK
        bigint SalesOrderID FK
        bigint SalesOrderLineID FK
        int LineNumber UK
        varchar(30) SourceSystemCode UK
        varchar(60) SourceDeliveryLineID UK
        bigint InventoryLotID FK
        decimal(18_3) PlannedQuantity
        decimal(18_3) DispatchedQuantity
        decimal(18_3) DeliveredQuantity
        decimal(18_3) ReturnedQuantity
        varchar(200) LineExceptionReason
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    DeliveryEvent {
        bigint DeliveryEventID PK
        bigint DeliveryID FK
        varchar(25) EventStatus
        datetime2(3) OccurredAtUtc
        nvarchar(128) RecordedBy
        varchar(300) Notes
        datetime2(3) CreatedAtUtc
    }
```

---

## 5. End-to-End Business Workflow

```mermaid
flowchart LR
    A["SalesOrder (Confirmed)"] --> B["Plan Delivery (Planned)"]
    B --> C["Pick & Stage (Picking)"]
    C --> D["Assign Carrier / Vehicle / Route"]
    D --> E["Dispatch (Dispatched)"]
    E --> F["Inventory Deduction: SalesFulfilment (-)"]
    E --> G["In Transit (InTransit)"]
    G --> H{"Customer Dock Outcome"}
    H -->|"All accepted"| I["Delivered + PoD"]
    H -->|"Partial accepted"| J["PartiallyDelivered + PoD + Backorder"]
    H -->|"Refused / Closed"| K["Failed + Retry or Cancel"]
    I --> L["SalesOrder status sync"]
    J --> B
    K --> B
```

### Valid State Transitions (`DeliveryStatus`)

| From | Allowed To | Key Validation / Side Effect |
|---|---|---|
| `Planned` | `Picking`, `Cancelled` | Order must not be `Cancelled` or deleted; `PlannedQuantity > 0`. |
| `Picking` | `Dispatched`, `Cancelled` | `DispatchedQuantity <= PlannedQuantity`; carrier/vehicle optional for pickup, required for delivery. |
| `Dispatched` | `InTransit`, `Delivered`, `PartiallyDelivered`, `Failed`, `Returned` | **Single transaction on dispatch:** inserts negative `InventoryTransaction` (`SalesFulfilment`), updates `InventoryBalance`, sets `DispatchedAtUtc`, logs `DeliveryEvent`. |
| `InTransit` | `Delivered`, `PartiallyDelivered`, `Failed`, `Returned` | No second inventory deduction. |
| `PartiallyDelivered` | `Closed` (or remain terminal) | `ProofOfDeliveryRef` recommended; undelivered balance remains eligible for a follow-up `Delivery`. |
| `Delivered` | *(terminal)* | `DeliveredAtUtc IS NOT NULL`; `DeliveredQuantity = DispatchedQuantity` on all active lines. |
| `Failed` | `Planned` (reschedule) or `Cancelled` | `FailureReason IS NOT NULL`; physical return to DC requires a separate controlled inventory adjustment/return step (not automatic double-credit). |
| `Returned` | *(terminal)* | Return reason logged; restock decision handled explicitly via `inventory`. |
| `Cancelled` | *(terminal)* | Allowed only before `Dispatched` (never silently reverses posted ledger rows). |

### Transaction Boundaries, Idempotency & Audit
- **Dispatch transaction:** Locks `Delivery` header (`UPDLOCK, HOLDLOCK`) + validates status + resolves `InventoryLot`/`InventoryBalance` + writes `InventoryTransaction` (`PostingReference = 'DLV:' + DeliveryID + ':' + DeliveryLineID`, unique for idempotency) + updates `InventoryBalance` + transitions `DeliveryStatus = 'Dispatched'` + appends `DeliveryEvent`.
- **Delivery confirmation transaction:** Locks `Delivery` header + validates status in (`Dispatched`, `InTransit`) + updates line delivered/returned quantities + records PoD + transitions status + appends `DeliveryEvent`. **Never touches `InventoryBalance`.**
- **Audit columns:** `CreatedAtUtc`, `ModifiedAtUtc` (`DATETIME2(3)` UTC; `UPDATE` must set `ModifiedAtUtc` explicitly), `RowVer`, `IsDeleted`, plus append-only `DeliveryEvent`.

---

## 6. Key Constraints & Indexing Recommendations

### Unique Constraints
- `Carrier`: `UQ_Carrier_Code (CarrierCode)`
- `Vehicle`: `UQ_Vehicle_Code (VehicleCode)`
- `Delivery`: `UQ_Delivery_SourceKey (SourceSystemCode, SourceDeliveryID)`, `UQ_Delivery_Number (DeliveryNumber)`, `UQ_Delivery_DeliveryAndOrder (DeliveryID, SalesOrderID)` *(for composite FK)*
- `DeliveryLine`: `UQ_DeliveryLine_SourceKey (SourceSystemCode, SourceDeliveryLineID)`, `UQ_DeliveryLine_DeliveryLineNumber (DeliveryID, LineNumber)`

### Cross-Table Order-Line Integrity Trade-off
- `procurement` enforced composite FK integrity by adding `UQ_PurchaseOrderLine_OrderAndLine (PurchaseOrderID, PurchaseOrderLineID)`.
- For `sales.SalesOrderLine`, either:
  1. **Option A (Recommended):** Add a separate additive migration adding `UQ_SalesOrderLine_OrderAndLine (SalesOrderID, SalesOrderLineID)` so `DeliveryLine` enforces the composite FK structurally (matches `procurement`).
  2. **Option B (No `sales` DDL change):** Use a single-column FK `DeliveryLine.SalesOrderLineID -> sales.SalesOrderLine.SalesOrderLineID` and validate `SalesOrderID` agreement inside `usp_DispatchDelivery`.

### CHECK Constraints
- `Carrier.CarrierType IN ('InternalFleet', 'ThirdParty', 'CustomerPickup')`
- `Vehicle.VehicleType IN ('Dry', 'Refrigerated', 'Frozen', 'MultiTemp')` and `MaxPayloadKg > 0`
- `Delivery.DeliveryStatus IN ('Planned', 'Picking', 'Dispatched', 'InTransit', 'Delivered', 'PartiallyDelivered', 'Failed', 'Returned', 'Cancelled')`
- `Delivery.StopSequence IS NULL OR StopSequence > 0`
- `Delivery`: `DispatchedAtUtc IS NOT NULL` when status in (`Dispatched`, `InTransit`, `Delivered`, `PartiallyDelivered`, `Failed`, `Returned`); `DeliveredAtUtc IS NOT NULL` when `Delivered`
- `DeliveryLine`: `LineNumber > 0`, `PlannedQuantity > 0`, `DispatchedQuantity >= 0 AND <= PlannedQuantity`, `DeliveredQuantity >= 0`, `ReturnedQuantity >= 0`, `DeliveredQuantity + ReturnedQuantity <= DispatchedQuantity`

### Recommended Nonclustered Indexes
- `Delivery`: `(PlannedDeliveryDate, DeliveryStatus) INCLUDE (CustomerID, DistributionCentreID, CarrierID)`
- `Delivery`: `(SalesOrderID, PlannedDeliveryDate DESC) INCLUDE (DeliveryStatus)`
- `Delivery`: `(RouteCode, StopSequence)` filtered `WHERE RouteCode IS NOT NULL`
- `Delivery`: `(ModifiedAtUtc, DeliveryID)` for incremental ETL watermarks
- `DeliveryLine`: `(SalesOrderLineID) INCLUDE (DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)`
- `DeliveryLine`: `(InventoryLotID)` filtered `WHERE InventoryLotID IS NOT NULL`
- `DeliveryLine`: `(ModifiedAtUtc, DeliveryLineID)`
- `DeliveryEvent`: `(DeliveryID, OccurredAtUtc)`

---

## 7. Enterprise Design Decisions & Trade-offs

| Decision | Choice | Rationale & Trade-off |
|---|---|---|
| **Shipment vs. Delivery** | Single `Delivery` header per `SalesOrder` delivery + lightweight `RouteCode`/`StopSequence` | Avoids 3 extra junction tables (`Shipment`, `Route`, `Stop`) while directly matching the `MASTER_PROJECT_SPECIFICATION.md` target (`500K deliveries / 1M lines`) and simplifying `FactDelivery`. Can evolve into a parent `Route` table later if needed. |
| **Multi-order trucks** | Shared `RouteCode` + `VehicleID` across multiple `Delivery` rows | Captures truck consolidation without complicating the 1:N `SalesOrder -> Delivery` relationship. |
| **Partial deliveries & backorders** | Multiple `Delivery` rows per `SalesOrder` | Reconciled cleanly by `logistics.vw_DeliveryReconciliation` comparing `SUM(DeliveredQuantity)` vs. `SalesOrderLine.OrderedQuantity`. |
| **Inventory reservation vs. deduction** | Deduct at **Dispatch** (`SalesFulfilment`); defer soft reservation procedure | Keeps initial scope tight and guarantees stock leaves the ledger when trucks leave the dock. Reservation can be layered onto `InventoryBalance.ReservedQuantity` later without altering `Delivery`. |
| **Dispatch vs. delivery confirmation** | Separate lifecycle steps | Dispatch owns the inventory ledger deduction; confirmation owns PoD and dock exceptions so delivery retries never double-deduct stock. |
| **Failed deliveries & returns** | Explicit `Failed` / `Returned` status + `FailureReason` + manual/controlled restock | In foodservice cold-chain logistics, refused perishable goods cannot automatically be assumed restockable. Restock goes through a controlled `inventory` adjustment or return procedure. |
| **Carrier/Vehicle optionality** | Nullable FKs on `Delivery` | Supports planning before dispatch assignment and customer-pickup orders. |

---

## 8. Risks & Assumptions

- **Storage stability:** Continue monitoring SQL Server `ERRORLOG` for `823`/`9001`/`error 21` and keep `E:\` backups intact.
- **Perishable expiry:** `DeliveryLine.InventoryLotID` is nullable for flexibility; cold-chain products should require lot selection inside `usp_DispatchDelivery`.
- **Single-column vs. composite FK decision:** Needs review before implementing `DeliveryLine` (Option A touches `sales.SalesOrderLine` with one non-destructive unique constraint; Option B leaves `sales` untouched).
- **Concurrency:** Multiple partial deliveries for the same `SalesOrderLine` must serialize inside the dispatch procedure to avoid over-dispatching beyond `OrderedQuantity`.

---

## 9. Proposed Implementation Phases

1. **Phase 1 — Table DDL & Migration (`feature/logistics-schema`):** Create `18_logistics_Carrier.sql` through `22_logistics_DeliveryEvent.sql`, `vw_DeliveryReconciliation.sql`, `004_logistics_schema_deploy.sql`, and `verify_logistics_schema.sql`.
2. **Phase 2 — Controlled Posting Procedures:** Implement `logistics.usp_DispatchDelivery` (atomic inventory `SalesFulfilment` deduction) and `logistics.usp_ConfirmDelivery` (PoD & exception recording).
3. **Phase 3 — Validation & Documentation:** Deploy strictly to `DE_FOOD_SOURCE_DEV`, run integration fixture tests (partial delivery, failed delivery, return, idempotency, regression checks on `core`/`sales`/`procurement`/`inventory`), write `LOGISTICS_DATA_MODEL.md`.
4. **Phase 4 — Git Delivery:** Commit, push `feature/logistics-schema`, open PR into `main`, then proceed to synthetic data generation (Phase 3 of master roadmap).
