# Python ETL Pipeline Design (`DE_FOOD_SOURCE_DEV` → `DE_FOOD_DW`)

- **Status:** Implemented & verified on `TEST` (Phases 8B–11); **production deployment pending approval**
- **Module path:** `02_ETL/Python/src/etl/` (**deliberately separate** from datagen `02_ETL/Python/config/settings.py`)
- **Control DB:** `DE_FOOD_CONTROL[_TEST]` (`ctl.*`)
- **Related documents:** [DW_ARCHITECTURE.md](DW_ARCHITECTURE.md), [DIMENSIONAL_MODEL.md](DIMENSIONAL_MODEL.md), [SOURCE_TO_TARGET_MAPPING.md](SOURCE_TO_TARGET_MAPPING.md), [ADR-002](adr/ADR-002-incremental-extraction-hybrid.md)–[ADR-011](adr/ADR-011-factdelivery-otif-semantics.md)

---

## 1. End-to-End Orchestration Workflow

```mermaid
sequenceDiagram
    participant CLI as Python ETL Runner
    participant CTL as DE_FOOD_CONTROL (ctl.*)
    participant SRC as DE_FOOD_SOURCE_DEV
    participant STG as DE_FOOD_DW (stg.*)
    participant DW as DE_FOOD_DW (dw.*)

    CLI->>CTL: 1. Create BatchRun (status=RUNNING)
    CLI->>CTL: 2. Read ctl.Watermark per source table
    CLI->>SRC: 3. Extract chunks (FULL_HASH / Composite WM / PK WM)
    CLI->>STG: 4. Append BatchID-scoped chunks into stg.* (never TRUNCATE)
    CLI->>STG: 5. Run DQ checks & detect core disappearances
    CLI->>CTL: Log ctl.DataQualityResult & ctl.RejectQuarantine
    CLI->>DW: 6. Upsert Dim* (SCD1 / Hybrid SCD1+2 / SCD2) in order
    CLI->>DW: 7. Staged UPDATE + INSERT into Fact* (per chunk)
    CLI->>SRC: 8. Read source totals & 4 reconciliation views
    CLI->>DW: Compare DW totals vs source totals
    alt All checks & reconciliation pass
        CLI->>CTL: 9. Advance ctl.Watermark & mark BatchRun=SUCCEEDED
    else Any critical check or exception fails
        CLI->>CTL: 9. Hold ctl.Watermark, log error, mark BatchRun=FAILED
    end
```

---

## 2. Implemented Module Layout (`02_ETL/Python/src/etl/`)

| Module / Subpackage | Responsibility |
|---|---|
| `config.py`, `db.py`, `exceptions.py`, `retry.py`, `logging_config.py`, `models.py` | Typed Pydantic config (`pipeline.json`, `use_source_snapshot_isolation=false`), strict env allow-lists, `DB_NAME()` gate, retry/backoff, structured JSONL logging with secret redaction. |
| `control/repository.py`, `batch.py` | `BatchRun` lifecycle, single-flight `sp_getapplock`, `Watermark` read/atomic finalisation, `DataQualityResult` & `RejectQuarantine` writers. |
| `extract/` (`hashing.py`, `specs.py`, `watermark_sql.py`) | Chunked extractors (`FULL_HASH`, `COMPOSITE_TS_PK`, `MONOTONIC_PK`) with deterministic `ORDER BY`, header-to-line propagation, and SHA-256 `RowHash`. |
| `stage/` (`loader.py`, `purge.py`) | `stg.*` `BatchID`-scoped chunked `fast_executemany` append (never `TRUNCATE`) and standalone 7-day purge for `Succeeded` batches only. |
| `dq/validator.py` | Pre-load staging DQ rules (10 duplicate-key, 5 domain-balance, empty-extract guard, core disappearance `> 5%` critical block). |
| `dimensions/` (`dim_date.py`, `loader.py`) | Staged `UPDATE` + `INSERT` loaders for SCD1, SCD2, Hybrid SCD1+2, and inferred late-arriving stub hydration (`commit=False` inside atomic DW publication). |
| `facts/` (`kpi.py`, `loader.py`) | Historical event-date SCD2 key resolution, `FactDelivery` OTIF precedence & `Asia/Colombo` cutover, staged `UPDATE` + `INSERT` with surrogate-key self-healing. |
| `reconcile.py` | 19 source-vs-DW reconciliation checks (counts, monetary/quantity totals, 4 source `vw_*Reconciliation` views) plus unknown-OTIF reporting. |
| `monitoring/` (`health.py`, `alerts.py`) | Read-only health collector/CLI (`0/1/2`) and provider-independent alert dispatcher (local logging default; webhook and SMTP adapters disabled until approved). |
| `runner.py` | Orchestrator executing staging → DQ → **single-transaction atomic DW publication** (dims + facts + 19 recon checks) → atomic control finalisation, with opt-in source `SNAPSHOT` isolation. |

