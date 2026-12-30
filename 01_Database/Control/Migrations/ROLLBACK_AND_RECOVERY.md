# `DE_FOOD_CONTROL` Foundation — Rollback & Recovery Guide

- **Target database:** `DE_FOOD_CONTROL` ONLY
- **Deployment script:** [000_control_foundation_deploy.sql](000_control_foundation_deploy.sql)
- **Verification script:** [verify_control_schema.sql](verify_control_schema.sql)
- **Recovery model:** `FULL` *(do not alter)*

---

## 1. Existing Backup Chain & Pre-Deployment Backup

- **Existing backup (DO NOT overwrite or delete):** `E:\SQL_NATIVE_BACKUPS\DE_FOOD_CONTROL_FULL.bak` (`5.08 MB`, `2026-12-30 20:36:57`, `backup_set_id = 3`) was taken with **`COPY_ONLY`**. It is valid for standalone disaster recovery, **but it does NOT start a differential or transaction-log backup chain**.
- **Required pre-deployment baseline:** Take a **non-copy-only `FULL` backup** to a **new** file before deploying `ctl.*`. This starts the real differential/log-backup chain for `DE_FOOD_CONTROL`:

```sql
BACKUP DATABASE [DE_FOOD_CONTROL]
TO DISK = N'E:\SQL_NATIVE_BACKUPS\DE_FOOD_CONTROL_PRE_CTL_FULL.bak'
WITH CHECKSUM, NOFORMAT, NOINIT,
     NAME = N'DE_FOOD_CONTROL_PRE_CTL_FULL',
     DESCRIPTION = N'Non-copy-only FULL backup starting log chain prior to ctl foundation deployment';

RESTORE VERIFYONLY
FROM DISK = N'E:\SQL_NATIVE_BACKUPS\DE_FOOD_CONTROL_PRE_CTL_FULL.bak'
WITH CHECKSUM;
```

## 2. Deployment & Re-Run Behavior

- Deployment is **strictly non-destructive** (`IF SCHEMA_ID IS NULL`, `IF OBJECT_ID IS NULL`, `IF NOT EXISTS`, `CREATE OR ALTER PROCEDURE`).
- Safety gates block execution if `ExpectedDatabase` is missing, differs from `DB_NAME()`, or is anything other than `DE_FOOD_CONTROL` (errors `50001`–`50004`).
- `:on error exit` stops on first error; `:r` include paths are double-quoted so paths with spaces are safe.
- Because `GO`-separated batches are **not** single-transaction atomic, on a partial failure:
  1. Preserve the exact SQL error output.
  2. Fix the root cause.
  3. Re-run `000_control_foundation_deploy.sql` — compatible already-created objects are preserved and `verify_control_schema.sql` validates final parity (`THROW 50050` on drift).

## 3. Cautious Restore & Rollback Procedures

> **Never overwrite existing `.bak` files or touch unrelated databases (`DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, or `E:\SQL_RECOVERY_2026_12_30\`).**

### Step 1 — Always Verify Recovery on an Alternate Database First
```sql
RESTORE DATABASE [DE_FOOD_CONTROL_RESTORE_TEST]
FROM DISK = N'E:\SQL_NATIVE_BACKUPS\DE_FOOD_CONTROL_PRE_CTL_FULL.bak'
WITH CHECKSUM,
     MOVE N'DE_FOOD_CONTROL_Data' TO N'D:\SQLData\DE_FOOD_CONTROL_RESTORE_TEST.mdf',
     MOVE N'DE_FOOD_CONTROL_Log'  TO N'D:\SQLLogs\DE_FOOD_CONTROL_RESTORE_TEST.ldf',
     RECOVERY;
```
Confirm logical file names via `RESTORE FILELISTONLY` before running. Run `DBCC CHECKDB ([DE_FOOD_CONTROL_RESTORE_TEST])` to validate integrity.

### Step 2A — Empty First-Time Foundation Rollback (Before Any ETL Runs)
Only if rollback of `DE_FOOD_CONTROL` itself is explicitly approved and no `ctl.*` audit rows exist:
1. Ensure no ETL jobs or active sessions are connected (`SELECT session_id FROM sys.dm_exec_sessions WHERE database_id = DB_ID(N'DE_FOOD_CONTROL');`).
2. Take a final `TAIL-LOG` backup if any unexpected activity occurred.
3. Put only `DE_FOOD_CONTROL` into `SINGLE_USER WITH ROLLBACK IMMEDIATE`, restore from `DE_FOOD_CONTROL_PRE_CTL_FULL.bak` with `WITH CHECKSUM, RECOVERY`, and immediately return to `MULTI_USER`.

### Step 2B — Rollback After ETL History Exists
Do **not** drop or overwrite `ctl.*` tables containing `BatchRun`, `Watermark`, or `RejectQuarantine` audit history. Take a `LOG` / `TAIL-LOG` backup, restore to an alternate recovery database to preserve/export audit data, and use **forward-fix additive migrations** on `DE_FOOD_CONTROL`.

## 4. `FULL` Recovery Log-Backup Strategy

Once `DE_FOOD_CONTROL_PRE_CTL_FULL.bak` establishes the backup chain, run routine `BACKUP LOG [DE_FOOD_CONTROL]` backups after major ETL cycles (or via SQL Server Agent) to keep `log_reuse_wait_desc = NOTHING` and prevent unbounded `.ldf` growth.

## 5. Guarantee Boundaries (Database-Enforced vs Procedure/App-Enforced)

- **Watermark integrity:**
  - *Database-enforced:* non-blank source identifiers, valid strategy/column pairing, `FK_Watermark_Pipeline`, `FK_Watermark_LastReconciledBatch`, and `CK_Watermark_ReconciledBatchRequired` (prevents recording watermark values with `LastReconciledBatchID IS NULL`).
  - *Procedure-enforced (`ctl.usp_AdvanceWatermark`):* `BatchRun.Status = 'Succeeded'`, matching `PipelineID`, zero failed `Error`/`Critical` `DataQualityResult` rows, `UPDLOCK/HOLDLOCK` concurrency protection, and monotonic non-regression.
- **BatchRun lifecycle & retries:**
  - *Database-enforced:* status/timestamp pairing, non-negative counts, non-blank DB names, no self-retry (`RetryOfBatchID <> BatchID`), same-pipeline retry (composite FK `(RetryOfBatchID, PipelineID)`), `TriggerSource = 'Retry'` requires `RetryOfBatchID`, and `StagingRetainedUntilUtc` retention rules (`NOT NULL` & `>= EndedAtUtc` on `Succeeded`; `NULL` on `Running`/`Failed`/`Cancelled`).
  - *Procedure / permission-enforced:* blocking edits to terminal rows (`Succeeded`/`Failed`/`Cancelled` → `Running`).
- **RejectQuarantine payload preservation:**
  - `PayloadFormat = 'Json'` stores valid JSON inline in `PayloadJson` (`ISJSON = 1`).
  - `PayloadFormat = 'RawText'` preserves malformed JSON, CSV, or corrupt strings verbatim in `RawPayload` without failing `ISJSON`.
  - `PayloadFormat = 'ExternalUri'` stores payloads exceeding the recommended `1 MB` inline threshold outside SQL Server (e.g., `03_Data/Archive/`) with a non-blank URI in `PayloadUri`.
  - Retrieval reads `COALESCE(PayloadJson, RawPayload, PayloadUri)` keyed by `PayloadFormat`.
