# Production Deployment Execution Plan — `DE_FOOD_DW` & `DE_FOOD_CONTROL`

> **STATUS: PREPARED FOR REVIEW — NOT EXECUTED.**
> Production deployment is **BLOCKED** pending closure of owner/DBA decisions (`D-01`–`D-09`), fresh scratch-restore `DBCC CHECKDB`, and **separate** explicit `APPROVE PRODUCTION` sign-offs for Migration `001` (Gate 1) and the initial ETL load (Gate 2).

---

## 1. Pre-Deployment Checklist

- [ ] Close owner/DBA policy decisions `D-01`–`D-09` in [PHASE_12_DECISION_REGISTER.md](../../07_Documentation/Architecture/PHASE_12_DECISION_REGISTER.md).
- [ ] Confirm repository root is `C:\DataEngineering\FoodserviceDataPlatform` (never `D:`), clean intended commit selected, and `MANIFEST.sha256` passes `10/10`.
- [ ] Take **fresh** non-copy-only `FULL WITH CHECKSUM` backups of `DE_FOOD_DW`, `DE_FOOD_CONTROL`, and `DE_FOOD_SOURCE_DEV` to `C:\SQL_NATIVE_BACKUPS` (never `D:` or removable `E:`).
- [ ] Run `RESTORE VERIFYONLY ... WITH CHECKSUM` on all three backups **and** complete a scratch-restore `DBCC CHECKDB` (`0` errors) per [BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md](../../07_Documentation/Runbooks/BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md).
- [ ] Confirm `C:` free disk space is sufficient (`238.09 GB` free at preflight).
- [ ] Confirm zero active ETL processes hold `sp_getapplock`, and zero `ctl.BatchRun` rows have `Status = 'Running'`.
- [ ] Obtain **Gate 1** sign-off (`APPROVE PRODUCTION — Migration 001`).

---

## 2. Exact Database Names & Environment Topology

- **SQL Server Instance:** `localhost\DEPROJECT_RE` (SQL Server 2025 Developer, compat level `170`, **Windows Authentication only**)
- **Backup Directory:** `C:\SQL_NATIVE_BACKUPS`

| Database | Role | Recovery | Collation | RCSI / SNAPSHOT | Write Policy |
|---|---|---|---|---|---|
| `DE_FOOD_SOURCE` | Protected original source | `FULL` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | **NEVER WRITE** |
| `DE_FOOD_SOURCE_DEV` | Active ETL dev source (`SML02`, `16,652` rows) | `FULL` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | **READ-ONLY for ETL** |
| `DE_FOOD_DW` | Production-style Data Warehouse | `FULL` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | Gate 1 + Gate 2 approval required |
| `DE_FOOD_CONTROL` | Production-style Control DB | `FULL` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | Gate 2 approval required |
| `DE_FOOD_DW_TEST` | Isolated test DW | `SIMPLE` | `Latin1_General_CI_AS` | `0` / `OFF` | Integration tests only |
| `DE_FOOD_CONTROL_TEST` | Isolated test Control DB | `SIMPLE` | `Latin1_General_CI_AS` | `0` / `OFF` | Integration tests only |

