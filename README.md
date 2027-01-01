# FoodserviceDataPlatform

Enterprise Foodservice Distribution Data Platform implementing an operational source database (`DE_FOOD_SOURCE_DEV`), a dedicated ETL audit/control database (`DE_FOOD_CONTROL`), and a dimensional analytical warehouse (`DE_FOOD_DW`) on SQL Server 2025 Developer (`localhost\DEPROJECT_RE`) with a Python 3.12 ETL framework.

> **Current Status (Branch `feature/phase-8b-etl-framework`, RC `v1.0.0-rc1`):** Engineering & alerting integration verified on isolated `TEST` databases (`97` offline unit tests + `35` live ETL integration tests + `3/3` hardened source `SNAPSHOT` failure-injection tests passing). **Production migration, scheduling registration, and external alerting remain pending explicit owner/DBA approval.**

---

## Architecture Overview

```mermaid
flowchart LR
    SRC[("DE_FOOD_SOURCE_DEV\n(read-only ETL)")] -->|"chunked extract\n(optional SNAPSHOT txn)"| STG["stg.* (10 tables)\nBatchID-scoped"]
    STG --> DQ["Staging DQ +\nCore disappearance >5%"]
    DQ --> PUB
    subgraph PUB["Atomic DW Publication (1 transaction)"]
        DIM["6 Dimensions\nSCD1 / SCD2 / Hybrid"] --> FACT["5 Facts\nUPDATE + INSERT"] --> REC["Reconciliation\n19 checks"]
    end
    REC -->|"commit iff all pass"| DW[("DE_FOOD_DW[_TEST]\ndw.*")]
    SRC -.->|"same snapshot if enabled"| REC
    PUB --> FIN["Atomic Control Finalisation\nBatchRun + 14 watermarks"]
    FIN --> CTL[("DE_FOOD_CONTROL[_TEST]\nctl.*")]
    CTL --> MON["Health CLI & Alerts\n(HEALTHY/WARNING/CRITICAL)"]
    SCHED["PowerShell Wrapper\n(incremental & -FullReload)"] --> FIN
```

### Database Separation
| Database | Role | Recovery | Notes |
|---|---|---|---|
| `DE_FOOD_SOURCE` | Protected original source | `FULL` | Permanently blocked by ETL allow-list |
| `DE_FOOD_SOURCE_DEV` | Active development source (read-only for ETL) | `FULL` | 22 tables, 4 reconciliation views, `rcsi=0, snap=OFF` |
| `DE_FOOD_DW_TEST` / `DE_FOOD_CONTROL_TEST` | Isolated ETL integration test targets | `SIMPLE` | Safe default for `--env test` |
| `DE_FOOD_DW` / `DE_FOOD_CONTROL` | Production-style targets | `FULL` | Writes hard-blocked unless `--allow-production-writes` is explicitly supplied |

---

## Technology Stack

- **Database Engine:** Microsoft SQL Server 2025 Developer (`localhost\DEPROJECT_RE`, Windows Authentication only, ODBC Driver 18 for SQL Server)
- **ETL Runtime:** Python 3.12 (`.venv`), `pyodbc`, `pydantic`, `python-dotenv`, `pytest`
- **Scheduling & Automation:** Windows PowerShell 5.1+ (`scheduled_etl_wrapper.ps1`, `register_etl_scheduled_task.ps1` — not registered)
- **Documentation & Diagrams:** Markdown + Mermaid

---

## Setup Instructions

1. **Prerequisites:** Windows 11/Server, SQL Server 2025 (`localhost\DEPROJECT_RE`, Windows Auth), ODBC Driver 18 for SQL Server, Python 3.12.
2. **Clone & activate virtual environment:**
   ```powershell
   Set-Location "C:\DataEngineering\FoodserviceDataPlatform"
   python -m venv .venv
   .\.venv\Scripts\python.exe -m pip install --upgrade pip
   .\.venv\Scripts\python.exe -m pip install -r requirements.txt
   ```
3. **Configuration:** Non-secret pipeline config lives in `02_ETL/Python/config/etl/pipeline.json` (`use_source_snapshot_isolation: false` by default). Optional alerting stays **disabled** (`ETL_ALERTS_ENABLED=false`) until an approved destination (`ETL_ALERT_WEBHOOK_URL` or `ETL_ALERT_SMTP_*`) is supplied via environment variables — never commit secrets.

