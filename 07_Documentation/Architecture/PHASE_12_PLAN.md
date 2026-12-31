# Phase 12 Plan — Production Readiness (PLAN ONLY — NOT APPROVED, NOT EXECUTED)

- **Status:** Draft for review. No task in this document has been executed. Production migration and production ETL execution remain **unapproved**.
- **Baseline:** branch `feature/phase-8b-etl-framework` (Phase 11 closed at commit `f964dda`), `localhost\DEPROJECT_RE`, Windows Authentication.
- **Evidence base:** Phase 11 benchmarks (1x, 10x), concurrency experiments, snapshot failure tests, ADR `SOURCE_ISOLATION_AND_LATE_COMMIT_DECISION.md`, runbook `ETL_RERUN_AND_RECOVERY_RUNBOOK.md`.

---

## A. Objectives and Acceptance Criteria

| Area | Objective | Measurable acceptance criteria |
|---|---|---|
| **Production migration readiness** | Promote the ETL to `DE_FOOD_DW` / `DE_FOOD_CONTROL` behind explicit gates | (1) Signed approval recorded for every gate in section D. (2) Pre-migration full backups of all affected databases exist, `WITH CHECKSUM`, `RESTORE VERIFYONLY` passes, and a **test restore** to a scratch name passes `DBCC CHECKDB` with 0 errors. (3) Schema/permission scripts deploy twice with identical results (idempotent) and the verifiers report 0 drift. (4) Rollback rehearsed end-to-end on TEST with timings recorded. |
| **Source consistency & change capture** | Remove false reconciliation failures and bound late-commit drift | (1) Decision recorded (ADR) on snapshot isolation (approved/declined) with `tempdb` version-store headroom measured. (2) If approved: with the flag on, 0 false reconciliation failures across the 5 concurrency scenarios already defined in Phase 11, plus 3 failure scenarios leave 0 open snapshot transactions. (3) Late-commit capture option chosen and documented; if not implemented, the maximum documented staleness window is stated (~1 day via nightly reload). |
| **Hard-delete handling (policy gate)** | Prevent silent or unapproved handling of hard deletes | (1) Owner signs off on the Phase 12 policy: either enforce soft-delete-only (`IsDeleted = 1`) on source tables with formal risk acceptance, **or** defer production cutover until the future hard-delete capture phase (§E) is implemented and passes reconciliation tests. (2) Core-dimension disappearance (> 5%) continues to block. (3) No manual warehouse deletion procedure is added to the runbook. |
| **ETL scheduling & operational recovery** | Reliable unattended operation | (1) Daily incremental + nightly full-reload tasks defined, registered only after approval. (2) Overlap test: second launch exits `5`, no data change. (3) Kill-after-DW-commit recovery test passes (already automated). (4) Documented, rehearsed procedure for each exit code (`1`–`5`, `124`). (5) Operational owner and on-call named. |
| **Reconciliation & data quality** | Keep publication gated by reconciliation | (1) 19/19 reconciliation checks pass on the controlled initial load and on 7 consecutive scheduled days. (2) DQ blocking rules unchanged or changed only via reviewed diff. (3) Unknown-OTIF percentage within the existing threshold (≤ 30% critical). |
| **Monitoring & alerting** | Failures are noticed | (1) `etl_health_report.py` exit codes (0/1/2) wired to an alert channel approved by the owner. (2) Alerts exist for: failed batch, stale `Running` batch, 2 consecutive failures, watermark lag > 26 h, failed nightly reload, log-file/disk and transaction-log thresholds. (3) Each alert exercised once by deliberate fault on TEST. |
| **Documentation & architecture** | Complete, reviewable handover | All items in section C merged and reviewed; no document references `NOT READY` for items that are now ready, and none claims capabilities that are not implemented. |
| **Performance & capacity** | Known operating envelope | (1) 1x and 10x results (existing) retained as the baseline. (2) Production data volume estimate and growth projection documented. (3) Transaction-log sizing and backup cadence for `FULL`-recovery `DE_FOOD_DW`/`DE_FOOD_CONTROL` documented and tested (log does not exceed 70% during the controlled initial load). (4) Initial-load and nightly-reload durations fit inside the approved maintenance window with ≥ 2x headroom. |

---

## B. Known Limitations (carried into Phase 12, stated explicitly)