---

## 3. Hybrid Incremental Extraction & Source-Consistency Limitations

See [ADR-002](adr/ADR-002-incremental-extraction-hybrid.md) for trade-off details.

| Table Group | Strategy | Watermark Predicate | Supporting Source Index |
|---|---|---|---|
| `core.DistributionCentre`, `core.Supplier`, `core.Product` *(joins `ProductCategory`, `Supplier`)*, `core.Customer` *(joins `DistributionCentre`)*, `logistics.Carrier` | **`FULL_HASH`** | Extract full table; compute SHA-256 `RowHash` over business attributes (and split `RowHashScd1`/`RowHashScd2` for `DimCustomer`). | Clustered PK scan (tiny volume; `< 125K` rows even at full target scale). |
| `sales.SalesOrder`, `sales.SalesOrderLine`, `procurement.PurchaseOrder`, `procurement.PurchaseOrderLine`, `procurement.PurchaseReceipt`, `procurement.PurchaseReceiptLine`, `logistics.Delivery`, `logistics.DeliveryLine` *(joins `Vehicle`, `InventoryLot`)* | **`COMPOSITE_TS_PK`** | `ModifiedAtUtc >= DATEADD(SECOND, -@Lookback, @WM)` with default **`@Lookback = 300s`** (5 min overlap); zero-lookback predicate when `@Lookback = 0`: `(ModifiedAtUtc > @WM) OR (ModifiedAtUtc = @WM AND PK > @LastPK)`; full extract when `@WM IS NULL`. | Existing `IX_*_ModifiedAtUtc (ModifiedAtUtc, <PK>)` indexes. |
| `inventory.InventoryTransaction` *(joins `InventoryLot`)* | **`MONOTONIC_PK`** | `InventoryTransactionID > @LastPK` (append-only immutable ledger; `logistics.DeliveryEvent` deferred). | Clustered PK seek. |

### Explicitly Documented Source-Timestamp Limitations & Consistency Strategy
1. **`core.*` tables lack `ModifiedAtUtc`, `RowVer`, and `IsDeleted`:** Timestamp extraction **cannot** detect updates or deletes on core masters. Full extract + hash diff handles updates; disappearance detection quarantines missing keys without deleting DW rows.
2. **Same-millisecond ties & clock skew:** `ModifiedAtUtc` has `DATETIME2(3)` (1 ms) precision. The composite `(ModifiedAtUtc, PK)` predicate + `300s` lookback overlap prevents skipping tied or in-flight rows committed shortly after the previous watermark read.
3. **Unmaintained `ModifiedAtUtc` risk:** Direct ad-hoc `UPDATE`s bypassing stored procedures might forget to bump `ModifiedAtUtc`. Mitigation: operational SPs already maintain `ModifiedAtUtc`, and periodic full-reconciliation checks (e.g., weekly) detect silent drift.
4. **Source changes during multi-table extraction:** Reading `SalesOrder` and `SalesOrderLine` in separate queries under default `READ COMMITTED` can see transient mismatches if concurrent OLTP writes occur mid-extract. Mitigation:
   - Extract parent+child pairs using header-affected unioning (any changed `Order` re-extracts all its lines) and check `ROW_COUNT`/math inside reconciliation.
   - When concurrent writers are introduced later, enable **`READ_COMMITTED_SNAPSHOT`** or wrap extraction inside `SNAPSHOT` isolation (requires explicit future approval — do **not** alter `DE_FOOD_SOURCE_DEV` settings in Phase 4.2).