---

## Monitoring & Alerting

- **Health CLI:** `02_ETL/Python/scripts/etl_health_report.py --env test --format text` (`0=HEALTHY`, `1=WARNING`, `2=CRITICAL`). Checks stale `Running` batches (`60m`), consecutive failures (`2`), watermark lag (`26h`/`48h`), DQ failures, quarantine counts, and `UnknownOTIFPct` (`20%`/`30%`).
- **Provider-Independent Alerting (`02_ETL/Python/src/etl/monitoring/alerts.py`):** Integrated into `EtlOrchestrator`, `run_etl.py --dispatch-alerts`, and `etl_health_report.py --dispatch-alerts`. Includes `LoggingAlertAdapter` (safe local default), `WebhookAlertAdapter`, and `SmtpAlertAdapter`, with **persistent cross-process duplicate suppression**, bounded retries/timeouts, credential scrubbing, JSONL delivery audit trail, and non-masking `safe_dispatch_alert()`. External delivery is **disabled by default**.

---

## Key Capabilities (Implemented & Verified on `TEST`)

- **Hybrid Incremental Extraction (`02_ETL/Python/src/etl/extract/`):** `FULL_HASH` for core dimensions, `COMPOSITE_TS_PK` (`(ModifiedAtUtc, PK)` + `300s` lookback) for mutable transactions with header-to-line propagation, and `MONOTONIC_PK` for append-only `InventoryTransaction`.
- **Dimensional Model (`02_ETL/Python/src/etl/dimensions/`):** `DimDate`, `DimDistributionCentre` (SCD1), `DimSupplier` (SCD1), `DimCarrier` (SCD1), `DimProduct` (SCD2), `DimCustomer` (Hybrid SCD1 + SCD2).
- **Fact Loading (`02_ETL/Python/src/etl/facts/`):** `FactPurchase`, `FactPurchaseReceipt`, `FactSales`, `FactInventoryTransaction`, `FactDelivery` (with Sri Lanka `Asia/Colombo` timezone cutover and explicit `NULL` / unknown-outcome OTIF reporting).
- **Transactional Safety (`runner.py`, `batch.py`):**
  - Staging commits `BatchID`-scoped outside DW publication (failed batches retained; succeeded batches eligible for standalone 7-day purge).
  - All dimension writes, all 5 fact writes, and all **19 reconciliation checks** run in **one atomic DW transaction**.
  - `BatchRun = Succeeded` and all **14 watermarks** commit atomically in `DE_FOOD_CONTROL[_TEST]`.
  - Single-flight locking via `sp_getapplock`.
  - Opt-in source `SNAPSHOT` isolation (`use_source_snapshot_isolation`, default `false`).
- **Operational Tooling:**
  - CLI runner: `02_ETL/Python/scripts/run_etl.py` (`--dry-run`, `--full-reload`, `--retry-of`, `--abandon-stale`, `--purge-staging`).
  - Health CLI: `02_ETL/Python/scripts/etl_health_report.py` (`0=HEALTHY`, `1=WARNING`, `2=CRITICAL`).
  - Scheduler wrapper: `02_ETL/Python/scripts/scheduled_etl_wrapper.ps1` (preserves exit codes `0–5` / `124`, supports `-FullReload`, never passes `--allow-production-writes` or `--abandon-stale`).
  - Provider-independent alerting framework: `02_ETL/Python/src/etl/monitoring/alerts.py` (disabled/log-only until destination approved; verified via mocks and live `TEST` integration tests).

---

## Repository Layout

```text
01_Database/
  Control/Migrations/        # ctl.* foundation, watermark fix, seed, verifier, rollback doc
  Warehouse/Migrations/      # stg/dw/mart foundation, ShortQuantity migration, verifier, rollback doc
  Security/                  # Least-privilege reader/writer role scripts
02_ETL/Python/
  config/etl/pipeline.json   # Non-secret pipeline config (use_source_snapshot_isolation=false)
  scripts/                   # run_etl.py, etl_health_report.py, scheduled_etl_wrapper.ps1, run_datagen.py
  src/etl/                   # Core ETL framework subpackages (control, extract, stage, dq, dimensions, facts, monitoring)
05_Deployment/
  Production/                # Immutable deployment package & SHA-256 manifest
  Scheduler/                 # Windows Task Scheduler registration script & dual-task docs (not registered)
06_Tests/
  Unit/                      # Offline pytest suite (no SQL Server required)
  Integration/etl/           # Live TEST DB integration suite
  Benchmarks/                # Phase 11 1x/10x benchmarks, concurrency & snapshot failure tests
07_Documentation/
  Architecture/              # DW_ARCHITECTURE, ETL_DESIGN, PHASE_12_PLAN, Decision Register, ADRs 001–011
  DataDictionary/            # Domain data model specs
  Runbooks/                  # Rerun/recovery, Backup/DR, Operational Handover Pack
```

