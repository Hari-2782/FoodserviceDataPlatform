# Production Decision Summary — `D-01` through `D-09`

> **Release Baseline:** `feature/phase-8b-etl-framework` @ `76ab7c794bf5787947ed8776e7f4e26cdb6ba71c` (`v1.0.0-rc1`)
> **Governance Rule:** Technical recommendations are strictly separated from human approvals. **No decision below is approved** until signed off by the accountable owner or DBA. Authoritative tracking table: [PHASE_12_DECISION_REGISTER.md](PHASE_12_DECISION_REGISTER.md).

---

## 1. Executive Decision Recommendation Matrix

| ID | Decision Area | Assigned Status | Prod Impact | Recommended Choice | Required Authority |
|---|---|---|---|---|---|
| **D-01** | Source `SNAPSHOT` isolation (`ADR-006`) | `TECHNICAL RECOMMENDATION READY` · `DBA APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Blocks Gate 2 if concurrent source writes exist | Enable `ALLOW_SNAPSHOT_ISOLATION ON` + `use_source_snapshot_isolation: true` with `tempdb` monitoring | Owner + DBA |
| **D-02** | Physical hard-delete policy (`ADR-008`) | `OWNER APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Blocks cutover until contract or delete capture chosen | Soft-delete-only source contract for v1.0 + v1.1 Change Tracking evaluation (defer cutover if hard deletes occur) | Business/App Owner |
| **D-03** | Late-committing source changes (`ADR-007`) | `TECHNICAL RECOMMENDATION READY` · `OWNER APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Determines acceptable data-freshness drift SLA | Nightly `-FullReload` interim (~1 day ceiling) + roadmap SQL Server Change Tracking for v1.1 | Business/Data Owner |
| **D-04** | External alerting destination | `OWNER APPROVAL REQUIRED` *(non-blocking for cutover; blocks alerting activation)* | External delivery stays disabled (`enabled: bool = False`) until decided | Keep disabled in dev; configure SMTP or webhook via env vars for production monitoring | Owner + IT/Ops |
| **D-05** | Operational ownership roster | `OWNER APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Blocks Gate 1 (no named approver/on-call) | Assign named individuals to Service Owner, DBA, ETL Engineer, Monitoring Owner, Change Approver | Project/Business Owner |
| **D-06** | Production maintenance window | `OWNER APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Blocks Gate 1, Gate 2, and dual scheduler activation | Designate a low-traffic daily window (≥ 90 min for cutover; separate incremental vs nightly full-reload triggers) | Business Owner + DBA |
| **D-07** | Backup, log-backup & restore policy | `DBA APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | **Active gap:** `0` log (`L`) and `0` diff (`I`) backups exist on `FULL`-recovery DBs | Fresh `FULL WITH CHECKSUM` backups, automated log-backup cadence, scratch-restore `DBCC CHECKDB` on `C:\SQL_NATIVE_BACKUPS` | DBA + Owner |
| **D-08** | Recovery & escalation ownership | `OWNER APPROVAL REQUIRED` · `DBA APPROVAL REQUIRED` · `BLOCKING PRODUCTION` | Blocks production operations (coordinated restores require explicit ownership) | Formalize runbook ownership across failed batch, source, DW, watermark, and escalation paths | Owner + DBA |
| **D-09** | Warehouse `RCSI` setting (`ADR-009`) | `TECHNICAL RECOMMENDATION READY` · `DBA APPROVAL REQUIRED` *(non-blocking)* | Minor reader wait during publication (`1.51s` @ `1x`, `6.01s` @ `10x`) | Keep `RCSI = 0` for off-peak nightly loads; revisit only if daytime BI queries experience blocking | DBA + BI Owner |

---

## 2. Detailed Evaluation (`D-01` – `D-09`)

