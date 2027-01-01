# Enterprise Data Warehouse Architecture (`DE_FOOD_DW` & `DE_FOOD_CONTROL`)

- **Status:** Foundation & ETL implemented and verified on `TEST` (`feature/phase-8b-etl-framework`); **production ETL execution pending approval**
- **Active SQL Server Instance:** `localhost\DEPROJECT_RE` (Windows Authentication only, SQL Server 2025 Developer)
- **Source database (active extraction target):** `DE_FOOD_SOURCE_DEV` (`ONLINE`, `FULL` recovery, `rcsi=0, snap=OFF`, read-only for ETL; `DE_FOOD_SOURCE` permanently blocked)
- **Warehouse database:** `DE_FOOD_DW` (foundation deployed, `0` fact rows; `FactDelivery.ShortQuantity` migration `001` pending) / `DE_FOOD_DW_TEST` (migration `001` applied, verified)
- **Control database:** `DE_FOOD_CONTROL` (`ctl.Pipeline=1, ctl.Watermark=14, ctl.BatchRun=0`) / `DE_FOOD_CONTROL_TEST` (isolated test target)
- **Related documents:** [DIMENSIONAL_MODEL.md](DIMENSIONAL_MODEL.md), [SOURCE_TO_TARGET_MAPPING.md](SOURCE_TO_TARGET_MAPPING.md), [ETL_DESIGN.md](ETL_DESIGN.md), [PHASE_12_PLAN.md](PHASE_12_PLAN.md), [ADR-001](adr/ADR-001-dw-control-separation.md)–[ADR-011](adr/ADR-011-factdelivery-otif-semantics.md)

---

## 1. Purpose & Scope

This document defines the target Phase 4 enterprise Data Warehouse (DW) architecture for GlobalFood Distribution (`FoodserviceDataPlatform`). It covers database separation, schema layering, physical storage and resource sizing for the local 16 GB RAM SQL Server 2025 Developer host, security/operational boundaries, and deferred capabilities.

> **Implementation status:** Warehouse (`stg`/`dw`/`mart`) and Control (`ctl`) foundations are deployed and verified on `DE_FOOD_DW`/`DE_FOOD_CONTROL` and `*_TEST`. The Python ETL framework is implemented and verified on `TEST` (`85` unit + `32` live integration tests passing). Production ETL load, `ShortQuantity` migration `001` on `DE_FOOD_DW`, external alerting, and scheduled tasks await explicit approval.

### In Scope (Phase 4)
- Three-database separation: operational source (`DE_FOOD_SOURCE_DEV`), control/audit (`DE_FOOD_CONTROL`), and analytical warehouse (`DE_FOOD_DW`).
- Schemas: `ctl` in `DE_FOOD_CONTROL`; `stg`, `dw`, and reporting-layer `mart` (Phase 4.6) in `DE_FOOD_DW`.
- Six conformed dimensions (`DimDate`, `DimProduct`, `DimCustomer`, `DimSupplier`, `DimDistributionCentre`, `DimCarrier`).
- Five Phase 4 transactional/event facts (`FactSales`, `FactPurchase`, `FactPurchaseReceipt`, `FactInventoryTransaction`, `FactDelivery`), plus one **deferred** periodic snapshot fact (`FactInventoryDailySnapshot`) documented in the target architecture.
- Python-driven hybrid incremental ETL with staged `UPDATE` + `INSERT`, DQ quarantine, reconciliation, and restartable batch control.

### Explicitly Deferred
- Physical implementation of `dw.FactInventoryDailySnapshot` (deferred to a later phase).
- SQL Server Change Tracking / CDC activation (currently `change_tracking_enabled = 0` on all 5 databases).
- Clustered Columnstore Indexes (CCI) and table partitioning (rowstore first; see [ADR-004](adr/ADR-004-rowstore-before-columnstore.md)).
- SSIS package orchestration, Airflow/Kafka/Spark, and Power BI/SSRS dashboards (Phase 5+).
- Automated stock adjustments/transfers data generation (tables exist with `0` rows in source).

---

## 2. Verified Current Environment (Phase 4.1 Discovery — Historical)