---

## Running Tests & Safe Commands

Use Windows Authentication (`localhost\DEPROJECT_RE`) from `C:\DataEngineering\FoodserviceDataPlatform`:

```powershell
# Offline unit tests (no database required)
.\.venv\Scripts\python.exe -m pytest 06_Tests/Unit -v

# Live ETL integration tests (DE_FOOD_DW_TEST & DE_FOOD_CONTROL_TEST only)
.\.venv\Scripts\python.exe -m pytest 06_Tests/Integration/etl -v

# Strictly read-only dry run against TEST
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --dry-run

# Read-only health report
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env test --format text

# Standalone 7-day staging purge (dry run)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --purge-staging --dry-run
```

---

## Deployment Limitations & Pending Approvals

- **Production schema migration pending:** `DE_FOOD_DW.dw.FactDelivery.ShortQuantity` is still `NOT NULL` (`is_nullable = 0`); migration `001` (`SHA-256: 1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`) is applied on `DE_FOOD_DW_TEST` only.
- **No production ETL load executed** (`DE_FOOD_DW` holds `0` fact rows; `DE_FOOD_CONTROL` holds `0` batches).
- **No scheduled tasks registered** (`FoodserviceDataPlatform_ETL_Incremental` / `FoodserviceDataPlatform_ETL_NightlyFullReload` templates only).
- **No external alerting enabled** (`ETL_ALERTS_ENABLED=false`).
- **Release candidate notes:** [v1.0.0-rc1 Release Notes](05_Deployment/Releases/v1.0.0-rc1/RELEASE_NOTES.md)

## Known Limitations

1. **Physical hard deletes unsupported:** Upsert-only fact loaders leave orphaned rows if a loaded fact row is physically deleted in source, blocking reconciliation on both incremental and `--full-reload`. See [ADR-008](07_Documentation/Architecture/adr/ADR-008-physical-hard-delete-policy.md).
2. **Late updates beyond `300s` lookback:** Non-reconciled columns updated in-flight past `LookbackSeconds` remain stale until a successful nightly `--full-reload` (~1 day window; longer if reload fails). See [ADR-007](07_Documentation/Architecture/adr/ADR-007-late-committing-source-changes.md).
3. **Source snapshot isolation is opt-in (`false`):** Requires explicit DBA/owner approval to set `ALLOW_SNAPSHOT_ISOLATION ON` on the source database. See [ADR-006](07_Documentation/Architecture/adr/ADR-006-source-snapshot-isolation.md).
4. **Scale evidence covers `1x` and `10x` on `SIMPLE`-recovery `TEST` DBs only.** `50x`/`100x` and `FULL`-recovery log measurements remain future work.

---

## Documentation Index

- [DW Architecture](07_Documentation/Architecture/DW_ARCHITECTURE.md)
- [ETL Design](07_Documentation/Architecture/ETL_DESIGN.md)
- [Phase 12 Plan](07_Documentation/Architecture/PHASE_12_PLAN.md)
- [Phase 12 Decision Register](07_Documentation/Architecture/PHASE_12_DECISION_REGISTER.md)
- [Source Isolation & Late-Commit Decision](07_Documentation/Architecture/SOURCE_ISOLATION_AND_LATE_COMMIT_DECISION.md)
- [ETL Rerun & Recovery Runbook](07_Documentation/Runbooks/ETL_RERUN_AND_RECOVERY_RUNBOOK.md)
- [Backup & Disaster Recovery Runbook](07_Documentation/Runbooks/BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md)
- [Operational Handover Pack](07_Documentation/Runbooks/OPERATIONAL_HANDOVER_PACK.md)
- [Production Deployment Package](05_Deployment/Production/DEPLOYMENT_PACKAGE.md)