### D-01 — Source `SNAPSHOT` Isolation (`ADR-006`)
- **Existing evidence:** On disposable `DE_FOOD_SOURCE_BENCH_TEST`, mid-extract header+line commits under `READ COMMITTED` (`rcsi=0, snap=OFF`) failed reconciliation (`BatchID=523`) and risked `X`-lock blocking / Msg `1222`. With `use_source_snapshot_isolation: true`, the same scenario passed `19/19` recon checks. Hardened `run_phase11_snapshot_failure_tests.py` passed `3/3` failure-injection scenarios (extraction, fact-load, recon failures) with `0` leaked snapshot transactions (`sys.dm_tran_active_snapshot_database_transactions` joined to `sys.dm_exec_sessions`), `0/10` duplicates, and clean recovery. Current `DE_FOOD_SOURCE_DEV` remains `rcsi=0, snap=OFF`.
- **Technical risks:** Row-versioning adds a 14-byte pointer per modified row and `tempdb` version-store pressure while the snapshot transaction stays open (`~3.5s` @ `1x`, `~23s` @ `10x`). Long-running ETL transactions on busy OLTP tables could grow `tempdb` if unmonitored. *(Independent challenge note: validated at `1x`/`10x` on disposable `BENCH_TEST` only, not under sustained `50x`–`100x` concurrent OLTP writes.)*
- **Business/operational implications:** Eliminates false batch failures and pager noise caused by normal OLTP activity during extraction/reconciliation without altering source `READ COMMITTED` reader semantics (`RCSI` stays `0`). Note: `SNAPSHOT` does **not** capture late-committing transactions older than `LookbackSeconds` (see `D-03`).
- **Options:** (a) Enable `ALLOW_SNAPSHOT_ISOLATION ON` on source DB + `use_source_snapshot_isolation: true` in `pipeline.json` with `tempdb` monitoring; (b) Keep `READ COMMITTED` (`snap=OFF`) and restrict ETL strictly to quiet/offline windows; (c) Enable `RCSI` on source DB *(not recommended — alters all OLTP reader behavior)*.
- **Recommended technical choice & reasoning:** **(a)** — smallest blast radius, proven `3/3` under failure injection, zero false recon failures from concurrent writes.
- **Required approval & impact:** Owner + DBA (`ALTER DATABASE` is never executed by ETL). **Blocks Gate 2** unless a guaranteed quiet window replaces it.
- **Pre-implementation validation:** Confirm `tempdb` free space and baseline `sys.dm_tran_version_store_space_usage`, enable on staging/test window first, run `--dry-run` + controlled load while observing snapshot transaction duration.
- **Decision statement:** *"Approve / Reject enabling `ALLOW_SNAPSHOT_ISOLATION ON` on the designated source database and setting `use_source_snapshot_isolation: true` in ETL config, with `tempdb` version-store monitoring owned by the DBA."*

### D-02 — Physical Hard-Delete Policy (`ADR-008`)
- **Existing evidence:** All five fact loaders are upsert-only (`UPDATE` + `INSERT`). Empirical Phase 11 testing proved soft deletes (`IsDeleted = 1`) propagate cleanly, whereas a physical `DELETE` on a loaded fact row fails reconciliation on **both** incremental (`BatchID=534`) and `--full-reload` (`BatchID=535`, `exp=2607, act=2608`), blocking publication indefinitely. Physical delete of core dimension rows triggers `DQ_CORE_DISAPPEAR_*` (`> 5%` critical block) without deleting `dw.Dim*` rows.
- **Technical risks:** Assuming hard deletes "cannot happen" without application enforcement or database permissions guarantees a hard ETL outage on the first accidental purge, GDPR erasure, or DBA delete.
- **Business/operational implications:** Either source applications/DBAs formally guarantee soft-delete-only for operational tables (with a manual incident/escalation path for rare deletions), or production cutover waits for commit-ordered delete capture.
- **Options:** (a) Formal soft-delete-only source contract for v1.0 + risk acceptance, scheduling delete capture for v1.1; (b) Implement SQL Server **Change Tracking** (`SYS_CHANGE_OPERATION = 'D'`, lightweight, no SQL Agent required, commit-ordered) before cutover; (c) Implement SQL Server **CDC** (heavier: SQL Agent + transaction-log coupling + retention cleanup).
- **Recommended technical choice & reasoning:** **(a)** if source owners confirm soft-delete-only today (unblocks v1.0 immediately); otherwise **(b) Change Tracking** (strictly preferable to CDC for simple delete/change key capture with lower operational overhead). Never silently assume deletes are impossible.
- **Required approval & impact:** Business/Application Owner. **Blocks production cutover** until either contract sign-off or v1.1 deferral decision is recorded.
- **Pre-implementation validation:** Audit source application code/DB permissions for `DELETE` paths on all 14 extracted tables; if (b) chosen, prototype Change Tracking retention window and `CHANGETABLE(CHANGES ...)` handling against `DE_FOOD_SOURCE_DEV` copy.
- **Decision statement:** *"Approve Option (a) soft-delete-only contract for v1.0 with formal risk acceptance that physical fact deletes block ETL publication, OR approve Option (b) defer cutover until Change Tracking delete capture is implemented."*

