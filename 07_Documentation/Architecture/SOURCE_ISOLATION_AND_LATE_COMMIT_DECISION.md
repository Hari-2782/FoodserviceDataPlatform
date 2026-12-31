# Source Isolation & Late-Commit Capture — Architecture Decision Record

**Status:** Proposed (Awaiting Approval — No Source or ETL Semantics Changed)  
**Scope:** `DE_FOOD_SOURCE_DEV` / future production `DE_FOOD_SOURCE` extraction consistency and late-commit capture  
**Evidence Basis:** Phase 11 1x/10x benchmarks (`06_Tests/Benchmarks/run_phase11_benchmarks.py`) and follow-up concurrency experiments (`06_Tests/Benchmarks/run_phase11_concurrency_followup.py`) on disposable `DE_FOOD_SOURCE_BENCH_TEST`.

---

## 1. Problem Statement & Empirical Findings

Phase 11 testing established two **distinct** concurrency problems that must be addressed separately:

1. **Cross-Query & Extract-to-Reconcile Consistency (Solved by `SNAPSHOT`):**
   - Under default `READ COMMITTED` (`RCSI = 0, SNAPSHOT = OFF`), a committed OLTP write occurring **between extraction queries** (Exp A0) or **after extraction and before reconciliation** (Exp A) caused false reconciliation failures (`RECON_FACT_SALES_CNT/NET/TAX/TOT`), rolling back the DW publication and forcing a retry.
   - Under `RCSI = 0, SNAPSHOT = OFF`, uncommitted OLTP writes **block** ETL extraction queries on `X` locks (measured `1,881–2,192 ms` wait for a `2,000 ms` writer hold) and fail with SQL Server **Msg 1222** if held longer than `LOCK_TIMEOUT`.
   - Wrapping extraction + reconciliation in a single `SNAPSHOT` transaction on the source database eliminated both blocking and false reconciliation failures: a concurrent header/line commit injected **between extraction queries** (after `stg.SalesOrderLine`, before remaining targets) passed `19/19` reconciliation checks in the snapshot batch and was captured cleanly (`+1` `FactSales` row) on the next run.

2. **Late-Commit Capture Beyond `LookbackSeconds` (NOT Solved by `SNAPSHOT`):**
   - `COMPOSITE_TS_PK` watermarks use `ModifiedAtUtc` with `LookbackSeconds = 300`.
   - An in-flight transaction committing after the watermark read with `ModifiedAtUtc` **inside** 300s (`-60s`) was recovered automatically on the next run.
   - An in-flight transaction committing after the watermark read with `ModifiedAtUtc` **beyond** 300s (`-600s`) was **missed** by subsequent incremental runs:
     - If it altered a reconciled count or monetary total (late `INSERT`), reconciliation detected the mismatch and blocked publication until `--full-reload` recovered it.
     - If it altered **only a non-reconciled column** (late `UPDATE` flipping `sales.SalesOrder.OrderStatus` `'Confirmed'` → `'Picking'` on a 3-line order), subsequent incremental runs **succeeded with `19/19` reconciliation checks passing**, leaving **silent drift** in `dw.FactSales.OrderStatus` across multiple runs until `--full-reload` detected the changed `RowHash` and updated all 3 rows.

---

## 2. Decision Area 1 — Source Snapshot Isolation

### Proposed Mechanism
Enable `ALLOW_SNAPSHOT_ISOLATION ON` on the source database and execute `extract_and_stage_all()` + `reconcile_batch()` on a single source connection inside one `SNAPSHOT` transaction.

### Operational Characteristics & Risks

| Factor | Observed / Expected Behaviour | Mitigation |
|---|---|---|
| **`tempdb` version store** | SQL Server appends a 14-byte row-version pointer to modified/deleted rows in source tables and stores prior row versions in `tempdb` for the lifetime of the oldest active snapshot transaction. At 1x–10x batch volumes (`3.8s–23.8s`), overhead is minimal; under sustained high OLTP update rates or stalled ETL batches, `tempdb` version store can grow rapidly. | Monitor `sys.dm_tran_version_store_space_usage` and `tempdb` free space; configure `tempdb` autogrowth and multiple data files if OLTP write throughput scales. |
| **Source transaction duration** | The source `SNAPSHOT` transaction stays open from the first extraction query until `reconcile_batch()` finishes (~`3.5s` at 1x, ~`23s` at 10x). It holds **no** `S` locks on user rows, so OLTP writers are never blocked, but long-running batches pin version-store cleanup. | Never hold the `SNAPSHOT` transaction across retries, sleeps, or control finalisation; enforce a strict batch/command timeout so a hung ETL process cannot pin `tempdb` version cleanup indefinitely. |
| **ODBC / `pyodbc` activation (Msg 3951)** | Running `verify_database_gate()` (`SELECT DB_NAME()`) on an `autocommit=False` connection starts an implicit `READ COMMITTED` transaction, causing `SET TRANSACTION ISOLATION LEVEL SNAPSHOT` to fail with **Msg 3951**. | Execute `verify_database_gate()` and `SET TRANSACTION ISOLATION LEVEL SNAPSHOT` while `autocommit=True`, then switch to `autocommit=False` before the first extraction query. |
| **RCSI on `DE_FOOD_DW` (separate)** | `DE_FOOD_DW` currently has `RCSI = 0`, blocking BI readers during atomic publication (`1.51s` at 1x, `6.01s` at 10x for `DimProduct`). | Keep `RCSI = 0` for off-peak nightly loads, or enable `READ_COMMITTED_SNAPSHOT ON` on `DE_FOOD_DW` independently if daytime BI queries run concurrently. |

