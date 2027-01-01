# Public Repository Security Audit — FoodserviceDataPlatform

- **Audit Date:** `2027-01-01`
- **Scope:** All `202` tracked files + `508` reachable Git history blobs (`41` commits) + untracked `05_Deployment/Production/APPROVAL_MEETING_PACK.md`
- **Baseline:** `feature/phase-8b-etl-framework` @ `8b08dbd018f400a8552db1e52e91d017a85642e7`
- **Verdict:** **`PASS` on credentials/secrets & data privacy · `HIGH` on historical author email · `MEDIUM` on local host/path metadata.**

---

## 1. Secret & Credential Scan (Tracked Files + Full Git History)

| Check | Tracked Files (`202`) | Git History (`508` blobs) | Classification |
|---|---|---|---|
| Private keys (`RSA`/`EC`/`OPENSSH`/`DSA`) | `0` hits | `0` hits | **PASS** |
| GitHub / AWS tokens (`ghp_`, `github_pat_`, `AKIA`) | `0` hits | `0` hits | **PASS** |
| Real webhook URLs (Slack, Teams, Discord) | `0` hits | `0` hits | **PASS** |
| Real hardcoded passwords / conn-string `PWD=` | `0` real *(see note)* | `0` real *(see note)* | **PASS** |
| Tracked `.env`, `.bak`, `.trn`, `.mdf`, `.ldf`, `.csv`, `.parquet`, `.pfx`, `.key` | `0` files | — | **PASS** |
| IPv4 addresses | `0` hits | — | **PASS** |
| Windows user profile paths (`C:\Users\<name>`) | `0` hits | `0` hits | **PASS** |

*Benign matches inspected and verified non-sensitive:*
- `02_ETL/Python/src/etl/config.py`: `password=os.getenv(...)` (reads from environment only).
- `06_Tests/Unit/etl/test_etl_core_unit.py`: `password="super-secret-value"`, `PASSWORD=AnotherSecret42`, `PWD=ListSecret7`, `PWD=TopSecret99!` (unit-test fixtures for credential scrubbing).
- `06_Tests/Unit/etl/test_alerting_unit.py`: `PWD=SuperSecretValue`, `PWD=abc123` (unit-test fixtures for alert-audit scrubbing).
- All `4` files containing email addresses (`004_inventory_test_fixture.sql`, `test_dimensions_integration.py`, `test_alerting_unit.py`, `test_extract_stage_unit.py`) use synthetic addresses (`@example.invalid`, `@updated.lk`, `@acme.lk`).

---

## 2. Git History Privacy Finding (`HIGH`)

- **Remote:** `https://github.com/Hari-2782/FoodserviceDataPlatform.git`
- **Commit Author Emails (`41` commits):**
  - **`31` commits:** `hari-2782 <hmsanth@gmail.com>` *(personal Gmail address)*
  - **`10` commits:** `Harisanth Vimalaraja <148968103+Hari-2782@users.noreply.github.com>` *(GitHub noreply)*
- **Impact:** Personal email visibility & spam exposure on public GitHub. Not a credential compromise.
- **Remediation (requires explicit user approval before history rewrite):**
  - Forward-only (safe): `git config user.email "148968103+Hari-2782@users.noreply.github.com"`
  - Optional full-history scrub (destructive rewrite — coordinate force-push only if approved): `git filter-repo --mailmap` *(not executed)*.

---

## 3. Infrastructure Metadata & Local Paths (`MEDIUM`)