5. **Change Tracking is OFF (`0`):** Deferred until a measured CDC requirement justifies enabling it.

---

## 4. Staged `UPDATE` + `INSERT` Pattern (No Unprotected `MERGE`)

Approved Decision #10 mandates **explicit two-step staged `UPDATE` + `INSERT`** inside controlled transactions rather than SQL Server `MERGE` (which carries known concurrency/race-condition and Halloween-protection edge cases without careful hint tuning).

### SCD1 Dimension Pattern (`DimSupplier`, `DimDistributionCentre`, `DimCarrier`)
1. `UPDATE d SET ..., d.RowHash = s.RowHash, d.ModifiedAtUtc = @Now, d.LastSeenBatchID = @BatchID FROM dw.Dim* d JOIN stg.* s ON s.BK = d.BK WHERE d.RowHash <> s.RowHash OR d.IsInferred = 1;`
2. `INSERT INTO dw.Dim* (...) SELECT ... FROM stg.* s WHERE NOT EXISTS (SELECT 1 FROM dw.Dim* d WHERE d.BK = s.BK);`

### SCD2 Dimension Pattern (`DimProduct`)
1. **Expire changed current rows:** `UPDATE d SET d.EffectiveToUtc = @ChangeUtc, d.IsCurrent = 0, d.ModifiedAtUtc = @Now FROM dw.DimProduct d JOIN stg.Product s ON s.ProductCode = d.ProductCode WHERE d.IsCurrent = 1 AND d.IsInferred = 0 AND d.RowHash <> s.RowHash;`
2. **Hydrate inferred stubs (same surrogate key):** `UPDATE d SET ..., d.IsInferred = 0, d.RowHash = s.RowHash, d.ModifiedAtUtc = @Now FROM dw.DimProduct d JOIN stg.Product s ON s.ProductCode = d.ProductCode WHERE d.IsCurrent = 1 AND d.IsInferred = 1;`
3. **Insert new & new-version rows:** `INSERT INTO dw.DimProduct (..., EffectiveFromUtc, EffectiveToUtc, IsCurrent, IsInferred) SELECT ..., CASE WHEN EXISTS (prior row) THEN @ChangeUtc ELSE '1900-01-01T00:00:00.000' END, '9999-12-31T23:59:59.999', 1, 0 FROM stg.Product s WHERE NOT EXISTS (SELECT 1 FROM dw.DimProduct d WHERE d.ProductCode = s.ProductCode AND d.IsCurrent = 1);`

### Hybrid SCD1+2 Dimension Pattern (`DimCustomer`)
- **Step 1 (SCD1 in place across ALL versions of matching `CustomerCode`):** Update `CustomerName`, `Email`, `Phone` where `RowHashScd1 <> s.RowHashScd1`.
- **Step 2 (SCD2):** Run the exact 3-step SCD2 expire / hydrate / insert pattern above driven strictly by `RowHashScd2`.

### Idempotent Fact Pattern (`FactSales`, `FactPurchase`, `FactPurchaseReceipt`, `FactDelivery`)
1. Pre-resolve surrogate keys (using event-date SCD2 range join) into a staging/resolved temp table.
2. `UPDATE f SET ... FROM dw.Fact* f JOIN #Resolved r ON r.NaturalKey = f.NaturalKey WHERE f.RowHash <> r.RowHash;` *(ensures status, delete, and delivery-outcome updates are applied idempotently).*
3. `INSERT INTO dw.Fact* (...) SELECT ... FROM #Resolved r WHERE NOT EXISTS (SELECT 1 FROM dw.Fact* f WHERE f.NaturalKey = r.NaturalKey);`
*(For append-only `FactInventoryTransaction`, Step 2 is skipped — `INSERT ... WHERE NOT EXISTS` guarantees idempotency.)*

