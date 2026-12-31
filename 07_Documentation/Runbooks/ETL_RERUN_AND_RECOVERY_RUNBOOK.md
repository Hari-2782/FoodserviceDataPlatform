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
3. **Explicitly abandon the stale batch and start a tracked retry (new `BatchID`):**
   ```powershell
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --abandon-stale --retry-of <StaleBatchID>
   ```
   - The stale batch is marked `Status = 'Failed'`, `ErrorCode = 54001`, `StagingRetainedUntilUtc = NULL` (its staging rows are retained for forensics).
   - A **new** `BatchID` is opened with `RetryOfBatchID = <StaleBatchID>` using the unchanged `ctl.Watermark` values.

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

Under default `READ COMMITTED`, if OLTP writes commit into `DE_FOOD_SOURCE_DEV` between the end of extraction and the end-of-batch reconciliation queries, reconciliation compares the batch's staged snapshot against live source totals and will safely fail the batch (holding watermarks) rather than advancing watermarks with uncaptured rows. Production scheduling remains **NOT READY** until either `READ_COMMITTED_SNAPSHOT` / `SNAPSHOT` extraction isolation or cutoff-scoped reconciliation is explicitly approved.