> **Historical note:** The table below preserves the Phase 4.1 discovery baseline on the former `localhost\DEPROJECT` instance (`E:\SQL_NATIVE_BACKUPS\`, empty `DE_FOOD_DW`/`DE_FOOD_CONTROL`). The active environment is now **`localhost\DEPROJECT_RE`** (Windows Authentication only, backups on `C:\SQL_NATIVE_BACKUPS\`, foundation deployed on `DE_FOOD_DW` and `DE_FOOD_CONTROL`, `DE_FOOD_DW_TEST`/`DE_FOOD_CONTROL_TEST` isolated for ETL testing, and `DE_FOOD_SOURCE_DEV` at `2,607` sales order lines).

| Property | Verified Value |
|---|---|
| SQL Server Edition / Build | `Microsoft SQL Server 2025 (RTM-GDR) (KB5136058) - 17.0.1165.4 (X64)` |
| Instance / Auth | `localhost\DEPROJECT` (Windows Authentication, Shared Memory, ODBC Driver 18) |
| Host RAM / SQL Server Max Memory | `16 GB` host RAM / `max server memory (MB) = 5120` (**5 GB cap**) |
| Parallelism Settings | `MAXDOP = 8`, `cost threshold for parallelism = 5` (default) |
| Compatibility Level / Recovery | `170` / `FULL` across all 5 `DE_FOOD_*` databases |
| `DE_FOOD_SOURCE_DEV` State | `ONLINE`, `16,677` rows (22 tables, 4 reconciliation views, 3 SPs), `log_reuse_wait_desc = LOG_BACKUP`, data `17.13 / 72.00 MB`, log `40.02 / 71.99 MB`, `D:\` free `689.87 GB` |
| `DE_FOOD_DW` State | `ONLINE`, **0** custom schemas / **0** user objects, data `3.25 / 512.00 MB`, log `1.14 / 256.00 MB` |
| `DE_FOOD_CONTROL` State | `ONLINE`, **0** custom schemas / **0** user objects, data `3.25 / 128.00 MB`, log `1.05 / 64.00 MB` |
| Latest Backups (`E:\SQL_NATIVE_BACKUPS\`) | `DE_FOOD_SOURCE_DEV_PRE_SML01_FULL.bak` (non-copy-only `FULL`, `13.08 MB`, `2026-12-30 23:22:37`); `DE_FOOD_DW_FULL.bak` (`COPY_ONLY`, `5.08 MB`); `DE_FOOD_CONTROL_FULL.bak` (`COPY_ONLY`, `5.08 MB`) |
| Python Virtual Environment | Python 3.12 (`.venv`): `pandas 3.1.2`, `numpy 2.6.0`, `pyarrow 27.0.0`, `pydantic 2.14.4`, `pyodbc 5.5.0`, `SQLAlchemy 2.1.10`, `python-dotenv 1.2.5`, `pytest 9.2.0` |

---

## 3. Target Logical Architecture

```mermaid
flowchart LR
    subgraph SRC["Operational Source (DE_FOOD_SOURCE_DEV)"]
        CORE["core.* (5 tables)"]
        PROC["procurement.* (4 tables)"]
        INV["inventory.* (6 tables)"]
        SALES["sales.* (2 tables)"]
        LOG["logistics.* (5 tables)"]
        SVIEW["4 Reconciliation Views"]
    end

    subgraph PY["Python ETL Engine (02_ETL/Python/src/etl)"]
        EXT["Extractor (Hybrid Watermark + Hash)"]
        DQ["DQ Validator & Quarantine Router"]
        TR["SCD1/SCD2 & Fact Loader"]
        REC["Reconciliation Runner"]
    end

    subgraph CTL["Control DB (DE_FOOD_CONTROL)"]
        CPIPE["ctl.Pipeline"]
        CBATCH["ctl.BatchRun"]
        CWM["ctl.Watermark"]
        CDQ["ctl.DataQualityResult"]
        CQUAR["ctl.RejectQuarantine"]
    end

    subgraph DW["Warehouse DB (DE_FOOD_DW)"]
        STG["stg.* (Landing Tables)"]
        DWD["dw.Dim* (6 Conformed Dims)"]
        DWF["dw.Fact* (5 Active + 1 Deferred)"]
        MART["mart.vw_* (Semantic Views)"]
    end

    BI["Power BI / SSRS (Phase 5+)"]

    CORE --> EXT
    PROC --> EXT
    INV --> EXT
    SALES --> EXT
    LOG --> EXT
    SVIEW --> REC

    EXT --> STG
    CWM <--> EXT
    CBATCH <--> PY
    CPIPE --> CBATCH

    STG --> DQ
    DQ --> CDQ
    DQ --> CQUAR
    DQ --> TR

    TR --> DWD
    TR --> DWF
    DWD --> MART
    DWF --> MART
    MART --> BI
    DWF --> REC
    REC --> CDQ
```

---

## 4. Database & Schema Separation

See [ADR-001](adr/ADR-001-dw-control-separation.md) for full rationale.

| Database | Schema | Purpose | Retention & Mutability |
|---|---|---|---|
| `DE_FOOD_SOURCE_DEV` | `core`, `procurement`, `inventory`, `sales`, `logistics`, `staging` | Operational source simulation (`16,677` rows: `20` `TEST-` + `801` `SMK01` + `15,856` `SML01`). | **Read-only** for ETL. Never modified by DW jobs. |
| `DE_FOOD_CONTROL` | `ctl` | Orchestration registry (`Pipeline`), execution ledger (`BatchRun`), incremental watermarks (`Watermark`), DQ outcomes (`DataQualityResult`), quarantined bad/missing records (`RejectQuarantine`). | Persistent audit history. Survives DW table reloads/rebuilds. |
| `DE_FOOD_DW` | `stg` | Exact-type landing mirrors of source extracts plus `BatchID`, `ExtractedAtUtc`, `RowHash`, `SourceDatabase`. | Truncated/cleared per successful batch (or retained for last N failed batches for debugging). |
| `DE_FOOD_DW` | `dw` | Conformed Kimball dimensions and fact tables (clustered rowstore PKs + targeted NC indexes + unique natural-key constraints). | Persistent analytical store. |
| `DE_FOOD_DW` | `mart` | BI-facing star-schema views decoupling Power BI/SSRS from physical column evolution *(Phase 4.6)*. | Read-only views. |

### Proposed `DE_FOOD_CONTROL` Tables (`ctl.*`)
1. `ctl.Pipeline` — `PipelineID`, `PipelineName` (`UNIQUE`), `TargetLayer`, `SourceDatabase`, `IsEnabled`, `Notes`, `CreatedAtUtc`.
2. `ctl.BatchRun` — `BatchID BIGINT IDENTITY`, `PipelineID`, `RunGuid UNIQUEIDENTIFIER`, `TargetDatabase`, `Status` (`RUNNING`/`SUCCEEDED`/`FAILED`/`QUARANTINED`/`PARTIAL`), `StartedAtUtc`, `EndedAtUtc`, `RowsExtracted`, `RowsStaged`, `RowsInserted`, `RowsUpdated`, `RowsRejected`, `ErrorMessage`, `HostName`, `ExecutedBy`.
3. `ctl.Watermark` — `WatermarkID`, `SourceDatabase`, `SourceTable` (`UNIQUE` pair), `Strategy` (`FULL_HASH`/`COMPOSITE_TS_PK`/`MONOTONIC_PK`), `PrimaryWatermarkCol`, `SecondaryKeyCol`, `LastWatermarkUtc`, `LastSecondaryKey BIGINT`, `LookbackSeconds INT`, `LastBatchID`, `UpdatedAtUtc`.
4. `ctl.DataQualityResult` — `ResultID BIGINT IDENTITY`, `BatchID`, `RuleCode`, `RuleName`, `TargetObject`, `Severity` (`INFO`/`WARNING`/`ERROR`/`CRITICAL`), `ExpectedValue`, `ActualValue`, `Passed BIT`, `Details`, `CheckedAtUtc`.
5. `ctl.RejectQuarantine` — `QuarantineID BIGINT IDENTITY`, `BatchID`, `SourceTable`, `BusinessKey`, `IssueType` (`DQ_VIOLATION`/`CORE_DISAPPEARANCE`/`ORPHAN_FK`/`DUPLICATE_KEY`/`LATE_ARRIVING`), `Reason`, `PayloadJson NVARCHAR(MAX)`, `ResolutionStatus` (`OPEN`/`RESOLVED`/`IGNORED`), `CreatedAtUtc`, `ResolvedAtUtc`.

---

## 5. Operational & Resource Design (16 GB RAM Host)

- **Memory budgeting:** SQL Server is capped at **`5120 MB` (5 GB)**, leaving headroom for Windows 11, VS Code, Power BI Desktop, and Python ETL processes. ETL extracts MUST stream/chunk (`10,000–25,000` rows/chunk) rather than loading full multi-million-row tables into a single `pandas` DataFrame.
- **Storage layout:** Current `DE_FOOD_DW` (`512 MB` data / `256 MB` log) and `DE_FOOD_CONTROL` (`128 MB` data / `64 MB` log) allocations comfortably absorb both current `16,677` rows (`< 15 MB`) and initial `medium`-scale benchmarks without immediate autogrowth. Volume `D:\` has `689.87 GB` free.
- **Indexing & columnstore policy:** Phase 4 uses **clustered rowstore** indexes exclusively because rowgroup sizes are far below the `102,400`-row minimum for efficient Clustered Columnstore (`CCI`). Re-evaluate `CCI` and partitioning only after measured growth to `500K–1M+` / `10M+` rows (see [ADR-004](adr/ADR-004-rowstore-before-columnstore.md)).
- **Source backup / log hygiene:** `DE_FOOD_SOURCE_DEV` currently shows `log_reuse_wait_desc = LOG_BACKUP` (`40.02 / 71.99 MB`). Under `FULL` recovery, schedule routine `BACKUP LOG` operations before running larger `medium`/`large` synthetic datasets, and take non-copy-only `FULL` baselines of `DE_FOOD_DW` and `DE_FOOD_CONTROL` once Phase 4.2B DDL is deployed.
- **Database safety gates:** Reuse the explicit target-database verification pattern established in `src/datagen/db.py`: ETL writes are restricted exclusively to `DE_FOOD_DW` and `DE_FOOD_CONTROL`, and extraction is read-only against `DE_FOOD_SOURCE_DEV` (`DE_FOOD_SOURCE` strictly blocked).

---

## 6. Security & Access-Control Boundaries (Target)

| Principal / Role | `DE_FOOD_SOURCE_DEV` | `DE_FOOD_CONTROL` | `DE_FOOD_DW` |
|---|---|---|---|
| `etl_reader` (extract) | `SELECT` on operational schemas & 4 views | None | None |
| `etl_writer` (load) | None | `SELECT`/`INSERT`/`UPDATE` on `ctl.*` (no `DELETE`/`TRUNCATE` on audit tables) | `SELECT`/`INSERT`/`UPDATE`/`TRUNCATE` on `stg.*`; `SELECT`/`INSERT`/`UPDATE` on `dw.*` |
| `bi_reader` (Power BI / SSRS) | None | None | `SELECT` on `mart.*` (and `dw.*` only if needed) |

*(Local development currently executes under Windows Authentication; least-privilege database roles are documented for enterprise parity and optional Phase 6 hardening.)*

---

## 7. Known Risks & Unresolved Assumptions

1. **Lack of `ModifiedAtUtc` / `RowVer` / `IsDeleted` on `core.*` tables:** Addressed via full extract + SHA-256 `RowHash` diff and quarantine on disappearance (no automatic deletion). Hard deletes in `core.*` would trigger `CORE_DISAPPEARANCE` quarantine alerts requiring human review.
2. **No historical source change log prior to first DW load:** Initial SCD2 load seeds `EffectiveFromUtc = '1900-01-01T00:00:00.000'` for baseline `core.Product` and `core.Customer` rows so historical sales/purchase event dates match cleanly.
3. **Simulated `DE_FOOD_SOURCE_DEV` clock vs real wall-clock:** Synthetic `OrderDate` / `ReceiptDate` values span historical months (`2026-07`–`2026-12`) while `CreatedAtUtc` / `ModifiedAtUtc` reflect insert time — SCD2 lookup uses business-event dates, which requires careful handling for baseline vs post-baseline attribute changes (documented in [DIMENSIONAL_MODEL.md](DIMENSIONAL_MODEL.md)).
4. **Historical `Error 823` / OS Error `21` on `D:\SQLData`:** Current `ERRORLOG` is clean; avoid Windows Modern Standby sleep during bulk ETL loads.
5. **Non-copy-only backups for `DE_FOOD_DW` & `DE_FOOD_CONTROL`:** Both currently only have empty `COPY_ONLY` backups; take non-copy-only baselines after Phase 4.2B DDL deployment.
6. **`DE_FOOD_SOURCE` vs `DE_FOOD_SOURCE_DEV`:** Phase 4 extracts strictly from `DE_FOOD_SOURCE_DEV`. Promotion of ETL pointing to `DE_FOOD_SOURCE` requires a separate future decision.