---

## 5. Transaction Boundaries, Retries & Failure Recovery

- **Transaction scope (Atomic DW Publication — see [ADR-009](adr/ADR-009-atomic-warehouse-publication.md) & [ADR-010](adr/ADR-010-watermark-management.md)):**
  - `ctl.BatchRun` start/diagnostics commit immediately in `DE_FOOD_CONTROL[_TEST]` so crashes remain visible.
  - Each `stg.*` table loads in chunked committed `BatchID`-scoped appends (`10K` default, never `TRUNCATE`). Failed batches are retained indefinitely; succeeded batches become eligible for standalone 7-day purge.
  - **All 6 dimensions, all 5 facts, and all 19 reconciliation checks execute inside ONE shared `dw_pub_conn` transaction** (`commit=False` on all inner loaders, zero inner T-SQL `BEGIN/COMMIT/ROLLBACK`). It commits **only after** all 19 reconciliation checks pass.
  - `BatchRun = Succeeded` and all 14 watermarks advance atomically inside one `DE_FOOD_CONTROL[_TEST]` transaction (`finalise_batch_atomically()`).
- **Retry policy:** Transient ODBC/deadlock errors (`40001`, `1205`, `08S01`) retry up to **3 times** with exponential backoff (`1s`, `3s`, `9s`). Data/integrity/constraint/safety-gate errors **fail fast** with zero retry.
- **Restartability:** Rerunning a `FAILED` batch starts a **new** `BatchID` using the **unchanged** `ctl.Watermark`. Because every `dw.*` load is idempotent by natural key, previously committed chunks update cleanly with zero duplicates.
- **Dry-run mode:** `--dry-run` connects read-only, counts extractable delta rows, prints planned operations, writes nothing to `DE_FOOD_DW` or `DE_FOOD_CONTROL`.

---

## 6. Data-Quality & Reconciliation Gates

| Gate | Example Rules | Action on Failure |
|---|---|---|
| **Staging completeness** | Zero duplicate natural keys within batch; required columns non-null | Quarantine row (`DUPLICATE_KEY` / `DQ_VIOLATION`); abort on `CRITICAL`. |
| **Core disappearance** | Previously loaded `core.*` key absent from current full extract | Keep DW row untouched; quarantine as `CoreDisappearance` (`Warning` if `<= 5%`, `Critical` batch failure if `> 5%` of dimension rows missing). |
| **Domain rules** | `OrderedQuantity > 0`; `Received = Accepted + Rejected`; `Gross - Discount = Net`; `UnitCost >= 0`; `UnitPrice >= 0` | Quarantine offending row; fail on `CRITICAL`. |
| **Referential integrity** | Zero orphan surrogate FKs (`-1` allowed only with logged `WARNING`; inferred stubs tracked) | Log `LATE_ARRIVING` / `ORPHAN_FK`. |
| **Source-to-DW reconciliation** | Exact row-count & sum parity between `DE_FOOD_SOURCE_DEV` (including the 4 `vw_*Reconciliation` views) and `dw.Fact*` (`IsDeleted=0` filtered consistently) | Hold `ctl.Watermark`, record `ctl.DataQualityResult`, mark `BatchRun = FAILED`. |

---

