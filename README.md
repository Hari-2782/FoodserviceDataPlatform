# Foodservice Data Platform

> **Enterprise Foodservice Distribution Data Engineering Case Study** — SQL Server 2025 · Python 3.12 · Hybrid Incremental ETL · Kimball Star Schema · Atomic Publication · Power BI (`.pbip` / TMDL)

[![CI — Offline QA](https://img.shields.io/badge/CI-GitHub%20Actions%20Ready-blue)](.github/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Python](https://img.shields.io/badge/Python-3.12-3776AB?logo=python&logoColor=white)](requirements.txt)
[![SQL Server](https://img.shields.io/badge/SQL%20Server-2025%20Developer-CC2927?logo=microsoftsqlserver&logoColor=white)](01_Database/)
[![Power BI](https://img.shields.io/badge/Power%20BI-PBIP%20%2B%20TMDL-F2C811?logo=powerbi&logoColor=black)](04_PowerBI/)
[![Release Status](https://img.shields.io/badge/Release-v1.0.0--rc1%20%7C%20Prod%20NO--GO-orange)](05_Deployment/Production/PRODUCTION_GO_NO_GO_CHECKLIST.md)

> **Honest Project Status:** Engineering, offline/live `TEST` verification (`BatchID = 978`), and the Power BI analytics layer (`.pbip` + TMDL, opened & rendered in Power BI Desktop `2.161.851.0`) are **complete**. **No production deployment has occurred** — production cutover remains **`NO-GO` (`PRODUCTION READINESS BLOCKED`)** pending formal owner/DBA decisions (`D-01`–`D-09`), `FULL`-recovery transaction-log backups, scratch-restore `DBCC CHECKDB`, and explicit `APPROVE PRODUCTION` sign-offs.

---

## 1. Project Overview & Business Objectives

This project models the data platform of a multi-centre foodservice distributor operating across Sri Lanka (`Asia/Colombo` business calendar, `LKR` currency). Its goal is to demonstrate **production-grade data engineering practices**—not a toy ETL script—across the full lifecycle:

- **Reliable Operational Extraction:** Hybrid incremental capture across sales, procurement, receipts, inventory ledger movements, and last-mile delivery without locking OLTP writers.
- **Auditable Warehouse Loading:** Separate control/audit database (`DE_FOOD_CONTROL`), `BatchID`-scoped staging, single-transaction atomic warehouse publication, and non-regressing watermarks.
- **Historical Accuracy:** SCD Type 1, SCD Type 2, and Hybrid SCD1+SCD2 dimensions with half-open effective intervals and surrogate-key self-healing.
- **Transparent KPI Reporting:** Explicit unknown-outcome OTIF reporting (`ADR-011`) rather than silently treating incomplete deliveries as pass or fail.
- **Enterprise Governance:** Least-privilege role scripts, secret redaction, disabled-by-default alerting, SHA-256 deployment manifests, ADRs `001`–`011`, and DR/recovery runbooks.

---

## 2. End-to-End Architecture

```mermaid
flowchart LR
    SRC[("Operational Source\nDE_FOOD_SOURCE_DEV\n22 tables · 4 recon views\n(Read-Only ETL)")] -->|"Chunked Extract\nFULL_HASH / COMPOSITE_TS_PK / MONOTONIC_PK\n(Opt-in SNAPSHOT txn)"| STG["Staging Layer (stg.*)\n10 tables · BatchID-scoped\n7-day retention"]
    STG --> DQ["Staging DQ + Core\nDisappearance (>5% critical)"]
    DQ --> PUB
    subgraph PUB["Atomic DW Publication (1 Transaction)"]
        DIM["6 Dimensions\nDimDate · SCD1×3 · SCD2 · Hybrid"] --> FACT["5 Facts\nUPDATE + INSERT\n(Zero inner commits)"] --> REC["Reconciliation\n19 Mandatory Checks"]
    end
    REC -->|"Commit ONLY if 19/19 pass"| DW[("Data Warehouse\nDE_FOOD_DW[_TEST]\ndw.* · 30 trusted FKs")]
    SRC -.->|"Same snapshot when enabled"| REC
    PUB --> FIN["Atomic Control Finalisation\nBatchRun=Succeeded + 14 Watermarks"]
    FIN --> CTL[("Control DB\nDE_FOOD_CONTROL[_TEST]\nctl.*")]
    CTL --> MON["Health CLI & Alerts\n(Disabled by default)"]
    DW --> PBI["Power BI (.pbip + TMDL)\n11 tables · 27 DAX measures\n5 report pages (Import)"]
```

### Database Separation
| Database | Role | Recovery | Status |
|---|---|---|---|
| `DE_FOOD_SOURCE` | Protected original source stub | `FULL` | Permanently blocked by ETL allow-list |
| `DE_FOOD_SOURCE_DEV` | Active read-only synthetic source (`SML02`, `16,652` rows) | `FULL` | Read-only for ETL |
| `DE_FOOD_DW_TEST` / `DE_FOOD_CONTROL_TEST` | Isolated `TEST` warehouse & control DBs | `SIMPLE` | **Populated (`BatchID = 978`)** & Power BI target |
| `DE_FOOD_DW` / `DE_FOOD_CONTROL` | Production-style targets | `FULL` | **Empty / Unexecuted (`NO-GO`)**; hard-blocked without `--allow-production-writes` |

---

## 3. Technology Stack

| Layer | Technologies |
|---|---|
| **Database** | Microsoft SQL Server 2025 Developer (`compat 170`), T-SQL, ODBC Driver 18, Windows Authentication |
| **ETL & Testing** | Python 3.12, `pyodbc`, `pydantic`, `python-dotenv`, `Faker`, `pytest` |
| **Analytics / BI** | Power BI Desktop `2.161.851.0`, `.pbip`, **TMDL** semantic model, PBIR report definition, DAX |
| **Ops & Governance** | PowerShell 5.1+, GitHub Actions CI template, Mermaid diagrams, SHA-256 release manifest, ADRs `001`–`011` |

---

## 4. Core Engineering Design

- **Hybrid Incremental Extraction (`02_ETL/Python/src/etl/extract/`):**
  - `FULL_HASH` (5 dimensions) with SHA-256 `RowHash` change detection.
  - `COMPOSITE_TS_PK` (`(ModifiedAtUtc, PK)` + `300s` lookback + header-to-line propagation) for 8 mutable transaction tables.
  - `MONOTONIC_PK` for append-only `InventoryTransaction`.
- **SCD1 / SCD2 / Hybrid Dimensions (`02_ETL/Python/src/etl/dimensions/`):** `DimDate` (`4,020` rows incl. `1900`/`9999` sentinels), `DimDistributionCentre` (SCD1), `DimSupplier` (SCD1), `DimCarrier` (SCD1), `DimProduct` (SCD2 with half-open UTC intervals), `DimCustomer` (Hybrid SCD1 + SCD2 with inferred-member hydration).
- **Data Quality & Reconciliation (`02_ETL/Python/src/etl/dq/`, `reconcile.py`):** `15` staging DQ checks (incl. `>5%` core-key disappearance critical block) and **`19` mandatory source-to-DW reconciliation checks** against all `4` source `vw_*Reconciliation` views.
- **Atomic Publication & Recovery (`runner.py`, `batch.py`):**
  - All `6` dims, `5` facts, and `19` reconciliation checks share **one DW transaction** (`dw_pub_conn`), rolling back completely on any failure.
  - `BatchRun = Succeeded` and all **`14` watermarks** commit atomically in `DE_FOOD_CONTROL[_TEST]` via `ctl.usp_AdvanceWatermark` (non-regression guard Msg `53007`, ambiguous-commit reconnect probe).
  - Single-flight `sp_getapplock`, manual-only `--abandon-stale`, opt-in source `SNAPSHOT` isolation (`use_source_snapshot_isolation: false` default), and standalone 7-day staging purge (`--purge-staging`).
- **Monitoring & Alerting (`02_ETL/Python/src/etl/monitoring/alerts.py`):** Read-only `etl_health_report.py` (`0=HEALTHY`, `1=WARNING`, `2=CRITICAL`) + provider-independent `AlertDispatcher` (logging, webhook, SMTP) with persistent cross-process dedup, bounded retry, credential scrubbing, JSONL audit trail, and **external delivery disabled by default**.

---

## 5. Performance Benchmark Results (`DE_FOOD_SOURCE_BENCH_TEST`, `SIMPLE` Recovery)

| Scenario | Volume (Staged Rows) | Duration | Peak Python Mem (`tracemalloc`) | DW Log Growth | Reader Wait (`RCSI=0`, `DimProduct`) |
|---|---:|---:|---:|---:|---:|
| `1x` Initial Load | `11,993` | **`3.79s`** | `13.06 MiB` | `+11.12 MiB` | `1.51s` |
| `1x` Nightly `--full-reload` | `11,993` | **`3.29s`** | — | `+8.85 MiB` | — |
| `10x` Initial Load | `109,824` | **`23.84s`** | `49.24 MiB` | `+99.65 MiB` | `6.01s` |
| `10x` Nightly `--full-reload` | `109,824` | **`17.51s`** | — | `+80.61 MiB` | — |

*(Verified `3/3` hardened Phase 11 source `SNAPSHOT` failure-injection tests on disposable `BENCH_TEST`; `50x`/`100x` and `FULL`-recovery log measurements remain future work.)*

---

## 6. Power BI Analytics Layer (`04_PowerBI/`)

Source-controlled **Power BI Project (`.pbip` + TMDL + PBIR)** targeting `<SQL_INSTANCE>` → **`DE_FOOD_DW_TEST`** (Windows Auth, Import mode, parameterized via `pServer` / `pDatabase`, `QueryGroup: Parameters` validated with `Microsoft.PowerBI.Tabular.dll`):
- **Star Schema:** `6` dimensions + `5` facts + centralized `_Measures` (`27` DAX measures, `30` single-direction `* → 1` relationships incl. 3 role-playing delivery date relationships).
- **Verified Live Totals (`BatchID = 978`):** Sales Revenue **`LKR 23,148,227.16`** (`530` orders / `2,607` lines) · Purchase Value **`LKR 114,999,512.20`** (`216` POs) · Receipt Qty **`73,620.6`** · Inventory Txns **`3,559`** (`Inbound 73,349.6` / `Outbound 11,340.0`) · In-Full **`83.47%`** · On-Time & OTIF **`0.00%`** *(synthetic timestamp limitation)* · Unknown OTIF **`434` lines (`17.24%`)**.

### Dashboard Screenshot Gallery

#### Executive Overview
![Executive Overview](07_Documentation/PublicRelease/images/executive-overview.png)

#### Sales Analytics
![Sales Analytics](07_Documentation/PublicRelease/images/sales-analytics.png)

#### Procurement Analytics
![Procurement Analytics](07_Documentation/PublicRelease/images/procurement-analytics.png)

#### Logistics and OTIF
![Logistics and OTIF](07_Documentation/PublicRelease/images/logistics-otif.png)

#### Inventory Analytics
![Inventory Analytics](07_Documentation/PublicRelease/images/inventory-analytics.png)

*(Note: All five screenshots above are real captures from Power BI Desktop `2.161.851.0` connected to `DE_FOOD_DW_TEST` `BatchID = 978` prior to reloading the final QA edits in `_Measures.tmdl` and `report.json` — refresh and optionally recapture in Power BI Desktop to show `0.00%` OTIF, `KEEPFILTERS` breakdown, dropdown slicers, and unclipped KPI cards.)*

---

## 7. Local Installation & Execution

**Prerequisites:** Windows 11/Server, Python 3.12, SQL Server 2025 Developer (Windows Auth), [Microsoft ODBC Driver 18 for SQL Server](https://learn.microsoft.com/en-us/sql/connect/odbc/download-odbc-driver-for-sql-server), and Power BI Desktop (for `.pbip`).

```powershell
# 1. Clone and install Python dependencies
Set-Location "<REPO_ROOT>"
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt

# 2. Optional config overrides (Windows Auth default; alerting disabled by default)
Copy-Item 02_ETL\Python\config\.env.example 02_ETL\Python\config\.env

# 3. Offline CI-safe unit tests (97 tests — NO SQL Server required)
.\.venv\Scripts\python.exe -m pytest 06_Tests/Unit -v

# 4. Controlled TEST full load (populates DE_FOOD_DW_TEST for Power BI)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --full-reload

# 5. Read-only health report
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env test --format text

# 6. Validate Power BI PBIP/TMDL using Power BI Desktop's bundled Microsoft parser
.\04_PowerBI\Documentation\validate_pbip.ps1
```

*(Note: Running `pytest 06_Tests/Integration/etl` resets `DE_FOOD_DW_TEST` on teardown — re-run step 4 afterward to repopulate Power BI.)*

---

## 8. Limitations & Future Improvements

1. **Physical hard deletes unsupported (`ADR-008`):** Upsert-only fact loaders block reconciliation if a loaded fact row is physically deleted in source. *Future:* SQL Server Change Tracking (`SYS_CHANGE_OPERATION = 'D'`).
2. **Late commits beyond `300s` lookback (`ADR-007`):** Non-reconciled attribute updates drift silently until the next successful nightly `--full-reload`. *Future:* Commit-ordered Change Tracking.
3. **Synthetic `SML02` delivery timestamp artifact:** `usp_ConfirmDelivery` stamped `DeliveredAtUtc` (`Dec 30–31 2026`) against historical `PlannedDeliveryDate` (`Jul–Dec 2026`), yielding `0.00%` On-Time / OTIF on `SML02`.
4. **`FULL`-recovery backup gap (`D-07`):** All four production-style DBs lack automated transaction-log (`L`) and differential (`I`) backups.
5. **Scale coverage:** Benchmarks cover `1x`/`10x` on `SIMPLE` recovery only; `50x`/`100x` and `FULL`-recovery log growth remain future work.
6. **Public repo items pending owner confirmation:** Optional Git commit-history author email rewrite (`31` older commits carry personal Gmail; future commits now use GitHub noreply). Root `LICENSE` (`MIT`, 2027) is now added.

---

## 9. Documentation Map

- **Architecture & ADRs:** [DW_ARCHITECTURE.md](07_Documentation/Architecture/DW_ARCHITECTURE.md) · [ETL_DESIGN.md](07_Documentation/Architecture/ETL_DESIGN.md) · [ADRs 001–011](07_Documentation/Architecture/adr/)
- **Power BI:** [DAX Reference](04_PowerBI/Documentation/DAX_MEASURES_REFERENCE.md) · [Data Model Diagram](04_PowerBI/Documentation/DATA_MODEL_DIAGRAM.md) · [Connection & Refresh Guide](04_PowerBI/Documentation/CONNECTION_AND_REFRESH_GUIDE.md) · [SQL Validation Queries](04_PowerBI/Documentation/SQL_VALIDATION_QUERIES.sql)
- **Operations & Runbooks:** [End-to-End Diagnostic](07_Documentation/Runbooks/END_TO_END_DATA_FLOW_DIAGNOSTIC.md) · [Rerun & Recovery](07_Documentation/Runbooks/ETL_RERUN_AND_RECOVERY_RUNBOOK.md) · [Backup & DR](07_Documentation/Runbooks/BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md) · [Operational Handover](07_Documentation/Runbooks/OPERATIONAL_HANDOVER_PACK.md)
- **Release & Security Governance:** [Deployment Package](05_Deployment/Production/DEPLOYMENT_PACKAGE.md) · [Go/No-Go Checklist](05_Deployment/Production/PRODUCTION_GO_NO_GO_CHECKLIST.md) · [v1.0.0 Release Readiness Report](07_Documentation/PublicRelease/V1_RELEASE_READINESS_REPORT.md) · [Publication Readiness Report](07_Documentation/PublicRelease/PUBLICATION_READINESS_REPORT.md) · [Security Audit](07_Documentation/PublicRelease/PUBLIC_REPOSITORY_SECURITY_AUDIT.md) · [SECURITY.md](SECURITY.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [LICENSE](LICENSE)
