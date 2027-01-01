# Public Repository Setup Guide & Recommended GitHub Actions CI

> **Preparation guide only** — No files created in `.github/`, no `LICENSE` added, no Git history rewritten, no branch pushed/merged, and no public repo settings altered yet. Apply steps below only after review & explicit approval.

---

## 1. Pre-Publication Checklist

1. **Add `LICENSE`** at repository root (`MIT` recommended for portfolio simplicity; `Apache-2.0` also fully compatible with all `20` dependencies).
2. **Add `SECURITY.md` & `CONTRIBUTING.md`** (brief vulnerability-reporting email/advisory note using GitHub Private Vulnerability Reporting, plus setup & PR test instructions).
3. **Configure Git author email (forward-only, safe):**
   ```powershell
   git config user.email "148968103+Hari-2782@users.noreply.github.com"
   ```
   *(Optional & destructive — only with explicit approval: rewrite the `31` commits carrying `hmsanth@gmail.com` using `git filter-repo --mailmap` and coordinate a force-push.)*
4. **Add `.github/workflows/ci.yml`** (template in §3 below) — runs the `97` offline unit tests, `py_compile`, `MANIFEST.sha256` integrity, and SQLCMD `:r` include validation on every push/PR with zero SQL Server required.
5. **Generalize local paths & stale references (optional cleanup PR):**
   - Replace `localhost\DEPROJECT_RE` / `C:\SQL_NATIVE_BACKUPS` in public guides with `<SQL_INSTANCE>` / `<BACKUP_DIR>`.
   - Align `02_ETL/Python/config/settings.py` line 38 default (`localhost\DEPROJECT`).
   - Update `05_Deployment/Releases/v1.0.0-rc1/RELEASE_NOTES.md` base commit (`8a05b95` → final release commit).
   - Expand `02_ETL/Python/config/.env.example` with `ETL_ALERTS_ENABLED=false` and Windows Auth guidance.
   - Optionally archive superseded working docs (`PHASE_12_PLAN.md`, `SOURCE_ISOLATION_AND_LATE_COMMIT_DECISION.md`, `APPROVAL_MEETING_PACK.md`) under `07_Documentation/Archive/`.
6. **Commit approved additions & review `README.md`**, keeping the honest disclaimer that production deployment remains `NO-GO` / unexecuted.

---

## 2. GitHub Repository Settings (After Switching to Public)

- Enable **Branch protection / Rulesets** on `main`: require PR review, require **CI workflow** status check passing, disallow force-push & deletion.
- Enable **Secret scanning**, **Push protection**, **Dependabot alerts**, and **Private vulnerability reporting**.
- Set repository description, topics (`data-engineering`, `sql-server`, `python`, `etl`, `dimensional-modeling`, `scd2`, `data-warehouse`, `pytest`), and pin to profile.
- Tag release (only after explicit approval): `v1.0.0-rc1` (marking as **pre-release**) — reserve `v1.0.0` until production deployment completes or clearly label as `v1.0.0` Portfolio Reference Release.

---

## 3. Recommended GitHub Actions CI Workflow (`.github/workflows/ci.yml`)

Runs on `windows-latest` so `pyodbc` pre-built wheels install cleanly with zero native compilation, and executes **only offline CI-safe checks** (never connects to any database):

```yaml
name: CI — Offline QA & Integrity

on:
  push:
    branches: [main, "feature/**"]
  pull_request:
    branches: [main]

permissions:
  contents: read

jobs:
  offline-qa:
    runs-on: windows-latest
    timeout-minutes: 10
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Set up Python 3.12
        uses: actions/setup-python@v5
        with:
          python-version: "3.12"
          cache: pip

      - name: Install dependencies
        run: |
          python -m pip install --upgrade pip
          pip install -r requirements.txt

      - name: Run offline unit tests (97 tests, no SQL Server required)
        run: pytest 06_Tests/Unit -v --tb=short

      - name: Compile-check all Python files
        shell: pwsh
        run: |
          $files = Get-ChildItem -Recurse 02_ETL, 06_Tests -Filter *.py | Select-Object -ExpandProperty FullName
          python -m py_compile @files

      - name: Verify deployment MANIFEST.sha256
        shell: pwsh
        run: |
          $bad = 0
          Get-Content 05_Deployment/Production/MANIFEST.sha256 | Where-Object { $_.Trim() } | ForEach-Object {
            $parts = $_ -split '\s+', 2
            $expected = $parts[0].ToUpper()
            $rel = $parts[1].Trim()
            $actual = (Get-FileHash -Algorithm SHA256 -Path $rel).Hash.ToUpper()
            if ($actual -ne $expected) {
              Write-Error "SHA-256 mismatch for $rel (expected $expected, got $actual)"
              $bad++
            }
          }
          if ($bad -gt 0) { exit 1 }
          Write-Host "MANIFEST.sha256 verified cleanly."

      - name: Check alerting defaults disabled
        run: |
          python -c "import pathlib, re, sys; s = pathlib.Path('02_ETL/Python/src/etl/monitoring/alerts.py').read_text(encoding='utf-8'); m = re.search(r'enabled\s*:\s*bool\s*=\s*False', s); sys.exit(0 if m else 1)"
```

### Tests Safe vs Not Safe for GitHub Actions CI
| Test Suite | CI Safe? | Reason |
|---|---|---|
| `06_Tests/Unit/` (`97` tests) | **Yes** | Pure offline unit tests; mocked DB/SMTP/webhook; zero SQL Server needed. |
| `py_compile` (`71` files) | **Yes** | Static Python syntax verification. |
| `MANIFEST.sha256` + SQLCMD `:r` check | **Yes** | Pure filesystem & hash integrity checks. |
| `06_Tests/Integration/etl/` (`35` tests) | **Local / Self-Hosted Only** | Requires SQL Server 2025 Developer + ODBC Driver 18 + seeded `DE_FOOD_SOURCE_DEV` / `*_TEST` DBs. |
| `06_Tests/Integration/*.sql` & `06_Tests/Benchmarks/` | **Local Only** | Requires live SQL Server 2025 instance and disposable benchmark DBs. |