## 7. Resolved Operational Decisions (Phase 4.2B / Phase 8)
1. **Inventory snapshot cutover:** `Asia/Colombo` business-day cutover with UTC timestamps stored (physical `FactInventoryDailySnapshot` implementation deferred).
2. **Staging retention:** Failed batches are retained indefinitely; succeeded batches are eligible for `BatchID`-scoped purge after 7 days via a separate purge command (never `TRUNCATE`).
3. **Core disappearance threshold:** Missing core keys are quarantined in `ctl.RejectQuarantine` without deleting dimension rows; `> 5%` missing in a dimension table triggers a `Critical` batch failure.
4. **Deferred entities & retries:** `logistics.DeliveryEvent` extraction is deferred; failed batches are always retried by creating a new `BatchID` (`RetryOfBatchID`), never resumed in place.

### Phase 8B.2 Approved `FactDelivery` KPI & Timezone Decisions

5. **`dw.FactDelivery.ShortQuantity` nullability & formula (migration deferred to pre-Phase 8B.5):**
   - `dw.FactDelivery.ShortQuantity` will be nullable (`DECIMAL(18,3) NULL`).
   - Formula for final delivery statuses (`Delivered`, `PartiallyDelivered`, `Failed`, `Returned`):
     `ShortQuantity = DispatchedQuantity - DeliveredQuantity - ReturnedQuantity`
   - Status semantics:
     - `Planned`, `Picking`, `Dispatched`, `InTransit`: `NULL` (shortage is not yet determined).
     - `Cancelled`: `0`.
     - `Delivered`, `PartiallyDelivered`, `Failed`, `Returned`: calculated using the formula above.
   - **Failed / Returned source validation rule:** For a `Failed` or `Returned` delivery line with `DeliveredAtUtc IS NULL`, `DeliveredQuantity` must be `0` (confirmed against `DE_FOOD_SOURCE_DEV`: `0` of `179` `Failed` lines and `0` of `126` `Returned` lines have `DeliveredQuantity > 0`). If a source record violates this rule (`DeliveredQuantity <> 0`), quarantine the line in `ctl.RejectQuarantine` rather than silently calculating a misleading shortage or KPI.
   - *Implementation status:* Migration `01_Database/Warehouse/Migrations/001_warehouse_factdelivery_shortqty_nullable.sql` is **deployed and verified on `DE_FOOD_DW_TEST`** (`is_nullable = 1`), and **pending approved production execution on `DE_FOOD_DW`** (currently `is_nullable = 0`).

6. **Source investigation — why `PartiallyDelivered` has `DeliveredAtUtc IS NULL`:**
   - `logistics.usp_ConfirmDelivery` intentionally assigns `DeliveredAtUtc = @NowUtc` **only** when `@OutcomeStatus = 'Delivered'`, leaving `DeliveredAtUtc` `NULL` for `PartiallyDelivered`, `Failed`, and `Returned` (consistent with `CK_Delivery_DeliveredTimestamp` on `logistics.Delivery`).
   - Although `usp_ConfirmDelivery` appends a header-level `logistics.DeliveryEvent` row with `EventStatus = 'PartiallyDelivered'`, that event is at delivery-header grain (no `DeliveryLineID`), is stamped at confirmation time rather than historical line-level delivery time, and `logistics.DeliveryEvent` is deferred from Phase 8 extraction.
   - **Classification:** Intentional source behaviour — **not** a data-generator defect. Do **not** substitute `DeliveryEvent.OccurredAtUtc` for a line-level actual delivery timestamp.

