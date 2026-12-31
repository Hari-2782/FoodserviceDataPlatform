# FoodserviceDataPlatform — ETL Rerun & Recovery Runbook

- **Scope:** Phase 8B / Phase 9 operational procedures for `run_etl.py` and `scheduled_etl_wrapper.ps1`
- **Authentication:** Windows Authentication only (`localhost\DEPROJECT_RE`)
- **Scheduling Readiness Status:** **NOT READY FOR PRODUCTION SCHEDULING** until the source-consistency policy for concurrent OLTP writes during extraction/reconciliation is approved (see Section 7).

---

## 1. Exit Codes Reference

| Exit Code | Meaning | Watermarks Advanced? | Operator Action |
|---:|---|---|---|
| `0` | Success (or `--dry-run` / `--purge-staging` succeeded) | Yes (normal run) | None. |
| `1` | Unexpected Python/runtime failure | No | Inspect `08_Logs/etl_<env>_YYYYMMDD.jsonl` and `ctl.BatchRun.ErrorMessage`; fix root cause, then rerun with `--retry-of <BatchID>`. |
| `2` | Configuration or CLI argument error | No | Fix CLI flags or `pipeline.json`. |
| `3` | Safety gate abort (`DB_NAME()` mismatch, blocked DB, prod write blocked) | No | Verify `--env` and target database identity. |
| `4` | Data quality or source-to-DW reconciliation failure (`DataQualityError`) | **No (held)** | Inspect `ctl.DataQualityResult` and `ctl.RejectQuarantine` for the failed `BatchID`. |
| `5` | Concurrency lock busy (`sp_getapplock`) or stale `Running` batch detected | No | See Sections 2 and 4 below. **Never auto-abandoned by scheduler.** |
| `124` | Wrapper timeout exceeded (child process killed) | No | Inspect for orphaned `Running` batch; follow Section 4. |

---

## 2. Overlapping Runs

- **Protection Layers:**
  1. Task Scheduler setting `MultipleInstances = IgnoreNew` skips overlapping scheduled launches.
  2. SQL Server `sp_getapplock` (`@LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0`) rejects any concurrent manual or scheduled run immediately with exit code **`5`** (`ConcurrencyLockError`).
- **Action:** No cleanup required. Confirm the active batch completes cleanly via `etl_health_report.py --env <env>`.

---

## 3. Missed Runs (Machine Offline / Maintenance Window)

- Task Scheduler setting `StartWhenAvailable = $true` launches the missed run when the host returns online.
- Because `ctl.Watermark` persists the last reconciled `(ModifiedAtUtc, PK)` / `InventoryTransactionID` atomically on commit, the next normal run automatically extracts the entire missed window with zero data loss and zero duplicates.

---

## 4. Killed Process, Timeout (`124`), or Stale `Running` Batch (`5`)

The scheduled wrapper **NEVER** passes `--abandon-stale`. An orphaned `Running` batch requires explicit operator verification before recovery:

1. **Confirm no live ETL Python process is running** (`Get-Process python*` or `sys.dm_exec_sessions` on `DE_FOOD_CONTROL[_TEST]`).
2. **Inspect the stale batch and health report:**
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env test --format text
   ```
3. **Explicitly abandon the stale batch and run a clean recovery batch (new `BatchID`):**
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --abandon-stale
   ```
   - The stale batch is marked `Status = 'Failed'`, `ErrorCode = 54001`, `StagingRetainedUntilUtc = NULL` (its staging rows are retained for forensics).
   - A **new** `BatchID` is opened using the unchanged `ctl.Watermark` values.
   - *(Use `--retry-of <BatchID>` specifically when retrying a batch that is already in `Status IN ('Failed', 'Cancelled')`.)*

### Recoverable State: "DW Published, Control Finalisation Pending"

Because atomic warehouse publication commits `DE_FOOD_DW[_TEST]` immediately before `BatchLifecycleManager.finalise_batch_atomically()` commits `DE_FOOD_CONTROL[_TEST]`, a hard process kill (`SIGKILL` / `TerminateProcess` / host power loss) in that narrow millisecond window produces a **recoverable state** (requiring no Control schema changes):

- **Observed state:** `dw.Dim*` and `dw.Fact*` already contain the committed, reconciled batch rows, while `ctl.BatchRun.Status = 'Running'` (or `'Failed'` on an application exception) and `ctl.Watermark` has **not** advanced (`0/14` updated).
- **Next normal run behavior:** If the orphaned batch is still `Running`, the next normal run (or scheduled wrapper) refuses to start with exit code **`5`** (`ConcurrencyLockError`) and never auto-abandons it.
- **Recovery procedure:** Confirm no live ETL process exists, then run `run_etl.py --env <env> --abandon-stale`. The orphaned batch is marked `Failed (54001)`, and the new batch re-extracts from the unchanged watermarks, verifies idempotently with **`0` duplicate dimension/fact rows** (`0` unnecessary inserts/updates), passes all 19 reconciliation checks, and advances all **14/14** watermarks cleanly.

---

## 5. DQ, Core Disappearance, or Reconciliation Failure (`4`)

1. Query `ctl.DataQualityResult WHERE BatchID = <FailedBatchID> AND Passed = 0` and `ctl.RejectQuarantine WHERE BatchID = <FailedBatchID>`.
2. If failure was a transient source discrepancy (e.g., concurrent OLTP write during extraction) or resolved upstream issue, execute a clean retry with a new `BatchID`:
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --retry-of <FailedBatchID>
   ```
3. If `CoreDisappearance > 5%` triggered, verify whether upstream extraction was truncated or core records were unexpectedly removed before retrying. Dimension rows are **never** auto-deleted.

---

## 6. Controlled 7-Day Staging Purge (Standalone Only)

Purge never runs implicitly during ETL loads and only deletes `BatchID`-scoped staging rows for `Status = 'Succeeded'` batches whose `StagingRetainedUntilUtc <= SYSUTCDATETIME()`. Failed and Running batches are never purged.

1. **Dry-run first (lists candidate `BatchID`s and row counts, deletes 0 rows):**
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --purge-staging --dry-run
   ```
2. **Execute purge:**
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --purge-staging
   ```

---

## 7. Scheduling Readiness Gate (Source Consistency)

Under default `READ COMMITTED`, if OLTP writes commit into `DE_FOOD_SOURCE_DEV` between the end of extraction and the end-of-batch reconciliation queries, reconciliation compares the batch's staged snapshot against live source totals and will safely roll back the atomic DW publication transaction and fail the batch (holding watermarks) rather than publishing inconsistent data. Production scheduling remains **NOT READY** until either `READ_COMMITTED_SNAPSHOT` / `SNAPSHOT` extraction isolation or cutoff-scoped reconciliation is explicitly approved.

---

## 8. Known Limitation — `-1` (Unknown) Surrogate Keys on Unre-Extracted Historical Facts

- All four mutable fact loaders (`FactPurchase`, `FactPurchaseReceipt`, `FactSales`, `FactDelivery`) detect changed dimension surrogate keys in their `UPDATE` predicates (`OR f.<Dim>Key <> r.<Dim>Key`), so any fact row that is **re-extracted** after a missing dimension arrives automatically self-heals from `-1` to the valid positive surrogate key.
- **Limitation:** If a historical fact row landed with `-1` (Unknown) and its source transaction row is **never modified or re-extracted** in subsequent incremental batches, it will remain `-1` in `dw.Fact*` until either a `--full-reload` or a future standalone `-1` key backfill utility is executed.
