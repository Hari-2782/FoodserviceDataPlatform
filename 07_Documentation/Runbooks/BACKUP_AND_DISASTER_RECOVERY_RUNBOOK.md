# Backup, Restore & Disaster Recovery Runbook

> **Execution Status:** Procedure documented. **Do not execute production backups/restores, recovery-model changes, or service restarts without explicit DBA + owner approval.**

- **Instance:** `localhost\DEPROJECT_RE` (Windows Authentication only)
- **Approved Backup Directory:** `C:\SQL_NATIVE_BACKUPS` *(never use removable `E:` or historically faulty `D:`)*
- **Target Databases:** `DE_FOOD_DW` (`FULL`), `DE_FOOD_CONTROL` (`FULL`), `DE_FOOD_SOURCE_DEV` (`FULL`)

---

## 1. Recovery Objectives & Policy (Proposed — Pending Owner/DBA Sign-Off)

| Metric | Target (Proposed) | Notes |
|---|---|---|
| **RPO (Recovery Point Objective)** | ≤ 1 hour (with scheduled log backups on `FULL` DBs) / ≤ 24 hours (daily `FULL`) | Requires active SQL Server log-backup schedule before production load |
| **RTO (Recovery Time Objective)** | ≤ 2 hours | Restore + `DBCC CHECKDB` + `--full-reload` consistency check |
| **Backup Retention** | 30 days daily `FULL`, 7 days log backups | Keep pre-migration backups until post-deployment closure |
| **Verification Cadence** | `RESTORE VERIFYONLY` on every backup; scratch-restore + `DBCC CHECKDB` quarterly | Record size, duration, checksum status, and `DBCC` output |

---

## 2. Backup Verification Procedure (Authorized Execution Only)

For each database (`DE_FOOD_DW`, `DE_FOOD_CONTROL`, `DE_FOOD_SOURCE_DEV`):
1. Execute non-copy-only `BACKUP DATABASE [<DB>] TO DISK = N'C:\SQL_NATIVE_BACKUPS\<DB>_<TAG>.bak' WITH CHECKSUM, COMPRESSION, STATS = 10;`
2. Run `RESTORE VERIFYONLY FROM DISK = N'C:\SQL_NATIVE_BACKUPS\<DB>_<TAG>.bak' WITH CHECKSUM;`
3. Restore to a scratch database name (`<DB>_RESTORE_CHECK`) using `WITH MOVE` to unique filenames under `C:\SQLServerData\`, run `DBCC CHECKDB ([<DB>_RESTORE_CHECK]) WITH NO_INFOMSGS;`, capture result (`0` errors), and drop the scratch database.

---

## 3. Coordinated `DW` + `CONTROL` Recovery

`DE_FOOD_DW` and `DE_FOOD_CONTROL` are coupled by `BatchID` and `ctl.Watermark`:
- **Never restore only one database** after a committed ETL load without reconciling the other.
- For `FULL`-recovery databases, take a **tail-log backup** before restoring over a live database.
- **After restoring `DE_FOOD_CONTROL`:** Execute one `--full-reload` run to re-establish warehouse/watermark consistency.
- **After partial publication ("DW published, control finalisation pending"):** Follow `ETL_RERUN_AND_RECOVERY_RUNBOOK.md` §4 (`--abandon-stale`, operator-initiated only).
- **After SQL Server interruption:** Confirm no active ETL process, check `ctl.BatchRun WHERE Status = 'Running'`, check `sys.dm_db_log_space_usage`, and run `etl_health_report.py --env <env>`.