1. **Physical hard deletes are unsupported.** A hard-deleted, previously loaded fact row leaves an orphan; reconciliation fails on incremental **and** full reload, blocking publication until an approved delete-handling mechanism exists.
2. **Late updates beyond the extraction lookback (300 s) depend on a successful full reload.** Until it succeeds the warehouse may be wrong for up to ~1 day; longer if the reload fails.
3. **Snapshot isolation is opt-in** (`use_source_snapshot_isolation`, default `false`) and requires controlled source-database configuration (`ALLOW_SNAPSHOT_ISOLATION ON`) that the ETL never applies itself.
4. **Scheduling is not registered.** No Windows scheduled task exists.
5. **Production migration and production ETL execution remain unapproved.**
6. **Benchmark evidence covers 1x and 10x only**, not 50x or 100x. Capacity conclusions beyond 10x are extrapolation.
7. Unknown `-1` surrogate keys on never-re-extracted historical facts persist until a full reload (runbook §9).
8. Warehouse and control benchmarks used `SIMPLE`-recovery TEST databases; `FULL`-recovery log behaviour is unmeasured.

---

## C. Documentation Tasks

1. **README** — architecture overview, prerequisites, environment/config (`pipeline.json`, allow-lists, Windows auth), how to run offline tests and TEST integration tests, safety gates, directory map.
2. **`ETL_DESIGN.md` refresh** — update the stale Phase 4.2A status (`NOT YET IMPLEMENTED`), correct config path separation (`src/etl/config.py` vs datagen `settings.py`), update flat module names to actual subpackages, document single-transaction atomic DW publication (`runner.py`), and reflect `FactDelivery.ShortQuantity` deployment status (`DE_FOOD_DW_TEST` vs pending `DE_FOOD_DW`).
3. **Runbooks** — consolidate `ETL_RERUN_AND_RECOVERY_RUNBOOK.md` (exit codes, stale batch, DW-published/control-pending state, full reload, hard-delete and staleness limitations); add migration/rollback and alert-response runbooks.
4. **Architecture diagram** (to be added to `DW_ARCHITECTURE.md`):

```mermaid
flowchart LR
    SRC[("Source DB\n(read-only)")] -->|"extract (chunked; optional SNAPSHOT txn)"| STG["stg.* staging\n(BatchID-scoped, retained)"]
    STG --> DQ["Staging DQ +\nCore disappearance gate"]
    DQ --> PUB
    subgraph PUB["Atomic DW publication (one transaction)"]
        DIM["Dimensions\nSCD1 / SCD2 / Hybrid"] --> FACT["Facts x5"] --> REC["Reconciliation\n19 checks"]
    end
    REC -->|"commit only if all pass"| DW[("DW dw.*")]
    SRC -.->|"reconcile (same snapshot if enabled)"| REC
    PUB --> FIN["Atomic control finalisation\nBatchRun + 14 watermarks"]
    FIN --> CTL[("Control ctl.*\nBatchRun, Watermark, DQ, Quarantine")]
    CTL --> MON["Health report / alerts\n(wrapper, exit codes)"]
    SCHED["Scheduler wrapper\n(incremental + nightly -FullReload)"] --> FIN
```

5. **ADR updates** — new ADR for source snapshot isolation (decision, `tempdb` cost, opt-in rationale, failure behaviour verified in Phase 11); new ADR for delete capture and late-commit capture (options: Change Tracking, CDC, `rowversion`, nightly reload); update ADR-002 (hybrid incremental extraction) to reference both.
6. **Data dictionary / mapping** — confirm `SOURCE_TO_TARGET_MAPPING.md` matches the deployed schema (including nullable `FactDelivery.ShortQuantity`).

---

## D. Production Migration Plan (gated; NOTHING here is executed or pre-approved)

Each step requires the named approval **before** it starts. Any unexpected result stops the migration and returns to the owner.

