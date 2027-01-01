# ADR-006: Opt-In Source Snapshot Isolation

- **Status:** Implemented as Opt-In (Default `false`) — **Pending Owner/DBA Approval to Enable**
- **Date:** 2027-01-01
- **Context:** Under default `READ COMMITTED` (`rcsi=0, snap=OFF`), concurrent OLTP writes committed between extraction queries or before end-of-batch reconciliation cause false reconciliation failures (`RECON_FACT_SALES_CNT/NET/TAX/TOT`), rolling back DW publication and wasting retries. Uncommitted writes also block extraction on `X` locks and can raise SQL Server Msg 1222.

## Decision
Implement source `SNAPSHOT` isolation behind a configuration flag `use_source_snapshot_isolation` (default `false` in `config.py` and `pipeline.json`):
- When `true`, `EtlOrchestrator.run_pipeline()` opens one source connection with `autocommit=True` (avoiding implicit `READ COMMITTED` from `verify_database_gate()` and SQL Server Msg 3951), executes `SET TRANSACTION ISOLATION LEVEL SNAPSHOT;`, switches to `autocommit=False`, spans all 10 extraction targets and all 19 reconciliation checks, and commits/closes immediately after `dw_pub_conn.commit()` (never held across control finalisation or retries).
- The ETL never runs `ALTER DATABASE` itself; enabling `ALLOW_SNAPSHOT_ISOLATION ON` on any persistent source DB is a separate DBA-approved action.

## Evidence (Phase 11 Disposable `BENCH_TEST`)
- Mid-extract header+line commit with flag `false`: failed reconciliation (`BatchID=523`).
- Mid-extract header+line commit with flag `true`: succeeded (`19/19` recon pass), captured cleanly next run.
- Failure-injection tests (`run_phase11_snapshot_failure_tests.py` — extraction failure, fact-load failure, reconciliation failure): **`3/3` passed live on disposable `DE_FOOD_SOURCE_BENCH_TEST`** (verified via corrected `sys.dm_tran_active_snapshot_database_transactions` joined to `sys.dm_exec_sessions` filtering `es.database_id = DB_ID('DE_FOOD_SOURCE_BENCH_TEST') AND s.is_snapshot = 1`): snapshot connections closed, `0` leaked snapshot transactions, DW rolled back, watermarks preserved, `0/10` duplicates across all 5 facts and 5 dimensions, business checksums equal baseline excluding `LastSeenBatchID`, and subsequent recovery runs succeeded.
- *Boundary note:* `TEST` validation does **not** constitute production approval; enabling `ALLOW_SNAPSHOT_ISOLATION ON` and `use_source_snapshot_isolation: true` on persistent source databases still requires explicit owner/DBA approval (`D-01`).

## Trade-Offs
- **Pros:** Zero reader-writer blocking; eliminates false reconciliation failures from concurrent OLTP writes without relaxing reconciliation checks.
- **Cons:** Adds 14-byte row-version pointer and `tempdb` version-store usage for the lifetime of the snapshot transaction (`~3.5s` at 1x, `~23s` at 10x). Monitor `sys.dm_tran_version_store_space_usage`.