> **Known Environment Difference (Collation):** Production databases (`DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, `DE_FOOD_CONTROL`) all use `SQL_Latin1_General_CP1_CI_AS`, so **production-to-production joins are aligned**. The isolated `TEST` databases use `Latin1_General_CI_AS` (and `SIMPLE` recovery). Cross-database comparison queries between `TEST` and prod must specify `COLLATE DATABASE_DEFAULT`.

---

## 3. Exact Script Inventory & SHA-256 Manifest

All 10 entries verified against [MANIFEST.sha256](MANIFEST.sha256) (`10/10` match, `0` mismatches):

| Order | Target DB | Script | SHA-256 | Current Production State |
|---:|---|---|---|---|
| Ref | `DE_FOOD_DW` | `01_Database\Warehouse\Migrations\000_warehouse_foundation_deploy.sql` | `D49B35BED9F43FF951F7CD15D2BCAD88B1F35B05A1CE29E55A23868D316EECD3` | Already deployed |
| **1** | **`DE_FOOD_DW`** | **`01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql`** | **`1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`** | **PENDING — Gate 1** |
| Verify | `DE_FOOD_DW` | `01_Database\Warehouse\Migrations\verify_warehouse_schema.sql` | `0BDBC8289BB5532304572E0CD6CE9B1C4C110364405528AABBE09C50FAC9C769` | Auto-invoked via `:r` by `001` |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\000_control_foundation_deploy.sql` | `A4C1B1548EB3B40114CE18980732E45F756795AB42CB25A0A9514FD951C22979` | Already deployed |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\001a_control_fix_advance_watermark.sql` | `A9DFD7C5DDECF5DF44B605D78166C844E57FA8B5A4132DD97A4507D134041F70` | Already deployed |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\001_control_seed_etl_metadata.sql` | `CDEDC9714BF70B4D2ED1AE9DDE7D3FD38CEE5C2B995B203AC5AC68506386C3A0` | Already deployed (`1` pipeline, `14` watermarks) |
| Verify | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\verify_control_schema.sql` | `59CEF8BDA2FDA910334ABB83BEC9836895CBBA4CA4C9AAA8041BF9C5C83DCA80` | Re-verify before Gate 2 |
| Ref | `DE_FOOD_SOURCE_DEV` | `01_Database\Security\01_source_dev_etl_reader_role.sql` | `B559673D5B789F7682B914D78F41B2E7730E19B29F0D80168BC6A6E078AB4DF0` | Already deployed (role only, no SQL login) |
| Ref | `DE_FOOD_DW` | `01_Database\Security\02_dw_etl_writer_role.sql` | `3C71827037AFA68C6D1C705538B6D12398BEC3EB85E9A656AF6F28A0F7A6F10E` | Already deployed (role only, no SQL login) |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Security\03_control_etl_writer_role.sql` | `231BE66B463FF01754E86E720FD28AEDD647DC8925C75D0C40615E4BE416DCEA` | Already deployed (role only, no SQL login) |

---

## 4. Verified Pre-Deployment Backup Evidence

Latest non-copy-only `FULL WITH CHECKSUM` backups verified valid via `RESTORE VERIFYONLY ... WITH CHECKSUM`:

| Database | `backup_set_id` | File (`C:\SQL_NATIVE_BACKUPS\`) | Size (MB) | Timestamp | Status |
|---|---:|---|---:|---|---|
| `DE_FOOD_CONTROL` | `21` | `DE_FOOD_CONTROL_PHASE8A_POST_DEPLOY_20261231_180432.bak` | `7.09` | `2026-12-31 18:04:32` | Verified valid |
| `DE_FOOD_DW` | `22` | `DE_FOOD_DW_PHASE8A_POST_DEPLOY_20261231_180432.bak` | `8.09` | `2026-12-31 18:04:33` | Verified valid |
| `DE_FOOD_SOURCE_DEV` | `23` | `DE_FOOD_SOURCE_DEV_PHASE8A_POST_DEPLOY_20261231_180432.bak` | `18.09` | `2026-12-31 18:04:33` | Verified valid |

> **Critical live backup gap (freshly verified from `msdb.dbo.backupset`):** All four production-style databases (`DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, `DE_FOOD_CONTROL`) are in `FULL` recovery, but **`0` transaction-log (`type='L'`) and `0` differential (`type='I'`) backups exist**. `DE_FOOD_SOURCE_DEV` log space has crept upward with zero log truncation (**`42.42% → 42.71% → 43.00%`**, currently `30.95 / 71.99 MB`).
>
> **Action required before Gate 1:** Take a **fresh** cutover backup trio immediately prior to executing Migration `001`, complete scratch-restore `DBCC CHECKDB = 0 errors`, and establish a scheduled log-backup cadence (`D-07`). Note `backup_set_id` `21`/`22`/`23` are historical Phase 8A post-deploy baselines and do **not** prove current recoverability. Full 10-item DBA checklist: [PRODUCTION_GO_NO_GO_CHECKLIST.md](PRODUCTION_GO_NO_GO_CHECKLIST.md).

---

## 5. Schema & Baseline Preconditions

- **`DE_FOOD_DW` vs `DE_FOOD_DW_TEST`:** Exactly **1 column difference** (`COLLATE DATABASE_DEFAULT`):
  - `dw.FactDelivery.ShortQuantity DECIMAL(18,3)`: `is_nullable = 0` on `DE_FOOD_DW`, `is_nullable = 1` on `DE_FOOD_DW_TEST`.
- **`DE_FOOD_CONTROL` vs `DE_FOOD_CONTROL_TEST`:** **0 column differences**.
- **Baseline row counts & log space (freshly re-verified):**
  - `DE_FOOD_CONTROL`: `ctl.Pipeline = 1`, `ctl.Watermark = 14`, `ctl.BatchRun = 0`; log used `4.28%` (`2.74 / 63.99 MB`).
  - `DE_FOOD_DW`: `dw.FactSales = 0`, `dw.DimDate = 4020`; log used `1.73%` (`4.43 / 255.99 MB`).
  - `DE_FOOD_SOURCE_DEV`: `sales.SalesOrderLine = 2607`; log used `43.00%` (`30.95 / 71.99 MB`).
  - `DE_FOOD_SOURCE` (protected, never written): log used `1.82%` (`2.33 / 127.99 MB`); last `FULL` backup `2026-12-31 16:11:13`.

---

## 6. Migration Execution Sequence (Gate 1 — Separate Approval Required)

1. Confirm `DE_FOOD_DW` is `ONLINE`, `FULL` recovery, zero active locks.
2. Verify SHA-256 of `01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql` equals `1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`.
3. Execute (metadata-only widening, `<1s`, wrapped in `XACT_ABORT ON` + `TRY/CATCH` + `ExpectedDatabase` safety gate + automatic `verify_warehouse_schema.sql` include):

```powershell
sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_DW" -b -W -I `
  -v ExpectedDatabase="DE_FOOD_DW" WarehouseRoot="01_Database\Warehouse" `
  -i "01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql"
```

---

## 7. Post-Migration Verification SQL

Confirm `Migration 001` applied cleanly and zero schema drift remains on `DE_FOOD_DW` and `DE_FOOD_CONTROL`:

```sql
-- DE_FOOD_DW: Confirm ShortQuantity is DECIMAL(18,3) NULL
SELECT
    SCHEMA_NAME(t.schema_id) AS [Schema],
    t.name AS [Table],
    c.name AS [Column],
    TYPE_NAME(c.user_type_id) AS [TypeName],
    c.precision,
    c.scale,
    c.is_nullable
FROM DE_FOOD_DW.sys.columns c
JOIN DE_FOOD_DW.sys.tables t ON t.object_id = c.object_id
WHERE SCHEMA_NAME(t.schema_id) = N'dw'
  AND t.name = N'FactDelivery'
  AND c.name = N'ShortQuantity';
-- Expected: decimal, precision=18, scale=3, is_nullable=1
```

Also re-run `verify_control_schema.sql` read-only against `DE_FOOD_CONTROL`:

```powershell
sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_CONTROL" -b -W -I `
  -i "01_Database\Control\Migrations\verify_control_schema.sql"
```

---

## 8. Initial ETL Load Procedure (Gate 2 — Separate Approval Required)

1. Run read-only dry run first (must exit `0` with zero writes to `DE_FOOD_DW` / `DE_FOOD_CONTROL`):
```powershell
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env dev --dry-run
```
2. After explicit **Gate 2** sign-off (`APPROVE PRODUCTION — Initial ETL Load`), run the controlled initial load inside the approved maintenance window (`D-06`):
```powershell
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env dev --allow-production-writes
```
3. Expected exit code: `0` (`Succeeded`). Never invoke `--abandon-stale` automatically.

---

## 9. Reconciliation Criteria (19 Mandatory Checks)

All 19 `ctl.DataQualityResult` checks (`Passed = 1`) are executed **inside the atomic DW publication transaction** before commit (`02_ETL/Python/src/etl/reconcile.py`):

- **Sales (5):** `RECON_SRC_SALES_VIEW`, `RECON_FACT_SALES_CNT`, `RECON_FACT_SALES_NET`, `RECON_FACT_SALES_TAX`, `RECON_FACT_SALES_TOT`
- **Procurement & Receipts (7):** `RECON_SRC_PO_VIEW`, `RECON_FACT_PO_CNT`, `RECON_FACT_PO_NET`, `RECON_FACT_PO_TAX`, `RECON_FACT_PR_REC`, `RECON_FACT_PR_ACC`, `RECON_FACT_PR_REJ`
- **Inventory (3):** `RECON_SRC_INV_VIEW`, `RECON_FACT_INV_CNT`, `RECON_FACT_INV_QTY`
- **Logistics / Delivery (4):** `RECON_SRC_DLV_VIEW`, `RECON_FACT_DLV_DISP`, `RECON_FACT_DLV_DEL`, `RECON_FACT_DLV_RET`

```sql
SELECT BatchID, RuleCode, Severity, ExpectedValue, ActualValue, Passed
FROM DE_FOOD_CONTROL.ctl.DataQualityResult
WHERE BatchID = (SELECT MAX(BatchID) FROM DE_FOOD_CONTROL.ctl.BatchRun)
ORDER BY RuleCode;
-- Expected: 19 RECON_* rows, all Passed = 1 (0 Critical failures)
```

---

## 10. Watermark Verification SQL

```sql
SELECT
    WatermarkID,
    SourceSchema,
    SourceTable,
    ExtractionStrategy,
    LastWatermarkUtc,
    LastSecondaryKey,
    LookbackSeconds,
    LastReconciledBatchID,
    IsActive
FROM DE_FOOD_CONTROL.ctl.Watermark
ORDER BY WatermarkID;
-- Expected: 14 active rows; after Gate 2, all 14 have LastReconciledBatchID = <Succeeded BatchID>
```

---

## 11. OTIF & Unknown-Outcome Validation SQL

Verify `FactDelivery` enforces `ADR-011` precedence and reports unknown-outcome lines transparently:

```sql
SELECT
    COUNT(*) AS TotalLines,
    SUM(CASE WHEN DeliveryStatus = 'Cancelled' OR IsDeliveryDeleted = 1 OR IsLineDeleted = 1 THEN 1 ELSE 0 END) AS CancelledOrDeletedLines,
    SUM(CASE WHEN IsOTIF IS NOT NULL THEN 1 ELSE 0 END) AS KnownOTIFLines,
    SUM(CASE WHEN IsOTIF = 1 THEN 1 ELSE 0 END) AS KnownOTIFPassed,
    SUM(CASE WHEN IsOTIF IS NULL
              AND DeliveryStatus NOT IN ('Cancelled','Planned','Picking','Dispatched','InTransit')
              AND IsDeliveryDeleted = 0 AND IsLineDeleted = 0 THEN 1 ELSE 0 END) AS UnknownOTIFLineCount,
    SUM(CASE WHEN DeliveryStatus = 'Cancelled' AND ShortQuantity <> 0 THEN 1 ELSE 0 END) AS InvalidCancelledShortQty,
    SUM(CASE WHEN DeliveryStatus IN ('Planned','Picking','Dispatched','InTransit') AND ShortQuantity IS NOT NULL THEN 1 ELSE 0 END) AS InvalidInFlightShortQty
FROM DE_FOOD_DW.dw.FactDelivery;
-- Expected: InvalidCancelledShortQty = 0, InvalidInFlightShortQty = 0; UnknownOTIFLineCount ~17.24% of active non-cancelled lines per ADR-011
```

---

## 12. Failure & Rollback Procedures

- **Migration `001` rollback:** Preferred — restore `DE_FOOD_DW` from the pre-migration `FULL WITH CHECKSUM` backup in `C:\SQL_NATIVE_BACKUPS`. Forward rollback (only if zero `NULL` `ShortQuantity` rows exist): `ALTER TABLE [dw].[FactDelivery] ALTER COLUMN [ShortQuantity] DECIMAL(18,3) NOT NULL;`.
- **Rejected initial ETL load:** Restore **`DE_FOOD_DW` and `DE_FOOD_CONTROL` together** to the matching pre-Gate-2 backups so warehouse state and watermarks remain mutually consistent.
- **Interrupted control finalisation ("DW published, control finalisation pending"):** Do **not** blindly reset watermarks; follow [ETL_RERUN_AND_RECOVERY_RUNBOOK.md](../../07_Documentation/Runbooks/ETL_RERUN_AND_RECOVERY_RUNBOOK.md) (manual `--abandon-stale` only after confirming zero live writer holds `sp_getapplock`, then normal rerun).
- **Protected database safeguard:** Never run `DROP`, `TRUNCATE`, or `RESTORE` against `DE_FOOD_SOURCE` or `DE_FOOD_SOURCE_DEV`.

---

## 13. Monitoring & Alerting Activation (Separate Approval)

- External alerting defaults strictly to **disabled** (`ETL_ALERTS_ENABLED=false` in `02_ETL/Python/src/etl/monitoring/alerts.py`).
- Run read-only health verification after Gate 2:
```powershell
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env dev
```
- External delivery (SMTP, webhook) requires closing **`D-04`**, configuring credentials strictly via environment variables (never Git), and obtaining explicit notification approval.

---

## 14. Dual Scheduling Activation (Separate Approval)

- Zero scheduled tasks are currently registered (`FoodserviceDataPlatform*`).
- Only after Gate 2 passes, `D-04` external alerting is active, and `D-06` is signed off, register both non-overlapping tasks per [05_Deployment/Scheduler/README.md](../Scheduler/README.md) *(times below are **illustrative template values only**, not approved schedules)*:
  - `FoodserviceDataPlatform_ETL_Incremental` *(illustrative: `06:00`, timeout `1800s`)*
  - `FoodserviceDataPlatform_ETL_NightlyFullReload` *(illustrative: `02:00`, timeout `3600s`, `-FullReload`)*
- Wrapper `scheduled_etl_wrapper.ps1` **never** passes `--allow-production-writes` or `--abandon-stale`. Therefore, unattended scheduling targeting `DE_FOOD_DW` / `DE_FOOD_CONTROL` requires a separately approved target-environment execution/write-policy design (it will intentionally refuse writes in `dev` mode without that flag).

---

## 15. Go / No-Go Criteria Matrix

| Gate | Required Evidence | Pass Threshold |
|---|---|---|
| Code & Manifest | `pytest` Unit + Integration, `MANIFEST.sha256`, secret scan | `97/97` unit, `35/35` integration, `10/10` SHA-256, `0` real secrets |
| Policy Decisions | `PHASE_12_DECISION_REGISTER.md` & `OWNER_DECISION_REQUESTS.md` | `7` blocking decisions signed off (`D-01`, `D-02`, `D-03`, `D-05`, `D-06`, `D-07`, `D-08`); `D-04` required before unattended Gate 4; `D-09` non-blocking |
| Backup & DR | Fresh `FULL WITH CHECKSUM`, log-backup cadence, scratch restore | `RESTORE VERIFYONLY` valid + `DBCC CHECKDB = 0 errors` + `BACKUP LOG` job active |
| Gate 1 (Migration `001`) | `verify_warehouse_schema.sql` + `ShortQuantity` query | `is_nullable = 1`, `0` drift |
| Gate 2 (Initial Load) | `ctl.BatchRun`, `ctl.DataQualityResult`, `ctl.Watermark`, OTIF check | `Status = 'Succeeded'`, `19/19 RECON_*` passed, `14/14` watermarks advanced, `0` invalid `ShortQuantity` rows |
| Post-Load Health | `etl_health_report.py --env dev` | Exit code `0` (`HEALTHY`) |

---

## 16. Explicit Approval Checkpoints

| Checkpoint | Scope | Required Phrase / Sign-Off | Current Status |
|---|---|---|---|
| **Checkpoint A** | Owner/DBA policy register (`D-01`–`D-09`) | Signed entries in Decision Register | **PENDING** |
| **Checkpoint B** | Fresh pre-cutover backups + scratch restore `DBCC CHECKDB` | DBA verification report | **PENDING** |
| **Checkpoint C (Gate 1)** | Execute `001_warehouse_factdelivery_shortqty_nullable.sql` on `DE_FOOD_DW` | `APPROVE PRODUCTION` — Migration `001` | **PENDING** |
| **Checkpoint D (Gate 2)** | Execute initial ETL load (`--env dev --allow-production-writes`) | `APPROVE PRODUCTION` — Initial ETL Load | **PENDING** |
| **Checkpoint E** | Enable external alerting (`ETL_ALERTS_ENABLED=true`) & endpoints | Owner notification approval (`D-04`) | **PENDING** |
| **Checkpoint F** | Register dual Windows Task Scheduler jobs | Owner scheduling approval (`D-06`) | **PENDING** |
| **Checkpoint G** | Git commit / push / merge / tag `v1.0.0` | Explicit Git release approval | **PENDING** |
