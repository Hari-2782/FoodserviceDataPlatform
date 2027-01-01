# Contributing Guide

Thank you for exploring **FoodserviceDataPlatform**. While this repository primarily serves as an enterprise Data Engineering portfolio reference, contributions and suggestions are welcome.

## Local Development Setup
1. Install Python 3.12, ODBC Driver 18 for SQL Server, and (for live integration tests / Power BI) SQL Server 2025 Developer + Power BI Desktop.
2. Create a virtual environment and install dependencies:
   ```powershell
   python -m venv .venv
   .\.venv\Scripts\python.exe -m pip install -r requirements.txt
   ```
3. Copy `02_ETL/Python/config/.env.example` to `02_ETL/Python/config/.env` only if overriding defaults (never commit `.env`).

## Running Verification
- **Offline CI-safe unit tests (no SQL Server needed):**
  ```powershell
  .\.venv\Scripts\python.exe -m pytest 06_Tests/Unit -v
  ```
- **Live integration tests (local `*_TEST` DBs only — note teardown resets `TEST` tables):**
  ```powershell
  .\.venv\Scripts\python.exe -m pytest 06_Tests/Integration/etl -v
  ```
- **Power BI TMDL validation (requires Power BI Desktop installed):**
  ```powershell
  .\04_PowerBI\Documentation\validate_pbip.ps1
  ```

## Contribution Rules
- Never commit secrets, `.env` files, `.bak`/`.mdf`/`.ldf` binaries, or generated data files.
- Keep TMDL files **tab-indented** and ensure every `queryGroup:` reference is declared in `model.tmdl`.
- Keep all ETL database safety gates, allow-lists, and `enabled: bool = False` alerting defaults intact.
- Use clear, scoped commits (`feat:`, `fix:`, `docs:`, `test:`).