---

## 3. Decision Area 2 — Late-Commit Capture Options

Because `SNAPSHOT` only guarantees point-in-time read consistency within a batch and does **not** prevent a transaction that began before the snapshot from committing afterward with an older `ModifiedAtUtc`, late-commit capture requires a separate design decision:

| Option | Eliminates Late-Commit Misses? | Eliminates Silent Non-Reconciled Drift? | Source DB Impact | Operational Complexity |
|---|---|---|---|---|
| **1. SQL Server Change Tracking (`CHANGETABLE`)** | **Yes** — tracks by commit-ordered version (`CHANGE_TRACKING_CURRENT_VERSION()`), immune to wall-clock skew and long open transactions. | **Yes** — every committed `INSERT`/`UPDATE`/`DELETE` produces a versioned PK entry regardless of which column changed. | `ALTER DATABASE ... SET CHANGE_TRACKING = ON` + `ALTER TABLE ... ENABLE CHANGE_TRACKING` on tracked tables (no schema column changes; lightweight internal side tables). | **Medium** — store `LastSyncVersion BIGINT` in `ctl.Watermark`, handle retention expiry (`CHANGE_TRACKING_MIN_VALID_VERSION()`) via automatic/operator `--full-reload`, join `CHANGETABLE(CHANGES ...)` to source tables. No SQL Server Agent required. |
| **2. Change Data Capture (CDC)** | **Yes** — log-reader based, commit-ordered LSNs. | **Yes** — captures full before/after images. | Requires SQL Server Agent capture job, CDC schema/tables, and log-truncation coupling (`log_reuse_wait_desc = REPLICATION`). | **High** — heavier than needed unless full intra-batch OLTP mutation history is required. |
| **3. `rowversion` + `MIN_ACTIVE_ROWVERSION()`** | **Yes** — capping upper bound at `MIN_ACTIVE_ROWVERSION() - 1` guarantees no uncommitted older version can appear later. | **Yes** — every row update bumps `rowversion` automatically. | Requires adding a `rowversion` column (and index) to every tracked OLTP source table. | **Medium** — invasive on source table DDL; also requires careful handling of hard deletes. |
| **4. Retain `COMPOSITE_TS_PK` + `LookbackSeconds` + Scheduled `--full-reload`** | **Partial** — recovers late commits inside `LookbackSeconds` (`300s`); late commits beyond `300s` rely on reconciliation (counts/totals) or `--full-reload` (all columns). | **Delayed** — silent drift on non-reconciled columns persists until the next scheduled `--full-reload`. | **Zero** source DDL or feature changes. | **Low** — relies on existing `--full-reload` capability (~`24s` at 10x volume). |

---

## 4. Recommended Phased Decision

1. **Approve `SNAPSHOT` isolation on the source extraction connection first** (with `ALLOW_SNAPSHOT_ISOLATION ON` on the source DB and `tempdb` version-store monitoring). This immediately removes reader-writer blocking and eliminates false reconciliation failures from concurrent OLTP writes, unblocking scheduled execution.
2. **Choose late-commit strategy based on OLTP transaction profile:**
   - **Preferred for production SLAs (zero silent drift, no dependency on transaction length):** Implement **SQL Server Change Tracking** (`CHANGETABLE`) on the mutable header/line source tables in a dedicated follow-up phase, keeping `SNAPSHOT` isolation for consistent extraction + reconciliation.
   - **Acceptable interim control (if OLTP transactions are strictly < 300s and zero source DDL/settings changes beyond `ALLOW_SNAPSHOT_ISOLATION` are preferred):** Pair `SNAPSHOT` isolation + `300s` lookback with a scheduled periodic (e.g., nightly or weekly) `--full-reload` to bound any silent drift window.
