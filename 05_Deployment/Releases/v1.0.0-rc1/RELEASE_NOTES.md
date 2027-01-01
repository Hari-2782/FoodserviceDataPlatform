# FoodserviceDataPlatform — Release Notes (`v1.0.0-rc1`)

> **LOCAL RELEASE CANDIDATE PACKAGE ONLY** — No Git tag, commit, push, or published release has been created. Production deployment, scheduling registration, and external alerting remain **pending explicit approval**.

- **Version:** `v1.0.0-rc1` (no pre-existing tags found via `git tag -l`)
- **Branch / Base Commit:** `feature/phase-8b-etl-framework` @ `8a05b95` (plus uncommitted Phase 12 engineering changes)
- **Target Instance:** `localhost\DEPROJECT_RE` (SQL Server 2025 Developer, Windows Authentication only)

---

## 1. Implemented Features

- **Database Architecture & Migrations:** `DE_FOOD_CONTROL` (`ctl.*`, 1 pipeline, 14 watermarks), `DE_FOOD_DW` (`stg.*`, `dw.*`, `mart`), least-privilege role scripts (`01_Database/Security/`), additive `FactDelivery.ShortQuantity` nullable migration (`001`, applied on `TEST` only).
- **Hybrid Incremental ETL Framework (`02_ETL/Python/src/etl/`):**
  - `FULL_HASH` (5 dimensions), `COMPOSITE_TS_PK` with `300s` lookback and header-to-line propagation (8 mutable tables), `MONOTONIC_PK` (append-only `InventoryTransaction`).
  - 6 dimensions (`DimDate`, SCD1 × 3, SCD2 `DimProduct`, Hybrid SCD1+2 `DimCustomer`) and 5 facts (`FactPurchase`, `FactPurchaseReceipt`, `FactSales`, `FactInventoryTransaction`, `FactDelivery`).
  - `Asia/Colombo` timezone cutover and explicit unknown-outcome OTIF reporting (`KnownOTIF`, `UnknownOTIFLineCount`, `UnknownOTIFPct`).
- **Transactional Safety & Resilience:**
  - Single-transaction **atomic DW publication** (6 dims + 5 facts + **19 reconciliation checks**).
  - Atomic control finalisation (`BatchRun = Succeeded` + **14 watermarks**).
  - Single-flight locking (`sp_getapplock`), stale-batch protection (manual `--abandon-stale` only), surrogate-key self-healing on re-extracted rows.
  - Opt-in source `SNAPSHOT` isolation (`use_source_snapshot_isolation`, default `false`).
  - Standalone 7-day staging purge (`--purge-staging`) for `Succeeded` batches only.
- **Monitoring, Alerting & Scheduling Tooling:**
  - Read-only health CLI (`etl_health_report.py`: `0=HEALTHY`, `1=WARNING`, `2=CRITICAL`).
  - Provider-independent alerting (`alerts.py`) integrated into `EtlOrchestrator`, `run_etl.py --dispatch-alerts`, and `etl_health_report.py --dispatch-alerts` — persistent cross-process dedup, bounded retries, credential scrubbing, JSONL audit log, `safe_dispatch_alert()`, **external delivery disabled by default**.
  - PowerShell scheduler wrapper (`scheduled_etl_wrapper.ps1`) with `-FullReload`, exit-code preservation (`0–5`/`124`), and dual-task templates (`05_Deployment/Scheduler/README.md` — not registered).
- **Documentation & Governance:** Root `README.md`, refreshed `ETL_DESIGN.md` & `DW_ARCHITECTURE.md`, `PHASE_12_PLAN.md`, `PHASE_12_DECISION_REGISTER.md` (`D-01`–`D-09`), ADRs `001`–`011`, Rerun/Recovery Runbook, Backup/DR Runbook, Operational Handover Pack, and SHA-256 Deployment Package (`05_Deployment/Production/MANIFEST.sha256`).

---

## 2. Verification & Test Evidence

| Verification | Result |
|---|---|
| Offline unit suite (`pytest 06_Tests/Unit -v`) | **`97 passed, 0 failed, 0 skipped`** (`1.39s`) |
| Live `TEST` integration suite (`pytest 06_Tests/Integration/etl -v`) | **`35 passed, 0 failed, 0 skipped`** (`143.36s`) |
| Hardened Phase 11 `SNAPSHOT` failure-injection (`run_phase11_snapshot_failure_tests.py`) | **`3/3 scenarios passed`** (Scenarios A/B/C; DB+SPID-scoped DMV check, `0` leaked txns, `0` dups across 5 facts + 5 dims, business checksums equal baseline, `BENCH_TEST` dropped) |
| Deployment manifest SHA-256 (`MANIFEST.sha256`) | **`10/10 matched, 0 mismatches`** |
| SQLCMD `:r` include resolution | **`26/26 resolved, 0 missing`** |
| Benchmarks (`DE_FOOD_SOURCE_BENCH_TEST`, `SIMPLE` recovery) | `1x` initial `3.79s` / `--full-reload` `3.29s`; `10x` initial `23.84s` / `--full-reload` `17.51s` |

---

## 3. Deployment Prerequisites (Before Production Cutover)

1. Close owner/DBA decisions `D-01`–`D-09` in `PHASE_12_DECISION_REGISTER.md`.
2. Fresh non-copy-only `FULL WITH CHECKSUM` backups to `C:\SQL_NATIVE_BACKUPS` + scratch restore + `DBCC CHECKDB = 0 errors`.
3. Approved execution of `01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql` (`SHA-256: 1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`) on `DE_FOOD_DW`.
4. Separate `APPROVE PRODUCTION` go/no-go for initial ETL load (`--env dev --allow-production-writes`).
5. Separate approval for external alert destination (`ETL_ALERTS_ENABLED=true`) and dual scheduled task registration.

---

## 4. Known Limitations

1. **Physical hard deletes unsupported** (blocks reconciliation on both incremental and `--full-reload`; see `ADR-008`).
2. **Late updates beyond `300s` lookback** on non-reconciled columns rely on a successful nightly `--full-reload` (~1 day window; longer if reload fails; see `ADR-007`).
3. **Unknown `-1` surrogate keys** on never-re-extracted historical rows persist until `--full-reload`.
4. **Scale & recovery-model gap:** Benchmarks cover `1x` and `10x` on `SIMPLE`-recovery `TEST` DBs only (`50x`/`100x` and `FULL`-recovery log growth remain future work).

---

## 5. Security & Operational Notes

- Windows Authentication only; no SQL logins, passwords, API keys, tokens, or real webhook URLs in repository.
- External alerting defaults strictly to **disabled** (`ETL_ALERTS_ENABLED=false`).
- Secret scrubbing applied to both structured JSONL ETL logs and alert delivery audit logs.
- Scheduler wrapper never passes `--allow-production-writes` or `--abandon-stale`.
