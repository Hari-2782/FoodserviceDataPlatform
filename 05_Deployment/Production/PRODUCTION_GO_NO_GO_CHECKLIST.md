# Production Go / No-Go & Backup Readiness Checklist

> **Current Verdict: NO-GO (`PRODUCTION READINESS BLOCKED`).**
> Do **not** execute Gate 1 (Migration `001`) or Gate 2 (initial ETL load) until every required item below is checked, evidenced, and signed off. Execution procedure: [DEPLOYMENT_PACKAGE.md](DEPLOYMENT_PACKAGE.md). Policy evaluations: [PRODUCTION_DECISION_SUMMARY.md](../../07_Documentation/Architecture/PRODUCTION_DECISION_SUMMARY.md).

---

## 1. Engineering & Release Candidate Baseline (Freshly Verified @ `76ab7c7`)

- [x] Active repository is `C:\DataEngineering\FoodserviceDataPlatform` (`D:` untouched).
- [x] Branch `feature/phase-8b-etl-framework`, commit `76ab7c794bf5787947ed8776e7f4e26cdb6ba71c`, `0` Git tags.
- [x] Offline unit suite passes (`97/97` passed freshly).
- [x] Live `TEST` integration suite passes freshly (`35/35 passed in 136.99s`; `TEST` DBs verified clean afterward).
- [x] `MANIFEST.sha256` matches `10/10` (`0` mismatches); Migration `001` = `1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`.
- [x] SQLCMD `:r` includes resolve `26/26` (`0` missing).
- [x] Python compilation passes `71/71` (`0` errors).
- [x] Tracked-file secret scan passes (`0` real secrets; `1` benign unit-test fixture).
- [x] External alerting disabled by default (`enabled: bool = False`).
- [x] Zero scheduled tasks registered (`FoodserviceDataPlatform*`).
- [x] `C:` free space verified (`238.09 GB`).

---

## 2. DBA Backup & Recovery Execution Checklist (`D-07` — CRITICAL, Not Yet Executed)

> **Verified historical baseline (DOES NOT prove current recoverability):** `backup_set_id = 21` (`DE_FOOD_CONTROL`, `7.09 MB`), `22` (`DE_FOOD_DW`, `8.09 MB`), `23` (`DE_FOOD_SOURCE_DEV`, `18.09 MB`), `FULL WITH CHECKSUM`, `2026-12-31 18:04`, `RESTORE VERIFYONLY` valid. (`DE_FOOD_SOURCE` last `FULL`: `2026-12-31 16:11:13`.)
> **Critical live gap:** **`0` transaction-log (`type='L'`) and `0` differential (`type='I'`) backups exist** for all four `FULL`-recovery databases; `DE_FOOD_SOURCE_DEV` log crept **`42.42% → 42.71% → 43.00%`** (`30.95 / 71.99 MB`) with no log truncation.

