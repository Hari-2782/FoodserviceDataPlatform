# `DE_FOOD_DW` Foundation — Rollback & Recovery Guide

- **Target database:** `DE_FOOD_DW` ONLY
- **Deployment script:** [000_warehouse_foundation_deploy.sql](000_warehouse_foundation_deploy.sql)
- **Verification script:** [verify_warehouse_schema.sql](verify_warehouse_schema.sql)
- **Recovery model:** `FULL` *(do not alter)*
- **Deferred object:** `dw.FactInventoryDailySnapshot` (documented in `DIMENSIONAL_MODEL.md`; not created in Phase 4.2C).

---

## 1. Existing Backup Chain & Pre-Deployment Backup

- **Existing backup (DO NOT overwrite or delete):** `E:\SQL_NATIVE_BACKUPS\DE_FOOD_DW_FULL.bak` (`5.08 MB`, `2026-12-30 20:37:32`, `backup_set_id = 4`) is **`COPY_ONLY`**. It does **not** establish a differential or log-backup chain.
- **Required pre-deployment baseline:** Take a **non-copy-only `FULL` backup** to a new file before deploying `stg`/`dw`/`mart`:

```sql
BACKUP DATABASE [DE_FOOD_DW]
TO DISK = N'E:\SQL_NATIVE_BACKUPS\DE_FOOD_DW_PRE_DW_FULL.bak'
WITH CHECKSUM, NOFORMAT, NOINIT,
     NAME = N'DE_FOOD_DW_PRE_DW_FULL',
     DESCRIPTION = N'Non-copy-only FULL backup starting log chain prior to DW foundation deployment';

RESTORE VERIFYONLY
FROM DISK = N'E:\SQL_NATIVE_BACKUPS\DE_FOOD_DW_PRE_DW_FULL.bak'
WITH CHECKSUM;
```

## 2. Non-Atomic SQLCMD Deployment & Recovery

- `000_warehouse_foundation_deploy.sql` uses `:on error exit` and idempotent `IF ... IS NULL` / `IF NOT EXISTS` guards.
- Because `GO`-separated batches are **not** single-transaction atomic, on partial failure:
  1. Preserve the exact SQL error output.
  2. Fix the root cause.
  3. Rerun `000_warehouse_foundation_deploy.sql` — compatible already-created objects and seeded sentinel rows are preserved safely.
  4. `verify_warehouse_schema.sql` validates final parity (`THROW 50050` on drift).

## 3. Cautious Restore Procedure

Always verify recovery on an **alternate database** first (`DE_FOOD_DW_RESTORE_TEST`, using `RESTORE FILELISTONLY` + `MOVE` + `DBCC CHECKDB`). Never overwrite existing `.bak` files or touch `DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_CONTROL`, or `E:\SQL_RECOVERY_2026_12_30\`.

## 4. Operational Notes
- **Staging retention (`stg.*`):** No FKs; every table carries `BatchID`. Failed batches stay retained indefinitely; succeeded batches are purged after 7 days by `BatchID` (`DELETE WHERE BatchID IN (...)`).
- **Timezone cutover:** Raw UTC `DATETIME2(3)` timestamps are stored as sourced; future daily snapshots (`FactInventoryDailySnapshot`) will cut over on `Asia/Colombo` (UTC+05:30) business days.
- **Sentinels:** `dw.DimDate` uses `19000101` (`Unknown`) and `99991231` (`Not Applicable`); all 5 `IDENTITY` dimensions use `-1` (`Unknown`) and `-2` (`Not Applicable`), with positive identity keys starting at `1`.
- **Dimension disappearance:** Source keys missing from `core.*` full extracts are quarantined in `DE_FOOD_CONTROL.ctl.RejectQuarantine` (`CoreDisappearance`); never auto-deleted from `dw.Dim*`.