### D-03 — Late-Committing Source Changes Beyond `300s` Lookback (`ADR-007`)
- **Existing evidence:** `COMPOSITE_TS_PK` uses `ModifiedAtUtc` with `LookbackSeconds = 300`. Phase 11 tests proved commits at `-60s` self-heal on the next incremental run, `-600s` `INSERT` is caught by reconciliation (blocks publication until `--full-reload`), and `-600s` non-reconciled `UPDATE` (e.g., `OrderStatus`) **passes `19/19` recon silently** and drifts until a successful `--full-reload` (`3.29s` @ `1x`, `17.51s` @ `10x`, preserving SCD2 history).
- **Technical risks:** Nightly `--full-reload` bounds drift to ~24 hours only when it succeeds; consecutive nightly failures silently widen drift. Wall-clock skew on source app servers can also defeat timestamp lookbacks.
- **Business/operational implications:** Business users must confirm whether up to ~24 hours of drift on non-reconciled status/attribute columns is acceptable for v1.0 reporting.
- **Options:** (a) Nightly `-FullReload` interim control (zero source DDL changes); (b) SQL Server **Change Tracking** (commit-ordered versions, immune to long open transactions & clock skew, no Agent needed); (c) SQL Server **CDC** (captures intermediate column states too, heavier operational footprint); (d) `rowversion` + `MIN_ACTIVE_ROWVERSION()` (requires DDL changes on all mutable source tables).
- **Recommended technical choice & reasoning:** **(a)** for v1.0 cutover paired with strict alerting on nightly reload failures, and **(b) Change Tracking** as the planned v1.1 upgrade (solves **both** `D-02` hard deletes and `D-03` late commits with one mechanism).
- **Required approval & impact:** Business/Data Owner. **Blocks production cutover** until the drift SLA is accepted or Change Tracking is mandated pre-cutover.
- **Pre-implementation validation:** Monitor nightly `--full-reload` duration, DW log growth (`+80.61 MiB` @ `10x` on `SIMPLE` — measure on `FULL` recovery with log backups active), and alert on any missed/failed nightly run.
- **Decision statement:** *"Approve Option (a) nightly `--full-reload` (~24h drift ceiling on non-reconciled updates; failed reloads treated as open data-correctness incidents) for v1.0, OR approve Option (b) defer cutover until Change Tracking is implemented."*

