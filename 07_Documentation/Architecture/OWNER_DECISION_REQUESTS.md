# Owner & DBA Decision Requests — FoodserviceDataPlatform `v1.0.0-rc1`

> **Purpose:** Concise, copy-ready decision sheet for the formal Production Go/No-Go meeting.
> **Baseline:** `feature/phase-8b-etl-framework` @ `76ab7c794bf5787947ed8776e7f4e26cdb6ba71c`
> **Rule:** **No decision below is approved.** Do not fill in names, dates, or signatures until actually authorized. Full technical analysis: [PRODUCTION_DECISION_SUMMARY.md](PRODUCTION_DECISION_SUMMARY.md).

---

### D-01 — Source `SNAPSHOT` Isolation (`ADR-006`)
- **Decision question:** Authorize enabling `ALLOW_SNAPSHOT_ISOLATION ON` on the source database and setting `use_source_snapshot_isolation: true` in ETL config?
- **Recommended answer:** **YES (with `tempdb` version-store monitoring)** — unless ETL is guaranteed to run only in zero-writer offline windows.
- **Technical justification:** Eliminates mid-extract header/line reconciliation failures, `X`-lock blocking, and Msg `1222` without changing source `RCSI` (`0`). Verified `3/3` under failure injection (`0` leaked txns).
- **Risks of accepting:** 14-byte row-version pointer + `tempdb` version-store growth if long transactions overlap; tested at `1x`/`10x` on `BENCH_TEST` only (not `50x`–`100x` OLTP).
- **Risks of rejecting:** False recon failures, wasted retries, and reader blocking whenever source writes overlap ETL.
- **Approving role:** SQL Server DBA + Service Owner.
- **Required evidence:** `tempdb` free space + baseline `sys.dm_tran_version_store_space_usage` + DBA change ticket.
- **Blocks production?** **Yes** (Gate 2, unless quiet-window guarantee documented).
- **Approval wording:** `APPROVE D-01: Enable ALLOW_SNAPSHOT_ISOLATION ON on <SOURCE_DB> and use_source_snapshot_isolation=true with DBA tempdb monitoring.`
- **Rejection wording:** `REJECT D-01: Keep snap=OFF; ETL restricted to verified zero-writer quiet window.`

---

### D-02 — Physical Hard-Delete Policy (`ADR-008`)
- **Decision question:** Accept a formal soft-delete-only source contract for v1.0, or defer cutover until commit-ordered delete capture (e.g., Change Tracking) is built?
- **Recommended answer:** **Soft-delete-only ONLY IF verified by source app audit**; otherwise **defer cutover for Change Tracking (`SYS_CHANGE_OPERATION = 'D'`)**.
- **Technical justification:** Fact loaders are upsert-only; physical `DELETE` fails reconciliation on both incremental and `--full-reload` (`exp=2607, act=2608`). Do **not** assume hard deletes are impossible without source evidence.
- **Risks of accepting (soft-delete contract):** Any unapproved/accidental `DELETE` or GDPR purge halts ETL publication until manual escalation & fix.
- **Risks of rejecting (defer for Change Tracking):** Delays v1.0 cutover for Change Tracking implementation and testing.
- **Approving role:** Business / Application Owner.
- **Required evidence:** Written audit of source app code & DB permissions confirming no physical `DELETE` paths on the 14 extracted tables (or Change Tracking design approval).
- **Blocks production?** **Yes** (Gate 1/2).
- **Approval wording:** `APPROVE D-02 (Option A): Soft-delete-only source contract verified for v1.0; schedule Change Tracking delete capture for v1.1.`
- **Rejection wording:** `REJECT D-02 (Option A): Defer v1.0 cutover until Change Tracking delete capture is implemented and verified.`

---

### D-03 — Late-Committing Source Changes (`ADR-007`)
- **Decision question:** Accept nightly `--full-reload` (~24h drift ceiling on non-reconciled updates) for v1.0, or defer cutover for SQL Server Change Tracking?
- **Recommended answer:** **Nightly `--full-reload` for v1.0** + roadmap **Change Tracking for v1.1** (solves `D-02` + `D-03` together).
- **Technical justification:** Late `UPDATE` beyond `300s` lookback on non-reconciled columns (e.g., `OrderStatus`) passes `19/19` recon silently until the next successful `--full-reload` (`3.29s` @ `1x`, `17.51s` @ `10x`).
- **Risks of accepting:** Up to ~24h silent attribute drift (wider if nightly reload fails); clock skew can also defeat timestamp lookbacks.
- **Risks of rejecting:** Delays v1.0 cutover pending Change Tracking build and source DB enablement.
- **Approving role:** Business / Data Owner.
- **Required evidence:** Written acceptance of ~24h non-reconciled drift SLA + alert rule treating failed nightly reload as an open data-correctness incident.
- **Blocks production?** **Yes** (Gate 2).
- **Approval wording:** `APPROVE D-03 (Option A): Accept nightly --full-reload (~24h ceiling) for v1.0; failed reloads treated as data-correctness incidents; roadmap Change Tracking for v1.1.`
- **Rejection wording:** `REJECT D-03 (Option A): Defer v1.0 cutover until commit-ordered Change Tracking is implemented.`

