# Owner & DBA Approval Meeting Pack — FoodserviceDataPlatform `v1.0.0-rc1`

- **Current Status:** **`PRODUCTION READINESS BLOCKED` (`NO-GO`)** — Engineering and release-candidate verification are complete; production deployment remains blocked until required decisions and recovery evidence below are obtained.
- **Baseline:** `feature/phase-8b-etl-framework` @ `8b08dbd018f400a8552db1e52e91d017a85642e7` (`97/97` unit, `35/35` live `TEST` integration, `10/10` SHA-256 manifest, `0` real secrets).
- **Meeting Rule:** **No decision below is approved.** Leave fields blank until authorized. Full details: [OWNER_DECISION_REQUESTS.md](../../07_Documentation/Architecture/OWNER_DECISION_REQUESTS.md) · [PRODUCTION_DECISION_SUMMARY.md](../../07_Documentation/Architecture/PRODUCTION_DECISION_SUMMARY.md) · [PRODUCTION_GO_NO_GO_CHECKLIST.md](PRODUCTION_GO_NO_GO_CHECKLIST.md).

---

## Agenda Priority Overview

| Priority Group | Decisions | Gate Impact |
|---|---|---|
| **Priority 1 — Blocking Production (7)** | `D-07` *(Critical)*, `D-05`, `D-08`, `D-01`, `D-02`, `D-03`, `D-06` | Must close before Gate 1 (Migration `001`) / Gate 2 (Initial ETL Load) |
| **Priority 2 — Non-Blocking for Initial Cutover (2)** | `D-04`, `D-09` | `D-04` blocks unattended scheduling (Gate 4); `D-09` is optimization only |

---

## Priority 1 — Blocking Production Decisions