### D-04 — External Alerting Destination
- **Existing evidence:** `02_ETL/Python/src/etl/monitoring/alerts.py` implements provider-independent `AlertDispatcher` with persistent cross-process dedup, bounded retry/backoff, credential scrubbing, JSONL audit logging, and `safe_dispatch_alert()`. Fresh check confirms **`enabled: bool = False`**. Tested with `LoggingAlertAdapter` and mocked webhook/SMTP adapters (`97/97` unit, `35/35` integration).
- **Technical risks:** Until an external destination is enabled, failures are recorded only in local logs/audit JSONL and require active polling via `etl_health_report.py`. Conversely, poorly scoped webhook/SMTP routing risks alert fatigue or leaked secrets if credentials are mismanaged.
- **Business/operational implications:** Alert destination determines who sees critical ETL failures (`BatchRun` failures, consecutive failures, stale `Running` > 60 min, DQ/recon failures, nightly reload failures) and how fast incidents are acknowledged.
- **Options:** (a) SMTP email relay (TLS + env-var credentials); (b) HTTP/Teams webhook (env-var URL, secret-scrubbed); (c) Remain local-log-only until post-cutover operational phase.
- **Recommended technical choice & reasoning:** Keep disabled (`ETL_ALERTS_ENABLED=false`) during initial Gate 1/2 cutover (actively watched by operator), then enable **(a) SMTP** or **(b) webhook** via environment variables only (never Git) once owner provides endpoint and recipient list. *(Independent challenge note: local-only logging is **not** adequate for unattended scheduled operation — `D-04` blocks Gate 4.)*
- **Required approval & impact:** Owner + IT/Ops. **Non-blocking for Gate 1/2**, **blocking for unattended scheduled production operation**.
- **Pre-implementation validation:** Verify env-var secret storage, send one explicitly approved synthetic test alert, confirm dedup suppression and audit-log scrubbing.
- **Decision statement:** *"Select alerting channel (SMTP / webhook / log-only interim), supply the owner-managed recipient/endpoint configuration mechanism (outside Git), and separately authorize enabling `ETL_ALERTS_ENABLED=true`."*

### D-05 — Operational Ownership Roster
- **Existing evidence:** [OPERATIONAL_HANDOVER_PACK.md](../Runbooks/OPERATIONAL_HANDOVER_PACK.md) defines the role matrix with all slots currently `*TBD*`. Zero names are assumed or invented.
- **Technical risks:** Unassigned ownership creates ambiguity during production failures, unapproved ad-hoc fixes (e.g., unsafe manual deletes or bypassing reconciliation), and missed log backups.
- **Business/operational implications:** Required for accountable change approval (`APPROVE PRODUCTION`), incident escalation, backup maintenance, and business KPI disputes (e.g., `UnknownOTIFPct` threshold > 20%/30%).
- **Options:** Assign named primary (and ideally backup) individuals across: (1) **Service / Business Data Owner**, (2) **SQL Server DBA**, (3) **ETL Operations Engineer**, (4) **Monitoring & Alerting Owner**, (5) **Change Approver**.
- **Recommended technical choice & reasoning:** Complete the named roster in `OPERATIONAL_HANDOVER_PACK.md` **before Gate 1**.
- **Required approval & impact:** Project / Business Owner. **Blocks Gate 1.**
- **Pre-implementation validation:** Confirm every named person has required least-privilege access (no shared `sa`/`sysadmin` runtime usage) and acknowledged runbook links.
- **Decision statement:** *"Confirm named primary (and backup) owners for Service/Business Data Owner, DBA, ETL Operations Engineer, Monitoring Owner, and Change Approver."*

### D-06 — Production Maintenance Window
- **Existing evidence:** Benchmark timings (`SIMPLE` recovery): `1x` initial `3.79s` / full reload `3.29s`; `10x` initial `23.84s` / full reload `17.51s`. Migration `001` is metadata-only (`<1s` schema lock). Pre-cutover backups (`18.12 + 8.12 + 7.11 MB` currently) and scratch-restore `DBCC CHECKDB` finish in minutes at current scale. `0` scheduled tasks are currently registered.
- **Technical risks:** Running cutover, backups, or nightly `-FullReload` during peak OLTP/BI hours increases lock contention (`RCSI=0` blocks readers up to `6.01s` @ `10x`) and complicates rollback if live writes occur mid-cutover.
- **Business/operational implications:** Window must align with `Asia/Colombo` business-day cutover (used by `DimDate` / `FactDelivery` OTIF comparisons) and leave headroom for backups + verification + rollback.
- **Options:** Define (a) One-time **Cutover Window** (estimated ≥ 90 min headroom for fresh backups, `DBCC CHECKDB`, Gate 1, Gate 2, and rollback buffer — **not yet empirically timed on `FULL`-recovery DBs**), (b) **Daily Incremental Trigger** schedule, and (c) **Nightly `-FullReload` Trigger** schedule (non-overlapping with incremental; `MultipleInstances = IgnoreNew` + `sp_getapplock`). *(Note: `scheduled_etl_wrapper.ps1` intentionally never passes `--allow-production-writes`, so unattended production scheduling also requires an approved non-interactive write-policy design.)*
- **Recommended technical choice & reasoning:** Keep **distinct non-overlapping schedules** per [Scheduler/README.md](../../05_Deployment/Scheduler/README.md); no specific wall-clock time is treated as approved here.
- **Required approval & impact:** Business Owner + DBA. **Blocks Gate 1/2 execution and dual scheduling activation.**
- **Pre-implementation validation:** Confirm no competing SQL backups, antivirus scans, or BI refresh jobs overlap the chosen window.
- **Decision statement:** *"Approve the exact one-time cutover window (date/time + timezone + blackout dates) and the separate daily incremental and nightly `-FullReload` schedules."*

