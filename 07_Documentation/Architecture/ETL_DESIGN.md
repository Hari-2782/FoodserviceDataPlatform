# Python ETL Pipeline Design (`DE_FOOD_SOURCE_DEV` → `DE_FOOD_DW`)

- **Status:** Design approved (Phase 4.2A) — **NOT YET IMPLEMENTED**
- **Target module path:** `02_ETL/Python/src/etl/` (reusing `02_ETL/Python/config/settings.py`)
- **Control DB:** `DE_FOOD_CONTROL` (`ctl.*`)
- **Related documents:** [DW_ARCHITECTURE.md](DW_ARCHITECTURE.md), [DIMENSIONAL_MODEL.md](DIMENSIONAL_MODEL.md), [SOURCE_TO_TARGET_MAPPING.md](SOURCE_TO_TARGET_MAPPING.md), [ADR-002](adr/ADR-002-incremental-extraction-hybrid.md), [ADR-003](adr/ADR-003-scd-policy.md)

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

## 2. Proposed Module Layout (`02_ETL/Python/src/etl/`)

| Module | Responsibility |
|---|---|
| `config.py` | Pydantic ETL settings (chunk size `10,000–25,000`, lookback seconds `300`, retry count/backoff, allowed source/target DB gates). |
| `db.py` | Context-managed `pyodbc` connections with explicit `DB_NAME()` verification: read-only for `DE_FOOD_SOURCE_DEV`, write-allowed strictly for `DE_FOOD_DW` and `DE_FOOD_CONTROL`. Never touches `DE_FOOD_SOURCE`. |
| `control.py` | `BatchRun` lifecycle, `Watermark` read/advance, `DataQualityResult` & `RejectQuarantine` writers. |
| `extract.py` | Chunked extractors (`FULL_HASH`, `COMPOSITE_TS_PK`, `MONOTONIC_PK`) using deterministic `ORDER BY` + SHA-256 `RowHash` computation. |
| `stage.py` | `stg.*` BatchID-scoped chunked `fast_executemany` append (never `TRUNCATE`; failed batches kept indefinitely, succeeded batches purged after 7 days via separate purge command). |
| `dq.py` | Pre-load staging DQ rules (nulls, duplicates, ranges, math, core disappearance detection). |
| `dimensions.py` | Staged `UPDATE` + `INSERT` loaders for SCD1, SCD2, Hybrid SCD1+2, and inferred late-arriving stub hydration. |
| `facts.py` | Historical event-date SCD2 key resolution + staged `UPDATE` + `INSERT` fact loaders (no unprotected `MERGE`). |
| `reconcile.py` | Source-vs-DW row-count and monetary/quantity reconciliation against the 4 source `vw_*Reconciliation` views. |
| `runner.py` | Dependency-ordered CLI entrypoint supporting `--pipeline`, `--dry-run`, `--full-reload`, and `--retry-of <BatchID>` (retries always create a new `BatchID`). |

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

- **Transaction scope:**
  - `ctl.BatchRun` start/finish updates commit immediately in `DE_FOOD_CONTROL` so crashes remain visible.
  - Each `stg.*` table loads in chunked committed `BatchID`-scoped appends (`10K–25K` rows, never `TRUNCATE`). Failed batches are retained indefinitely; succeeded batches become eligible for `BatchID`-scoped purge after 7 days via a separate purge command.
  - Each `dw.Dim*` executes its staged `UPDATE` + `INSERT` steps in **one explicit transaction per dimension**.
  - Each `dw.Fact*` executes its staged `UPDATE` + `INSERT` in bounded chunks (`10K–25K` rows/txn) to keep SQL Server's 5 GB memory pool and transaction logs comfortable.
  - `ctl.Watermark` advances **only after** `reconcile.py` returns zero critical errors.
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