| # | Step | Actions | Required approval |
|---|---|---|---|
| 1 | **Pre-migration review & approvals** | Freeze scope; review diff since the last production-deployed commit; confirm Phase 12 acceptance criteria met on TEST; named owner, DBA, and approver identified; maintenance window agreed; communicate change. | **Project owner** written approval + **DBA** sign-off |
| 2 | **Verified backups & restore test** | `FULL` backups `WITH CHECKSUM` (new filenames, not copy-only) to `C:\SQL_NATIVE_BACKUPS` (do not use removable `E:` or historically faulty `D:`) of `DE_FOOD_DW`, `DE_FOOD_CONTROL`, `DE_FOOD_SOURCE_DEV`; `RESTORE VERIFYONLY`; restore each to scratch names; `DBCC CHECKDB`; record sizes, times, file paths; confirm log-backup chain for `FULL` databases. | **DBA** sign-off on restore evidence |
| 3 | **Schema & permissions migration** | Re-verify the deployed schema against the verifiers (`verify_control_schema.sql`, `verify_warehouse_schema.sql`); **apply the additive `FactDelivery.ShortQuantity` nullable migration (`4e6c80b`, currently on `DE_FOOD_DW_TEST` only) to `DE_FOOD_DW`**; apply only reviewed, idempotent scripts; permissions per least-privilege role scripts (no `sysadmin`/`db_owner`/`db_ddladmin` at runtime); no SQL logins/passwords created without separate approval. | **DBA** + **owner** approval of exact script list and SHA-256 |
| 4 | **Configuration & environment validation** | Confirm `--env dev` targets `DE_FOOD_SOURCE_DEV`→`DE_FOOD_DW`/`DE_FOOD_CONTROL`; allow-lists exact; `use_source_snapshot_isolation` value per ADR; `--allow-production-writes` supplied only by an authorised operator for the controlled run, never by the scheduler; `--dry-run` passes. | **Owner** approval |
| 5 | **Controlled initial load** | One manual run in the maintenance window; monitor log growth, duration, blocking; stop on any anomaly. | **Owner** go/no-go immediately before execution |
| 6 | **Reconciliation & acceptance checks** | 19/19 reconciliation checks; row counts vs source; SCD2 integrity; sentinel rows; DQ/quarantine review; unknown-OTIF within threshold; idempotent re-run produces 0 changes; compare against acceptance table (§A). | **Owner + data steward** acceptance sign-off |
| 7 | **Scheduling & monitoring activation** | Register **separate** tasks with distinct `-TaskName` values and non-overlapping `-StartTime` windows (because `register_etl_scheduled_task.ps1` defaults to `FoodserviceDataPlatform_ETL_Daily`) — e.g. incremental (`FoodserviceDataPlatform_ETL_Incremental`) and nightly `-FullReload` (`FoodserviceDataPlatform_ETL_NightlyFullReload`); enable alerts; one supervised scheduled cycle. | **Owner** explicit scheduling approval (separate from step 5) |
| 8 | **Post-deployment verification** | 7-day observation; health report; alert drill; documented handover to operational owner. | **Owner** closure approval |

### Rollback procedures
- **Before step 5 (no production data loaded):** abort; remove registered tasks if any; schema changes reverted by the reviewed rollback scripts or restore of the step-2 backups.
- **After a failed or rejected initial load:** the DW publication is atomic, so a failed batch leaves no `dw.*` change and watermarks are held; retry with a new `BatchID` after root-cause fix. If a committed load is rejected, restore `DE_FOOD_DW` **and** `DE_FOOD_CONTROL` together from the step-2 backups (they must remain mutually consistent); never restore one without the other.
- **Database restoration considerations:** restore to a new name first and swap only with DBA approval; for `FULL` recovery, take a tail-log backup before any restore over a live database; keep the pre-migration backups until closure.
- **Watermark recovery:** watermarks advance only in the atomic control finalisation. After a restore of `DE_FOOD_CONTROL`, run `--full-reload` once to re-establish correct state; after a "DW published, control finalisation pending" crash follow runbook §4 (`--abandon-stale`, operator-initiated only).
- **Partial-failure handling:** exit-code table in runbook §1; stale `Running` batches are never auto-abandoned; failed batches retained with staging for forensics; staging purge only via the separate command.
- **Operational ownership:** named service owner (accountable), DBA (backups/restore/permissions), ETL engineer (runbook and fixes), approver (go/no-go). To be filled before step 1.

---

## E. Explicit Future Work (not Phase 12 implementation tasks)

- SQL Server **Change Tracking** evaluation (versus CDC and `rowversion`/`MIN_ACTIVE_ROWVERSION()`).
- Reliable **physical hard-delete capture**.
- **50x and 100x** performance benchmarks.
- **Production-scale capacity and transaction-log planning** (including `FULL`-recovery log behaviour and backup cadence).

## F. Open Decisions Needed From the Owner

1. Approve or decline source snapshot isolation (and the controlled source configuration change it needs).
2. Select the delete/late-commit capture direction (or accept the documented ~1-day staleness window).
3. Name the operational owner, alert channel, and maintenance window.