### D-07 — Backup, Log-Backup & Disaster Recovery Policy *(CRITICAL)*
- **In plain words:** All four production-style databases (`DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, `DE_FOOD_CONTROL`) are configured for full point-in-time recovery (`FULL`), **but have `0` transaction-log backups and `0` differential backups**. `DE_FOOD_SOURCE_DEV`'s log has already grown from `42.42% → 42.71% → 43.00%` (`30.95 / 71.99 MB`) with no truncation. Existing `FULL` backups (`backup_set_id = 21/22/23`) are historical baselines, not verified cutover backups.
- **Recommended choice:** Authorize fresh `FULL WITH CHECKSUM` backups on `C:\SQL_NATIVE_BACKUPS`, an automated `BACKUP LOG` schedule (plus optional `DIFF`), off-host backup retention, backup-failure alerting, and a scratch-restore `DBCC CHECKDB = 0 errors` **before Gate 1**.
- **Risk of accepting:** Additional storage and backup-job automation overhead.
- **Risk of rejecting:** Transaction logs eventually fill the disk and halt database writes; zero point-in-time recovery; single-host disk failure could lose both databases and local backups.
- **Approving role:** SQL Server DBA + Service Owner *(Blocks Gate 1)*.
- **Evidence needed before implementation:** Completed 10-item DBA Backup & Recovery Checklist in [PRODUCTION_GO_NO_GO_CHECKLIST.md](PRODUCTION_GO_NO_GO_CHECKLIST.md) §2 (new `backup_set_id` values, `RESTORE VERIFYONLY`, `DBCC CHECKDB = 0 errors`, active log-truncation verification, measured recovery time, off-host target).
- **Decision:** `[ ] APPROVE`  `[ ] REJECT`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`  Notes/RPO/RTO: `__________________`

---

### D-05 — Operational Ownership Roster
- **In plain words:** Before making any production change, named people (ideally primary + backup) must be accountable for operating, backing up, approving, and supporting the platform. All slots in `OPERATIONAL_HANDOVER_PACK.md` are currently unassigned (`TBD`).
- **Recommended choice:** Assign all five roles prior to Gate 1: **Service / Business Data Owner**, **SQL Server DBA**, **ETL Operations Engineer**, **Monitoring Owner**, and **Change Approver**.
- **Risk of accepting:** Minimal (formal accountability only).
- **Risk of rejecting:** No accountable approver for `APPROVE PRODUCTION`, unmanaged incidents, unsafe ad-hoc SQL fixes, or missed backup failures.
- **Approving role:** Project / Business Owner *(Blocks Gate 1)*.
- **Evidence needed before implementation:** Completed roster table with contact/escalation channels and confirmed least-privilege access (no shared `sa`/`sysadmin` runtime accounts).
- **Decision:** `[ ] APPROVE`  `[ ] REJECT`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

### D-08 — Recovery & Escalation Ownership
- **In plain words:** The warehouse (`DE_FOOD_DW`) and control database (`DE_FOOD_CONTROL`) must stay synchronized. Restoring one without the other breaks watermarks and causes duplicate or missing data. Clear rules are needed for who handles each failure type and when to escalate.
- **Recommended choice:** Adopt the five-area split mapped to the `D-05` roster: (1) failed batch retry → ETL Engineer; (2) source DB / `tempdb` recovery → DBA; (3) coordinated `DW` + `CONTROL` restore → DBA (with ETL parity check); (4) watermark / manual `--abandon-stale` → ETL Engineer (zero active locks verified + Service Owner approval in prod); (5) escalation → Service Owner → Change Approver.
- **Risk of accepting:** Requires a short pre-cutover walkthrough to confirm handoffs.
- **Risk of rejecting:** Ambiguous outage ownership, prolonged downtime, or corrupted watermark/warehouse state during recovery.
- **Approving role:** Service Owner + SQL Server DBA *(Blocks Gate 1)*.
- **Evidence needed before implementation:** Role mapping tied to `D-05` names, agreed response SLAs, and a recorded tabletop walkthrough of `"DW published, control finalisation pending"`.
- **Decision:** `[ ] APPROVE`  `[ ] REJECT`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

### D-01 — Source `SNAPSHOT` Isolation (`ADR-006`)
- **In plain words:** When users/apps update source orders while the ETL is reading them, normal `READ COMMITTED` locking can block the load or trigger false reconciliation failures. Enabling opt-in `SNAPSHOT` gives the ETL one consistent point-in-time read without blocking operational writers.
- **Recommended choice:** Enable `ALLOW_SNAPSHOT_ISOLATION ON` on the source database and set `use_source_snapshot_isolation: true` in ETL config, with DBA `tempdb` version-store monitoring (unless ETL is guaranteed to run only in zero-writer offline windows).
- **Risk of accepting:** Uses extra `tempdb` space (14-byte row-version pointer per modified row) while ETL runs; validated at `1x`/`10x` on disposable `BENCH_TEST` only, not sustained `50x`–`100x` OLTP load.
- **Risk of rejecting:** False reconciliation failures, wasted retries, lock blocking, and SQL Msg `1222` whenever source writes overlap ETL.
- **Approving role:** SQL Server DBA + Service Owner *(Blocks Gate 2 unless zero-writer window guaranteed)*.
- **Evidence needed before implementation:** `tempdb` free space check, baseline `sys.dm_tran_version_store_space_usage`, and approved DBA change ticket (ETL never runs `ALTER DATABASE`).
- **Decision:** `[ ] APPROVE`  `[ ] REJECT`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

### D-02 — Physical Hard-Delete Policy (`ADR-008`)
- **In plain words:** The ETL updates and inserts rows but never deletes them from warehouse fact tables. If someone permanently deletes a row from the source system (instead of marking it deleted with `IsDeleted = 1`), warehouse reconciliation will **fail and block all future loads** until handled manually.
- **Recommended choice:** Adopt a **soft-delete-only source contract for v1.0 ONLY IF verified by a source-code/permission audit** (and plan SQL Server Change Tracking delete capture for v1.1). Otherwise, **defer v1.0 cutover until Change Tracking is built**.
- **Risk of accepting (soft-delete contract):** Any accidental physical `DELETE`, archive purge, or GDPR erasure halts ETL publication until escalated and resolved.
- **Risk of rejecting (build Change Tracking first):** Delays v1.0 cutover for design, implementation, and testing.
- **Approving role:** Business / Application Owner *(Blocks Gate 1/2)*.
- **Evidence needed before implementation:** Written audit of source application code and DB permissions confirming zero physical `DELETE` paths on all 14 extracted tables (or Change Tracking design approval).
- **Decision:** `[ ] APPROVE (Soft-Delete v1.0)`  `[ ] REJECT (Defer for Change Tracking)`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

### D-03 — Late-Committing Source Changes (`ADR-007`)
- **In plain words:** Normal incremental loads look back `300s` (`5 min`). If a slow source transaction commits later than 5 minutes after starting and only changes a non-total column (like `OrderStatus`), incremental runs silently pass reconciliation and show stale status values until the next full reload.
- **Recommended choice:** Pair incremental loads with a **nightly `--full-reload` for v1.0** (~24-hour maximum drift when succeeding; failed reloads treated as open data-correctness incidents), and roadmap **Change Tracking for v1.1** (solves both `D-02` and `D-03` together).
- **Risk of accepting:** Up to ~24 hours of silent attribute drift (longer if nightly reload fails); source clock skew can affect timestamp lookbacks.
- **Risk of rejecting:** Delays v1.0 cutover pending commit-ordered Change Tracking implementation.
- **Approving role:** Business / Data Owner *(Blocks Gate 2)*.
- **Evidence needed before implementation:** Written business acceptance of the ~24h drift SLA and operational rule treating any failed nightly reload as an open data-correctness incident.
- **Decision:** `[ ] APPROVE (Nightly Full Reload v1.0)`  `[ ] REJECT (Defer for Change Tracking)`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

### D-06 — Production Maintenance Window & Scheduling Model
- **In plain words:** We need an agreed low-traffic window for the first cutover (migration, backups, verification, initial load, rollback buffer) and non-overlapping daily schedules for ongoing incremental and nightly full-reload runs. Existing `06:00`/`02:00` times in templates are **illustrative only**, and `scheduled_etl_wrapper.ps1` intentionally never passes `--allow-production-writes`.
- **Recommended choice:** Approve a cutover window (**estimated** ≥ 90 min — refine once `FULL`-recovery backup/`DBCC` timings are measured) plus distinct non-overlapping incremental and nightly `-FullReload` triggers, and approve the target-environment non-interactive write-policy design before Gate 4.
- **Risk of accepting an unverified window:** Cutover or reload colliding with peak OLTP/BI queries or SQL maintenance jobs.
- **Risk of rejecting:** No authorized slot to execute Gate 1, Gate 2, or recurring loads.
- **Approving role:** Business Owner + SQL Server DBA *(Blocks Gate 1/2 and Gate 4)*.
- **Evidence needed before implementation:** Calendar window (date, time, timezone, blackout dates), check for zero overlapping SQL/BI jobs, and approved scheduling execution policy.
- **Decision:** `[ ] APPROVE`  `[ ] REJECT`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`  Window/TZ: `__________________`

---

## Priority 2 — Non-Blocking for Initial Cutover

### D-04 — External Alerting Destination
- **In plain words:** Built-in alerting (`alerts.py`) is **disabled by default** (`enabled: bool = False`). Failures are written only to local logs unless an approved email (SMTP) or webhook endpoint is enabled. Local logs are fine during an operator-watched cutover, **but not for unattended daily operation**.
- **Recommended choice:** Keep disabled during watched Gate 1/2 cutover; configure **SMTP or webhook** (credentials in env vars only, never Git) before enabling unattended scheduling (Gate 4).
- **Risk of accepting (log-only temporarily):** Unnoticed failures unless someone checks `etl_health_report.py` manually.
- **Risk of rejecting / premature enablement:** Alert noise or credential mishandling if configured before endpoints/owners are approved.
- **Approving role:** Service Owner + IT / Ops *(Non-blocking for Gate 1/2; **blocks Gate 4 unattended scheduling**)*.
- **Evidence needed before implementation:** Approved channel & recipient list, secret storage path outside Git, and one approved synthetic test alert verification.
- **Decision:** `[ ] APPROVE (SMTP/Webhook for Gate 3)`  `[ ] REJECT (Log-Only — Hold Gate 4)`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Channel: `__________________`

---

### D-09 — Warehouse `RCSI` Setting (`ADR-009`)
- **In plain words:** During atomic warehouse publication, BI readers wait briefly (`1.51s` @ `1x`, `6.01s` @ `10x` on `DimProduct`) because `READ_COMMITTED_SNAPSHOT` (`RCSI`) is off (`0`) on `DE_FOOD_DW`. Turning `RCSI` on removes reader waits at the cost of extra `tempdb` usage and a database-wide setting change.
- **Recommended choice:** **Keep `RCSI = 0`** for v1.0 off-peak loads; monitor `LCK_M_S` waits for 30 days and revisit only if daytime BI queries experience noticeable blocking.
- **Risk of accepting (`RCSI = 0`):** Brief reader waits (`~6s+`) if heavy daytime BI dashboards overlap full reloads past `10x` scale.
- **Risk of rejecting (enabling `RCSI = 1`):** Extra `tempdb` version-store overhead and exclusive DB access required during cutover.
- **Approving role:** SQL Server DBA + BI Owner *(Non-blocking)*.
- **Evidence needed before implementation:** Post-cutover BI concurrency / `LCK_M_S` wait baseline if revisiting.
- **Decision:** `[ ] APPROVE (Keep RCSI=0)`  `[ ] REJECT (Schedule RCSI=1 Change)`  `[ ] DEFER` — Approver: `__________________`  Date: `__________`  Ref/Ticket: `__________`

---

## Separate Production Execution Gates *(After Required Decisions Above Close)*

| Gate | Scope | Current Status |
|---|---|---|
| **Gate 1** | `APPROVE PRODUCTION` — Execute `001_warehouse_factdelivery_shortqty_nullable.sql` on `DE_FOOD_DW` | **BLOCKED** |
| **Gate 2** | `APPROVE PRODUCTION` — Initial ETL load (`--env dev --allow-production-writes`) | **BLOCKED** |
| **Gate 3** | Enable external alerting (`ETL_ALERTS_ENABLED=true`) | **BLOCKED** |
| **Gate 4** | Register dual scheduled tasks (+ approved non-interactive write-policy model) | **BLOCKED** |
| **Gate 5** | Git push / merge to `main` / tag `v1.0.0` | **PENDING APPROVAL** |