### D-07 — Backup, Log-Backup & Disaster Recovery Policy
- **Existing evidence (freshly verified from `msdb.dbo.backupset`):**
  - `DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, and `DE_FOOD_CONTROL` are all **`FULL` recovery**.
  - **Only `FULL` (`type='D'`) backups exist** (`6`, `6`, `2`, `8` respectively; `15` `.bak` files in `C:\SQL_NATIVE_BACKUPS`). **`0` transaction-log (`type='L'`) and `0` differential (`type='I'`) backups exist.**
  - `DE_FOOD_SOURCE_DEV` log space has crept upward with no log truncation (**`42.42% → 42.71% → 43.00%`**, currently `30.95 / 71.99 MB`).
  - Latest Phase 8A post-deploy `FULL WITH CHECKSUM` backups (`backup_set_id = 21/22/23`, `2026-12-31 18:04`) passed `RESTORE VERIFYONLY`, **but are historical baseline backups**, do **not** prove current recoverability, and lack a scratch-restore `DBCC CHECKDB`. (`DE_FOOD_SOURCE` last `FULL`: `2026-12-31 16:11:13`.)
  - `C:` has **`238.09 GB` free**; `D:` and removable `E:` remain excluded due to prior I/O errors.
- **Technical risks:** Without scheduled transaction-log backups on `FULL`-recovery databases, logs grow unboundedly until disk exhaustion halts OLTP/ETL writes, and point-in-time recovery is impossible. Unrestored backups provide unverified recoverability.
- **Business/operational implications:** Defines real achievable RPO/RTO and disk/off-host storage costs (note: `C:\SQL_NATIVE_BACKUPS` shares the same host disk — off-host/cloud copy policy is strongly advised for true DR).
- **Options:** Confirm RPO/RTO targets, automated `FULL` + differential (optional) + **transaction-log backup cadence**, retention period, off-host copy location, and scratch-restore `DBCC CHECKDB` cadence (see proposed defaults in [BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md](../Runbooks/BACKUP_AND_DISASTER_RECOVERY_RUNBOOK.md)).
- **Recommended technical choice & reasoning:** Implement automated **transaction-log backups** (e.g., hourly or 15-min on `FULL`-recovery DBs) + daily `FULL WITH CHECKSUM` on `C:\SQL_NATIVE_BACKUPS` + off-host copy + fresh cutover backups and scratch-restore `DBCC CHECKDB = 0 errors` **before Gate 1**.
- **Required approval & impact:** DBA + Owner. **Blocks Gate 1.**
- **Pre-implementation validation:** Complete every step in [PRODUCTION_GO_NO_GO_CHECKLIST.md](../../05_Deployment/Production/PRODUCTION_GO_NO_GO_CHECKLIST.md) §2 (Backup & Recovery Readiness).
- **Decision statement:** *"Approve RPO/RTO targets, automated `FULL` + transaction-log backup cadence on `FULL`-recovery databases, retention policy, off-host DR storage target, and authorize fresh pre-cutover backups + scratch-restore `DBCC CHECKDB`."*

### D-08 — Recovery & Escalation Ownership
- **Existing evidence:** [ETL_RERUN_AND_RECOVERY_RUNBOOK.md](../Runbooks/ETL_RERUN_AND_RECOVERY_RUNBOOK.md) documents safe retry (`new BatchID`), atomic rollback, manual-only `--abandon-stale` for `"DW published, control finalisation pending"`, and coordinated `DE_FOOD_DW` + `DE_FOOD_CONTROL` restore rules.
- **Technical risks:** Restoring `DW` without `CONTROL` (or vice versa) breaks `BatchID` / watermark consistency. Automatically running `--abandon-stale` risks corrupting active runs if a lock is misread.
- **Business/operational implications:** Clear separation of duties prevents accidental data loss during incidents and establishes response SLAs.
- **Responsibility split (roles, unassigned until `D-05`):**
  - *Failed batch retry / triage:* ETL Operations Engineer.
  - *Source DB recovery / corruption / `tempdb`:* SQL Server DBA.
  - *Warehouse & Control coordinated restore:* SQL Server DBA (with ETL Engineer verifying `--full-reload` parity).
  - *Watermark / stale-batch abandonment (`--abandon-stale`):* ETL Operations Engineer after verifying zero active `sp_getapplock` holders, approved by Service Owner when production is affected.
  - *Escalation path & SLA:* Service Owner → Change Approver (for rollback/restore decisions).
- **Required approval & impact:** Owner + DBA. **Blocks Gate 1.**
- **Pre-implementation validation:** Tabletop walkthrough of `"DW published, control finalisation pending"` and coordinated `DW` + `CONTROL` restore sequence.
- **Decision statement:** *"Approve the five-area recovery responsibility split (failed batch, source, DW, watermark/stale-batch, escalation) and SLA expectations, mapped to the named roster in `D-05`."*

### D-09 — Warehouse `RCSI` Setting (`ADR-009`)
- **Existing evidence:** `DE_FOOD_DW` and `DE_FOOD_DW_TEST` both run with `RCSI = 0` (`is_read_committed_snapshot_on = 0`). Atomic publication (`dw_pub_conn`) holds locks across 6 dims + 5 facts + 19 recon checks, blocking a concurrent `READ COMMITTED` reader for `1.51s` (`1x`) / `6.01s` (`10x`) on `DimProduct` and `0.40s` / `0.87s` on `FactSales`.
- **Technical risks:** Enabling `RCSI = 1` adds `tempdb` version-store overhead and changes database-wide read behavior on `DE_FOOD_DW` (requires exclusive DB access to flip `ALTER DATABASE`). Leaving `RCSI = 0` causes short reader waits only during publication.
- **Business/operational implications:** Negligible impact for off-peak nightly loads; potentially noticeable (`~6s+` at `10x` and higher as data grows) if interactive BI dashboards query `DE_FOOD_DW` during daytime incremental loads.
- **Options:** (a) Keep `RCSI = 0` (off-peak loads); (b) Enable `READ_COMMITTED_SNAPSHOT ON` on `DE_FOOD_DW` (separate DBA maintenance change, with `tempdb` monitoring).
- **Recommended technical choice & reasoning:** **(a) Keep `RCSI = 0`** for v1.0 initial deployment; monitor BI query wait stats (`LCK_M_S`) and revisit `(b)` only if daytime blocking violates BI UX expectations.
- **Required approval & impact:** DBA + BI Owner. **Non-blocking** for initial production deployment.
- **Pre-implementation validation:** If `(b)` is later approved, test on `DE_FOOD_DW_TEST` / staging copy first, measure `tempdb` version store during `--full-reload`, and verify zero unexpected BI plan regressions.
- **Decision statement:** *"Approve keeping `RCSI = 0` on `DE_FOOD_DW` for v1.0 (revisit based on observed BI wait stats), OR schedule a separate DBA-approved change window to enable `READ_COMMITTED_SNAPSHOT ON`."*