7. **`FactDelivery` KPI ordered precedence (`IsDeliveredOnTime`, `IsInFull`, `IsOTIF`):**
   Earlier rules take strict priority over later rules:
   - **Rule 1 — Deleted and Cancelled records:** For a deleted delivery (`IsDeliveryDeleted = 1`), deleted delivery line (`IsLineDeleted = 1`), or `Cancelled` delivery:
     - `IsDeliveredOnTime = NULL`, `IsInFull = NULL`, `IsOTIF = NULL`
     - Takes precedence even if `DeliveredAtUtc` is populated.
   - **Rule 2 — `Failed` and `Returned` deliveries without a completion timestamp (`DeliveredAtUtc IS NULL`):**
     - `IsDeliveredOnTime = NULL`, `IsInFull = 0`, `IsOTIF = 0`
     - If a `Failed` or `Returned` line has `DeliveredQuantity <> 0`, quarantine the line in `ctl.RejectQuarantine` rather than silently calculating misleading KPIs.
   - **Rule 3 — `PartiallyDelivered` without a completion timestamp (`DeliveredAtUtc IS NULL`):**
     - `IsDeliveredOnTime = NULL` (actual completion time is unknown; do not substitute `DeliveryEvent.OccurredAtUtc`).
     - `IsInFull = 1` only when `DispatchedQuantity > 0`, `DeliveredQuantity = DispatchedQuantity`, and `ReturnedQuantity = 0`; otherwise `IsInFull = 0`.
     - `IsOTIF = 0` when `IsInFull = 0` (a short line is definitively not OTIF regardless of arrival time).
     - `IsOTIF = NULL` when `IsInFull = 1` (line was in full, but timeliness cannot be established).
   - **Rule 4 — Other non-final statuses without a completion timestamp (`Planned`, `Picking`, `Dispatched`, `InTransit`):**
     - `IsDeliveredOnTime = NULL`, `IsInFull = NULL`, `IsOTIF = NULL`
   - **Rule 5 — Completed deliveries with a valid completion timestamp (`DeliveryStatus = 'Delivered'` and `DeliveredAtUtc IS NOT NULL`):**
     - `IsDeliveredOnTime = 1` when `CAST((DeliveredAtUtc AT TIME ZONE 'UTC') AT TIME ZONE 'Sri Lanka Standard Time' AS DATE) <= PlannedDeliveryDate`; otherwise `0`.
     - `IsInFull = 1` only when `DispatchedQuantity > 0`, `DeliveredQuantity = DispatchedQuantity`, and `ReturnedQuantity = 0`; otherwise `IsInFull = 0`.
     - `IsOTIF = 1` only when `IsDeliveredOnTime = 1` and `IsInFull = 1`; otherwise `0`.

8. **`PlannedDeliveryDate` business-calendar timezone rule:**
   - `PlannedDeliveryDate` is a Sri Lanka business-calendar `DATE` (`Asia/Colombo`, SQL Server timezone `'Sri Lanka Standard Time'`, UTC+05:30).
   - Always convert UTC delivery timestamps (`DeliveredAtUtc`) to `'Sri Lanka Standard Time'` (`Asia/Colombo`) before comparing against `PlannedDeliveryDate`.

9. **Reporting implications for `NULL` (unknown) OTIF:**
   - `IsOTIF = NULL` on non-cancelled, active final deliveries represents an **unknown outcome**, **not** a pass or a failure. Never classify unknown OTIF rows as successes or failures.
   - Observed baseline in `DE_FOOD_SOURCE_DEV` (`2,607` total delivery lines):
     - `111` `PartiallyDelivered` deliveries spanning `545` delivery lines: `434` lines are in-full with unknown timeliness (`IsOTIF = NULL`), and `111` lines are short (`IsInFull = 0`, `IsOTIF = 0` — definite OTIF failures).
     - `90` `Cancelled` lines are excluded from KPI evaluation (`IsOTIF = NULL`).
     - `2,083` lines have known OTIF outcomes (`1,667` `Delivered` + `305` `Failed`/`Returned` + `111` short `PartiallyDelivered`).
     - `434` lines have unknown OTIF outcomes — approximately **`17.2%`** of the `2,517` non-cancelled lines (`16.6%` of all `2,607` lines).
   - Downstream `mart` and BI reporting must expose three metrics side by side so excluded lines remain visible and the OTIF rate is never misleading:
     - **Known-outcome OTIF rate** (evaluated strictly over rows where `IsOTIF IS NOT NULL`).
     - **`UnknownOTIFLineCount`** (active, non-cancelled final delivery lines with `IsOTIF IS NULL`).
     - **`UnknownOTIFPct`** (`UnknownOTIFLineCount` as a percentage of active, non-cancelled delivery lines).