---

### D-04 — External Alerting Destination
- **Decision question:** Which external alert channel (SMTP / webhook / interim log-only) will be used for production monitoring?
- **Recommended answer:** Keep **disabled during watched Gate 1/2 cutover**, then enable **SMTP or webhook** (credentials via env vars only) **before unattended scheduled operation**.
- **Technical justification:** `alerts.py` has persistent dedup, retries, secret scrubbing, and audit logging, and defaults strictly to `enabled: bool = False`. Local-only logging is **not** sufficient for unattended operation.
- **Risks of accepting (log-only):** Silent failures go unnoticed unless someone manually runs `etl_health_report.py`.
- **Risks of rejecting / enabling unvetted endpoint:** Alert noise or credential-handling mistakes if configured prematurely.
- **Approving role:** Service Owner + IT / Ops.
- **Required evidence:** Approved endpoint/recipient list, secret storage path (outside Git), and one approved synthetic test alert verification.
- **Blocks production?** **No** for watched Gate 1/2 cutover · **Yes** for unattended Gate 4 scheduling.
- **Approval wording:** `APPROVE D-04: Configure <SMTP/WEBHOOK> alerting via env vars for Gate 3; keep disabled during watched Gate 1/2.`
- **Rejection wording:** `REJECT D-04: Remain local-log-only; unattended scheduling stays suspended until external alerting is approved.`

---

### D-05 — Operational Ownership Roster
- **Decision question:** Who are the named primary (and backup) owners for Service/Data Owner, SQL Server DBA, ETL Engineer, Monitoring Owner, and Change Approver?
- **Recommended answer:** Assign all **five named roles** in `OPERATIONAL_HANDOVER_PACK.md` prior to Gate 1.
- **Technical justification:** Prevents unowned incidents, unsafe ad-hoc SQL fixes, and unmonitored backups/logs.
- **Risks of accepting incomplete roster / rejecting:** No accountable approver for `APPROVE PRODUCTION`, backups, or incident escalation.
- **Approving role:** Project / Business Owner.
- **Required evidence:** Completed roster table with contact/escalation channels and confirmed least-privilege access.
- **Blocks production?** **Yes** (Gate 1).
- **Approval wording:** `APPROVE D-05: Confirm named roster attached in OPERATIONAL_HANDOVER_PACK.md.`
- **Rejection wording:** `REJECT D-05: Hold Gate 1 until all five operational roles are assigned.`

---

### D-06 — Production Maintenance Window & Scheduling Model
- **Decision question:** What exact cutover window (date, time, timezone, blackout dates) and non-overlapping daily schedules are approved?
- **Recommended answer:** Reserve a low-traffic window (**estimated** ≥ 90 min for first cutover; refine once `FULL`-recovery backup/`DBCC` timings are measured) plus distinct incremental and nightly `-FullReload` triggers.
- **Technical justification:** Benchmarks cover only `1x`/`10x` ETL runtime on `SIMPLE` recovery (`3.79s`–`23.84s`); `FULL` backup, scratch-restore `DBCC CHECKDB`, and `FULL`-recovery log growth timings are unmeasured. Note: `scheduled_etl_wrapper.ps1` intentionally never passes `--allow-production-writes` — unattended production scheduling also requires an approved non-interactive write-policy design.
- **Risks of accepting unverified window:** Cutover or reload colliding with peak OLTP/BI queries or SQL maintenance jobs.
- **Risks of rejecting:** No authorized time slot for Gate 1, Gate 2, or scheduled operation.
- **Approving role:** Business Owner + DBA.
- **Required evidence:** Calendar window, blackout dates, confirmation of zero overlapping SQL/BI jobs, and target-environment scheduling policy.
- **Blocks production?** **Yes** (Gate 1/2 & Gate 4).
- **Approval wording:** `APPROVE D-06: Cutover window <DATE/TIME TZ>; incremental <SCHEDULE>; nightly full reload <SCHEDULE>; blackout dates <DATES>.`
- **Rejection wording:** `REJECT D-06: Hold Gate 1/2 and Gate 4 until an operational window is approved.`

---