| Category | Count | Examples | Risk Assessment |
|---|---|---|---|
| SQL Server instance names | `35` files | `localhost\DEPROJECT` (`18`), `localhost\DEPROJECT_RE` (`15`) | Local Windows named instances (`localhost`), not internet-reachable; low security risk, medium hygiene impact. |
| `C:\` local paths | `11` tracked + `APPROVAL_MEETING_PACK.md` | `C:\SQL_NATIVE_BACKUPS`, `C:\DataEngineering\FoodserviceDataPlatform`, `C:\SQLServerData\` | Exposes local drive layout only (no username). |
| `D:\` / `E:\` historical recovery paths | `6` files | `D:\DataEngineering`, `D:\SQLData`, `D:\SQLLogs`, `E:\SQL_NATIVE_BACKUPS`, `E:\SQL_RECOVERY_2026_12_30` | Documents historical recovery incident paths; safe to generalize to `<BACKUP_DIR>` / `<DATA_DIR>`. |
| Backup filenames & `backup_set_id` | Docs only | `DE_FOOD_*_PHASE8A_POST_DEPLOY_20261231_180432.bak` (`21`/`22`/`23`) | Metadata only (`.bak` binaries are NOT tracked); confirms local backup history without exposing sensitive data. |
| Runtime config defaults | `02_ETL/Python/config/settings.py` | Default `localhost\DEPROJECT` (stale vs `.env.example` `localhost\DEPROJECT_RE`) | Hygiene drift; fix in a separate approved PR. |

---

## 4. Synthetic Dataset & PII Verification (`PASS`)

- `03_Data/Generated/*`, `03_Data/Raw/*`, `03_Data/Staging/*`, `03_Data/Processed/*`, `03_Data/Archive/*`, `08_Logs/*`, and `*.log` are all properly ignored in `.gitignore` and have **`0` tracked files**.
- Inspected `02_ETL/Python/src/datagen/masters.py`: generates **100% synthetic data** using deterministic `Faker` seeded from `02_ETL/Python/config/datagen/small.json` (`seed: 20261231`), generic Sri Lanka city names (`Colombo`, `Kandy`, `Galle`, etc.), and synthetic `+94-11-###-####` phone patterns.
- **No real customer, supplier, employee, financial, or personal data exists in the repository.**

---

## 5. Untracked File Review — `05_Deployment/Production/APPROVAL_MEETING_PACK.md` (`LOW`)

- `0` secrets, tokens, emails, IPs, or personal names.
- `0` invented approvals, dates, or signatures (all fields explicitly blank).
- Accurately reflects **`PRODUCTION READINESS BLOCKED` (`NO-GO`)**.
- Only environment-specific reference: `C:\SQL_NATIVE_BACKUPS`.

---

## 6. Third-Party Dependency License Audit (`PASS`)

All `20` pinned packages in `requirements.txt` use permissive open-source licenses compatible with `MIT` or `Apache-2.0`:

| License Family | Packages |
|---|---|
| `MIT` / `MIT-0` | `annotated-types`, `Faker`, `iniconfig`, `pluggy`, `pydantic`, `pydantic-core`, `pyodbc` (`MIT-0`), `pytest`, `SQLAlchemy`, `typing-inspection` |
| `BSD-2/3-Clause` | `colorama`, `numpy` (`BSD-3 AND 0BSD AND MIT AND CC0-1.0`), `pandas`, `Pygments`, `python-dateutil`, `python-dotenv` |
| `Apache-2.0` | `pyarrow`, `tzdata`, `packaging` (`Apache-2.0 OR BSD-2-Clause`) |
| `PSF-2.0` | `typing-extensions` |

**Zero copyleft (`GPL`/`AGPL`/`LGPL`) dependencies detected.**

---

## 7. Operational Security Controls Verified (`PASS`)

- External alerting defaults strictly to **disabled** (`enabled: bool = False` in `02_ETL/Python/src/etl/monitoring/alerts.py`).
- Windows Task Scheduler wrapper (`scheduled_etl_wrapper.ps1`) never passes `--allow-production-writes` or `--abandon-stale`.
- ETL source writes are hard-blocked before connecting; `DE_FOOD_SOURCE` and system databases are permanently blocked by allow-lists.
- `0` SQL logins or passwords are created or committed anywhere in `01_Database/Security/`.