- [ ] **1. Full backup with checksum:** Take fresh non-copy-only `BACKUP DATABASE ... WITH CHECKSUM, COMPRESSION` for `DE_FOOD_CONTROL`, `DE_FOOD_DW`, and `DE_FOOD_SOURCE_DEV` into `C:\SQL_NATIVE_BACKUPS` (never `D:`/`E:`); record new `backup_set_id` values, timestamps, and sizes from `msdb.dbo.backupset`.
- [ ] **2. Differential backup strategy:** Decide and document whether nightly/mid-day `BACKUP DATABASE ... WITH DIFFERENTIAL, CHECKSUM` is required (recommended if DB sizes grow past quick daily `FULL` restore times; optional at current `< 20 MB` sizes).
- [ ] **3. Transaction-log backup cadence:** Configure automated `BACKUP LOG ... WITH CHECKSUM` on all `FULL`-recovery databases (e.g., every 15–60 min aligned to RPO) and verify a working `FULL → (DIFF) → LOG` chain in `msdb.dbo.backupset`.
- [ ] **4. Log truncation & growth monitoring:** Confirm `BACKUP LOG` actively truncates `DE_FOOD_SOURCE_DEV` (verify `used_pct` drops well below `43%` and `log_reuse_wait_desc = 'NOTHING'`), and configure threshold alerting for `sys.dm_db_log_space_usage`.
- [ ] **5. Off-host backup retention:** Define retention windows (e.g., 30 days `FULL`, 7 days `LOG`), replicate encrypted copies off-host away from the SQL host disk (`C:`), and verify access controls.
- [ ] **6. `RESTORE VERIFYONLY`:** Run `RESTORE VERIFYONLY ... WITH CHECKSUM` on every new `.bak` / `.trn` file and record `The backup set on file 1 is valid.`.
- [ ] **7. Scratch restore:** Restore each cutover backup to a uniquely named scratch DB (`<DB>_RESTORE_CHECK`) via `WITH MOVE` to `C:\SQLServerData\`, never overwriting live DBs.
- [ ] **8. `DBCC CHECKDB`:** Run `DBCC CHECKDB ([<DB>_RESTORE_CHECK]) WITH NO_INFOMSGS;` — require `0` allocation and `0` consistency errors; capture full output; verify object/row counts (`Pipeline=1`, `Watermark=14`, `DimDate=4020`, `SalesOrderLine=2607`); drop scratch DB after recording evidence.
- [ ] **9. Recovery-time measurement:** Record elapsed duration of backup, scratch restore (including log replay sequence `NORECOVERY` → `LOG` → `RECOVERY`), and `DBCC CHECKDB` against approved RTO; confirm coordinated `DE_FOOD_DW` + `DE_FOOD_CONTROL` rollback sets are retained.
- [ ] **10. Backup failure alerting:** Configure automated alerts on any missed/failed `FULL`, `DIFF`, or `LOG` backup job and any stale `backup_finish_date` exceeding RPO.

---

## 3. Policy & Operational Gates (All Currently OPEN)

- [ ] `D-01` — Source `SNAPSHOT` isolation decided (Owner + DBA).
- [ ] `D-02` — Physical hard-delete contract vs Change Tracking decided (Owner).
- [ ] `D-03` — Nightly `-FullReload` vs Change Tracking decided (Owner).
- [ ] `D-05` — Named operational roster populated in `OPERATIONAL_HANDOVER_PACK.md` (Owner).
- [ ] `D-06` — Cutover maintenance window & non-overlapping schedules approved (Owner + DBA).
- [ ] `D-07` — RPO/RTO, log-backup cadence, retention & off-host DR copy approved (DBA + Owner).
- [ ] `D-08` — Recovery & escalation ownership confirmed (Owner + DBA).
- [ ] `D-04` *(non-blocking for cutover; blocks alerting)* — External alert channel decided.
- [ ] `D-09` *(non-blocking)* — DW `RCSI = 0` confirmed or separate change scheduled.

---

## 4. Separate Production Execution Gates

- [ ] **Gate 1 — Migration `001` (`DE_FOOD_DW` only):** Explicit `APPROVE PRODUCTION` sign-off received → run `001_warehouse_factdelivery_shortqty_nullable.sql` → verify `ShortQuantity` is `DECIMAL(18,3) NULL` (`is_nullable = 1`) and `verify_warehouse_schema.sql` passes with `0` drift.
- [ ] **Gate 2 — Initial ETL Load (`DE_FOOD_DW` + `DE_FOOD_CONTROL`):** Read-only `--dry-run` exits `0` → **separate** explicit `APPROVE PRODUCTION` sign-off received → run `run_etl.py --env dev --allow-production-writes` → verify `Status='Succeeded'`, **`19/19 RECON_*` passed**, **`14/14` watermarks** advanced, `InvalidCancelledShortQty = 0`, `InvalidInFlightShortQty = 0`, `etl_health_report.py --env dev` exits `0`.
- [ ] **Gate 3 — External Alerting *(separate)*:** Credentials in env vars only → synthetic test alert verified → `ETL_ALERTS_ENABLED=true` approved.
- [ ] **Gate 4 — Dual Scheduling *(separate)*:** `FoodserviceDataPlatform_ETL_Incremental` and `FoodserviceDataPlatform_ETL_NightlyFullReload` registered with distinct non-overlapping triggers.
- [ ] **Gate 5 — Git Release *(separate)*:** Explicit authorization to push, merge to `main`, and tag `v1.0.0`.

---

## 5. Final Sign-Off Block *(Blank Until Authorized)*

| Role | Name | Decision (`GO` / `NO-GO`) | Scope / Gate | Date | Signature / Reference |
|---|---|---|---|---|---|
| Service / Business Owner | *TBD* | *PENDING* | `D-02`, `D-03`, `D-05`, `D-06` | *TBD* | *TBD* |
| SQL Server DBA | *TBD* | *PENDING* | `D-01`, `D-07`, `D-08`, `D-09`, Backup/DBCC | *TBD* | *TBD* |
| ETL Operations Engineer | *TBD* | *PENDING* | Runbooks, Dry-Run, Post-Load Checks | *TBD* | *TBD* |
| Change Approver | *TBD* | *PENDING* | Gate 1 (`APPROVE PRODUCTION`) | *TBD* | *TBD* |
| Change Approver | *TBD* | *PENDING* | Gate 2 (`APPROVE PRODUCTION`) | *TBD* | *TBD* |