### D-07 — Backup, Log-Backup & Disaster Recovery Policy *(CRITICAL)*
- **Decision question:** Authorize RPO/RTO targets, automated `FULL` + differential (optional) + **transaction-log backup cadence**, off-host retention, backup-failure alerting, and fresh pre-cutover backups + scratch-restore `DBCC CHECKDB`?
- **Recommended answer:** **YES — Mandatory before Gate 1.**
- **Technical justification:** Live `msdb.dbo.backupset` shows **`0` transaction-log (`L`) and `0` differential (`I`) backups** across all four `FULL`-recovery DBs; `DE_FOOD_SOURCE_DEV` log crept **`42.42% → 42.71% → 43.00%`** (`30.95 / 71.99 MB`). Historical `backup_set_id = 21/22/23` do **not** prove current recovery readiness.
- **Risks of accepting:** Storage and automation overhead for log backups and off-host copy.
- **Risks of rejecting:** Unbounded log growth halting DB writes, zero point-in-time recovery, and single-host backup loss risk (`C:` only).
- **Approving role:** SQL Server DBA + Service Owner.
- **Required evidence:** Completed 10-item DBA Backup & Recovery Checklist in `PRODUCTION_GO_NO_GO_CHECKLIST.md` §2 (including new `backup_set_id` values, `DBCC CHECKDB = 0 errors`, measured recovery time, and log-backup job evidence).
- **Blocks production?** **Yes** (Gate 1 — **critical blocker**).
- **Approval wording:** `APPROVE D-07: RPO=<RPO>, RTO=<RTO>, FULL=<CADENCE>, DIFF=<CADENCE/NONE>, LOG=<CADENCE>, retention=<DAYS>, off-host=<TARGET>, backup-failure alert=<CHANNEL>; authorize fresh cutover backups + scratch-restore DBCC CHECKDB.`
- **Rejection wording:** `REJECT D-07: Block Gate 1 until FULL-recovery log backups, off-host retention, and verified scratch restore are established.`

---

### D-08 — Recovery & Escalation Ownership
- **Decision question:** Confirm role ownership and escalation SLA across: (1) failed batch triage/retry, (2) source DB recovery, (3) coordinated `DW` + `CONTROL` restore, (4) watermark / manual `--abandon-stale`, (5) executive escalation?
- **Recommended answer:** Adopt the five-area split in `PRODUCTION_DECISION_SUMMARY.md` §2 mapped to the named `D-05` roster, plus run a tabletop walkthrough before cutover.
- **Technical justification:** Restoring `DW` without `CONTROL` breaks `BatchID`/watermark consistency; unsafe `--abandon-stale` risks active runs.
- **Risks of accepting without drill:** Untested handoff steps slow recovery under real outage pressure.
- **Risks of rejecting:** Ambiguous outage ownership and extended downtime.
- **Approving role:** Service Owner + SQL Server DBA.
- **Required evidence:** Signed role mapping + recorded tabletop check of `"DW published, control finalisation pending"`.
- **Blocks production?** **Yes** (Gate 1).
- **Approval wording:** `APPROVE D-08: Adopt five-area recovery split mapped to D-05 roster with escalation SLA <SLA>.`
- **Rejection wording:** `REJECT D-08: Hold Gate 1 until recovery ownership and escalation SLAs are defined.`

---

### D-09 — Warehouse `RCSI` Setting (`ADR-009`)
- **Decision question:** Keep `RCSI = 0` on `DE_FOOD_DW` for v1.0, or schedule a separate DBA change to enable `READ_COMMITTED_SNAPSHOT ON`?
- **Recommended answer:** **Keep `RCSI = 0`** for v1.0 off-peak loads; monitor `LCK_M_S` waits and revisit if daytime BI concurrency grows.
- **Technical justification:** Observed blocking under `RCSI = 0` is brief (`1.51s` @ `1x`, `6.01s` @ `10x` on `DimProduct`; `0.40s`/`0.87s` on `FactSales`), with zero `tempdb` version-store cost.
- **Risks of accepting (`RCSI = 0`):** Noticeable reader waits (`6s+`) if heavy daytime BI dashboards overlap full reloads as data scales past `10x`.
- **Risks of rejecting (enabling `RCSI = 1`):** `tempdb` version-store load and database-wide read-behavior change requiring exclusive access to enable.
- **Approving role:** SQL Server DBA + BI Owner.
- **Required evidence:** BI query concurrency profile / `LCK_M_S` wait baseline post-cutover if revisiting.
- **Blocks production?** **No.**
- **Approval wording:** `APPROVE D-09: Keep RCSI=0 on DE_FOOD_DW for v1.0; review wait stats after 30 days.`
- **Rejection wording:** `REJECT D-09: Schedule separate tested change window to enable RCSI=1 on DE_FOOD_DW.`

---

## Blank Sign-Off Table *(Do Not Pre-Fill)*

| Decision | Outcome (`APPROVE` / `REJECT` / `DEFER`) | Approver Name & Role | Date | Evidence / Ticket Ref |
|---|---|---|---|---|
| `D-01` | | | | |
| `D-02` | | | | |
| `D-03` | | | | |
| `D-04` | | | | |
| `D-05` | | | | |
| `D-06` | | | | |
| `D-07` | | | | |
| `D-08` | | | | |
| `D-09` | | | | |
