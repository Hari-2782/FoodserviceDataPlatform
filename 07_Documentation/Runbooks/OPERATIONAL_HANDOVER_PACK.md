# Operational Handover Pack — FoodserviceDataPlatform

## 1. System Summary
- **Platform:** SQL Server 2025 Developer (`localhost\DEPROJECT_RE`, Windows Auth only) + Python 3.12 ETL (`C:\DataEngineering\FoodserviceDataPlatform`).
- **Databases:** `DE_FOOD_SOURCE_DEV` (read-only ETL source) → `DE_FOOD_DW` (`stg`, `dw`, `mart`) + `DE_FOOD_CONTROL` (`ctl`).
- **Key guarantees:** Single-transaction atomic DW publication (`19/19` recon checks), atomic control finalisation (`14` watermarks), single-flight `sp_getapplock`, structured JSONL logging with secret redaction, opt-in source `SNAPSHOT` isolation (`false` default).

## 2. Daily Operational Checks
1. Inspect `08_Logs/scheduler_status_<env>.json` (both `Incremental` and `NightlyFullReload` exit code `0`).
2. Run `.\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env <env> --format text`.
3. Check SQL Server free disk space (`C:`) and `sys.dm_db_log_space_usage` on `FULL`-recovery databases.
4. Confirm zero stale `Running` batches and `UnknownOTIFPct` within thresholds (`<= 20%` healthy, `> 30%` critical).

## 3. Monitoring Thresholds & Exit Codes
| Check | Warning (1) | Critical (2) |
|---|---|---|
| Stale `Running` batch | — | `> 60 min` |
| Consecutive failed batches | `1` latest failed | `>= 2` |
| Watermark lag | `> 26h` | `> 48h` |
| `UnknownOTIFPct` | `> 20%` | `> 30%` |

## 4. Escalation & Ownership Roster *(To Be Completed Before Production Cutover)*
| Role | Owner | Responsibility |
|---|---|---|
| Service Owner | *TBD* | Accountable owner, policy decisions (`D-01`–`D-09`) |
| DBA | *TBD* | Backups, restores, `DBCC CHECKDB`, permissions, `ALLOW_SNAPSHOT_ISOLATION` |
| ETL Engineer | *TBD* | Pipeline fixes, runbooks, health monitoring, alerts |
| Change Approver | *TBD* | `APPROVE PRODUCTION` go/no-go |

## 5. Runbook Quick Links
- [Rerun & Recovery Runbook](ETL_RERUN_AND_RECOVERY_RUNBOOK.md)
- [Backup & Disaster Recovery Runbook](BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md)
- [Production Deployment Package](../../05_Deployment/Production/DEPLOYMENT_PACKAGE.md)
- [Phase 12 Decision Register](../Architecture/PHASE_12_DECISION_REGISTER.md)
