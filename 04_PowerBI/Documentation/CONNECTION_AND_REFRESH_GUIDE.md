# Connection & Refresh Guide — Power BI (`DE_FOOD_DW_TEST`)

## 1. Environment & Safety Configuration

| Setting | Value | Safety Rule |
|---|---|---|
| **Power BI Desktop** | `2.161.851.0` (installed MSIX) | Supports `.pbip` + TMDL + PBIR natively |
| **Project Entry Point** | `04_PowerBI/Datasets/FoodserviceAnalytics.pbip` | Opens both Semantic Model & 5-page Report |
| **Parameter `pServer`** | `localhost\DEPROJECT_RE` | Local test instance |
| **Parameter `pDatabase`** | **`DE_FOOD_DW_TEST`** | **NEVER change to `DE_FOOD_DW` for test/demo** |
| **Authentication** | **Windows** (`Use my current credentials`) | Zero SQL logins/passwords stored |
| **Storage Mode** | **Import** | Fast analytical queries across `16k` loaded rows |

## 2. First-Time Opening & Verification in Power BI Desktop

1. Confirm `DE_FOOD_DW_TEST` is populated (note: running `pytest 06_Tests/Integration/etl` wipes `TEST` on teardown!). If empty, repopulate first:
   ```powershell
   Set-Location "C:\DataEngineering\FoodserviceDataPlatform"
   .\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --full-reload
   ```
2. Open **`04_PowerBI\Datasets\FoodserviceAnalytics.pbip`** in Power BI Desktop.
3. Click **Refresh** on the Home ribbon:
   - When prompted for credentials to `localhost\DEPROJECT_RE;DE_FOOD_DW_TEST`, select **Windows → Use my current credentials → Connect** (encryption: accept local dev certificate if prompted).
4. Verify:
   - All `11` data tables (`6` dims + `5` facts) load with expected row counts (`10,859` fact rows, `5,164` dim rows).
   - Model view shows **`30` relationships** (`5`+`5`+`7`+`5`+`8`) with single-direction cross-filtering.
   - Check KPI cards on Page 1 (`Executive Overview`) match [SQL_VALIDATION_QUERIES.sql](SQL_VALIDATION_QUERIES.sql) (`Total Sales Revenue = LKR 23,148,227.16`, `Total Purchase Value = LKR 114,999,512.20`, `In-Full = 83.47%`, `OTIF = 0.00%`, `Unknown OTIF = 17.24%`).
5. **Optional `.pbix` export:** Use **File → Save a copy** into `04_PowerBI/Reports/` (never commit generated `.pbix` binaries to Git if keeping pure `.pbip`/TMDL source control).

> **Honesty Note:** This `.pbip` project was authored and statically validated against the live `DE_FOOD_DW_TEST` schema and SQL totals. **Interactive rendering and manual refresh inside Power BI Desktop GUI have NOT yet been executed** and must be performed once on first open.
