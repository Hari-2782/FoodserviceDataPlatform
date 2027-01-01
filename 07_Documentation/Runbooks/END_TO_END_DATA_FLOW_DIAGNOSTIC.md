# End-to-End Data Flow Diagnostic — `SOURCE → STAGING → DW → POWER BI`

- **Diagnostic Date:** `2027-01-01`
- **Repository:** `C:\DataEngineering\FoodserviceDataPlatform` (`D:` inspected read-only only)
- **SQL Server Instance:** `localhost\DEPROJECT_RE` (Windows Authentication: `Harisanth\haris`, `sysadmin=1`)
- **Populated Test Batch:** `BatchID = 978` (`Status = 'Succeeded'`, `DE_FOOD_SOURCE_DEV → DE_FOOD_DW_TEST`, `DE_FOOD_CONTROL_TEST`)
- **Safety Verification:** **Zero** writes to `DE_FOOD_SOURCE`, `DE_FOOD_SOURCE_DEV`, `DE_FOOD_DW`, `DE_FOOD_CONTROL`, `D:`, or `E:`.

---

## Executive Root Cause Summary

Three distinct root causes explain why every layer appeared empty:

1. **`DE_FOOD_DW_TEST` & `DE_FOOD_CONTROL_TEST` were empty due to integration-test teardown:** Every pytest run of `06_Tests/Integration/etl/` intentionally resets `TEST` tables to `0` rows (leaving only `DimDate=4020`, `2` sentinels/dim, `Pipeline=1`, `Watermark=14`). No persistent `TEST` full load had been left populated. **Fixed in this diagnostic via `run_etl.py --env test --full-reload` (`BatchID = 978`).**
2. **`DE_FOOD_DW` & `DE_FOOD_CONTROL` (prod-style) are empty by design & governance:** Production cutover remains **`NO-GO` (`PRODUCTION READINESS BLOCKED`)**; no approved production ETL load has ever been executed.
3. **No Power BI project exists anywhere in either repository:** `C:\DataEngineering\FoodserviceDataPlatform` has no `04_PowerBI` folder, and `D:\DataEngineering\FoodserviceDataPlatform\04_PowerBI` contains only **3 empty subdirectories** (`Datasets`, `Documentation`, `Reports`, created `2026-12-29`). Zero `.pbix`, `.pbit`, `.pbip`, `.pbir`, `.pbism`, `.tmdl`, or `.bim` files exist.

---

## 1. Database Inventory (`localhost\DEPROJECT_RE` — All 7 `DE_FOOD*` DBs)

| Database | State | Recovery | Compat | Collation | RCSI / SNAP | Tables (Schemas) | Pre-Load Rows | Purpose |
|---|---|---|---|---|---|---:|---:|---|
| `DE_FOOD_SOURCE` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | `5` (`1`) | `0` | Protected original empty stub (permanently blocked) |
| `DE_FOOD_SOURCE_DEV` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | `22` (`5`) | **`16,652`** | Active read-only ETL source (`SML02`) |
| `DE_FOOD_SOURCE_DEV_OLD_20ROW` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | `17` (`4`) | `20` | Preserved pre-recovery snapshot |
| `DE_FOOD_DW` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | `21` (`2`) | `4,030` | Prod-style DW (`DimDate=4020` + `10` sentinels; `0` facts) |
| `DE_FOOD_CONTROL` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` | `0` / `OFF` | `5` (`1`) | `15` | Prod-style Control (`Pipeline=1`, `Watermark=14`, `0` batches) |
| `DE_FOOD_DW_TEST` | `ONLINE` | `SIMPLE` | `170` | `Latin1_General_CI_AS` | `0` / `OFF` | `21` (`2`) | `4,030` → **`28,016`** | Isolated `TEST` DW (now populated by `BatchID=978`) |
| `DE_FOOD_CONTROL_TEST` | `ONLINE` | `SIMPLE` | `170` | `Latin1_General_CI_AS` | `0` / `OFF` | `5` (`1`) | `15` → **`50`** | Isolated `TEST` Control (`BatchID=978` + `34` DQ rows) |

*ETL Role Permissions (verified accurately using `sys.database_permissions.class`):*
- `DE_FOOD_SOURCE_DEV.rl_etl_source_reader`: `21` `SELECT` grants (tables + 4 recon views).
- `DE_FOOD_DW[_TEST].rl_etl_dw_writer`: `INSERT`/`SELECT`/`UPDATE` on schema `dw`, `INSERT`/`SELECT` on schema `stg` (`5` schema grants).
- `DE_FOOD_CONTROL[_TEST].rl_etl_control_writer`: `10` table/proc grants incl. `EXECUTE` on `ctl.usp_AdvanceWatermark`.

---

## 2. Source Data Audit (`DE_FOOD_SOURCE_DEV` — 22 Tables, `16,652` Rows)

All 22 tables have **`0` NULL PKs** and **`0` duplicate PKs**:

| Schema.Table | Rows | PK | Size (MB) | Timestamp Cols | Soft-Delete / Active Col | Max Timestamp | ETL Disposition |
|---|---:|---|---:|---|---|---|---|
| `core.Customer` | `520` | `CustomerID` | `0.203` | `CreatedAt` | `IsActive` | — | Staged (`FULL_HASH`) → `DimCustomer` |
| `core.DistributionCentre` | `14` | `DistributionCentreID` | `0.141` | `CreatedAt` | `IsActive` | — | Staged (`FULL_HASH`) → `DimDistributionCentre` |
| `core.Product` | `532` | `ProductID` | `0.141` | `CreatedAt` | `IsActive` | — | Staged (`FULL_HASH`) → `DimProduct` |
| `core.ProductCategory` | `31` | `ProductCategoryID` | `0.141` | — | `IsActive` | — | Flattened lookup (not separate staging table) |
| `core.Supplier` | `61` | `SupplierID` | `0.141` | `CreatedAt` | `IsActive` | — | Staged (`FULL_HASH`) → `DimSupplier` |
| `inventory.InventoryBalance` | `1,042` | `InventoryLotID` | `0.133` | `CreatedAtUtc`, `ModifiedAtUtc` | — | `2026-12-31 11:52:10` | Not staged (`FactInventoryDailySnapshot` deferred) |
| `inventory.InventoryLot` | `1,042` | `InventoryLotID` | `0.398` | `CreatedAtUtc` | — | `2026-12-31 11:52:05` | Lookup / deferred snapshot source |
| `inventory.InventoryTransaction` | `3,559` | `InventoryTransactionID` | `1.781` | — | — | — | Staged (`MONOTONIC_PK`) → `FactInventoryTransaction` |
| `inventory.StockAdjustment` | `0` | `StockAdjustmentID` | `0.000` | `CreatedAtUtc`, `ModifiedAtUtc` | — | `NULL` | Empty in `SML02` |
| `inventory.StockTransfer` | `0` | `StockTransferID` | `0.000` | `DispatchedAtUtc`, `CreatedAtUtc`, `ModifiedAtUtc` | — | `NULL` | Empty in `SML02` |
| `inventory.StockTransferLine` | `0` | `StockTransferLineID` | `0.000` | `CreatedAtUtc`, `ModifiedAtUtc` | — | `NULL` | Empty in `SML02` |
| `logistics.Carrier` | `7` | `CarrierID` | `0.141` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsActive` | `2026-12-31 11:52:02` | Staged (`FULL_HASH`) → `DimCarrier` |
| `logistics.Delivery` | `530` | `DeliveryID` | `0.688` | `DispatchedAtUtc`, `DeliveredAtUtc`, `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:10` | Header joined into `stg.DeliveryLine` |
| `logistics.DeliveryEvent` | `1,020` | `DeliveryEventID` | `0.266` | `CreatedAtUtc` | — | `2026-12-31 11:52:10` | Deferred (by design) |
| `logistics.DeliveryLine` | `2,607` | `DeliveryLineID` | `1.234` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:10` | Staged (`COMPOSITE_TS_PK`) → `FactDelivery` |
| `logistics.Vehicle` | `31` | `VehicleID` | `0.281` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsActive` | `2026-12-31 11:52:02` | Reference table (not staged) |
| `procurement.PurchaseOrder` | `216` | `PurchaseOrderID` | `0.492` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:05` | Header joined into `stg.PurchaseOrderLine` |
| `procurement.PurchaseOrderLine` | `1,042` | `PurchaseOrderLineID` | `0.672` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:05` | Staged (`COMPOSITE_TS_PK`) → `FactPurchase` |
| `procurement.PurchaseReceipt` | `217` | `PurchaseReceiptID` | `0.422` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:05` | Header joined into `stg.PurchaseReceiptLine` |
| `procurement.PurchaseReceiptLine` | `1,044` | `PurchaseReceiptLineID` | `0.539` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:05` | Staged (`COMPOSITE_TS_PK`) → `FactPurchaseReceipt` |
| `sales.SalesOrder` | `530` | `SalesOrderID` | `0.625` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:10` | Header joined into `stg.SalesOrderLine` |
| `sales.SalesOrderLine` | `2,607` | `SalesOrderLineID` | `1.109` | `CreatedAtUtc`, `ModifiedAtUtc` | `IsDeleted` | `2026-12-31 11:52:10` | Staged (`COMPOSITE_TS_PK`) → `FactSales` |

**Exact Row Reconciliation (`16,652`):** `11,993` staged rows + `1,493` parent headers joined into line-grain staging + `31` `ProductCategory` + `31` `Vehicle` + `1,042` `InventoryBalance` + `1,042` `InventoryLot` + `1,020` deferred `DeliveryEvent` = **`16,652`**.

**Source Reconciliation Views (all `0` violations):**
- `sales.vw_SalesOrderReconciliation`: `530` orders, `0` unrec, `2,607` active lines, `23,148,227.1601` total.
- `procurement.vw_PurchaseOrderReconciliation`: `216` POs, `0` unrec, `1,042` active lines, `73,620.600` received qty.
- `inventory.vw_InventoryReconciliation`: `1,042` lots, `0` unrec, `3,559` txns, `62,009.600` net qty.
- `logistics.vw_DeliveryReconciliation`: `2,607` lines, `0` over-disp/deliv, `11,340.000` dispatched, `9,854.000` delivered.

---

## 3. Staging Audit (`DE_FOOD_DW_TEST.stg.*` — 10 Tables)

- **Pre-load:** All `10` tables held `0` rows (reset by integration-test teardown, **not** by the 7-day purge manager; `ctl.BatchRun` held `0` rows).
- **Empty staging after ETL?** No — `EtlOrchestrator` **retains** succeeded staging rows for **`7` days** (`StagingRetainedUntilUtc = 2027-01-08 08:28:37`); purge only runs via explicit `--purge-staging`.
- **Post-load (`BatchID = 978` — `11,993` total staging rows, `1` distinct batch):**

| Staging Table | Pre-Load Rows | Post-Load Rows (`BatchID=978`) | Strategy |
|---|---:|---:|---|
| `stg.DistributionCentre` | `0` | `14` | `FULL_HASH` |
| `stg.Supplier` | `0` | `61` | `FULL_HASH` |
| `stg.Product` | `0` | `532` | `FULL_HASH` |
| `stg.Customer` | `0` | `520` | `FULL_HASH` |
| `stg.Carrier` | `0` | `7` | `FULL_HASH` |
| `stg.SalesOrderLine` | `0` | `2,607` | `COMPOSITE_TS_PK` |
| `stg.PurchaseOrderLine` | `0` | `1,042` | `COMPOSITE_TS_PK` |
| `stg.PurchaseReceiptLine` | `0` | `1,044` | `COMPOSITE_TS_PK` |
| `stg.InventoryTransaction` | `0` | `3,559` | `MONOTONIC_PK` |
| `stg.DeliveryLine` | `0` | `2,607` | `COMPOSITE_TS_PK` |

---

## 4. ETL Configuration & Connection Mapping (Verified from Code)

From `02_ETL/Python/src/etl/config.py`, `02_ETL/Python/config/etl/pipeline.json`, and `02_ETL/Python/scripts/run_etl.py`:

| `--env` Flag | Source DB | DW Target | Control Target | Auth Mode | Write Gate |
|---|---|---|---|---|---|
| **`test`** *(safe default)* | `DE_FOOD_SOURCE_DEV` (read-only) | `DE_FOOD_DW_TEST` | `DE_FOOD_CONTROL_TEST` | Windows Auth (hardcoded in `run_etl.py`) | Allowed on `*_TEST` only; prod DBs rejected by allow-list |
| `dev` *(prod-style)* | `DE_FOOD_SOURCE_DEV` (read-only) | `DE_FOOD_DW` | `DE_FOOD_CONTROL` | Windows Auth | **Hard-blocked** unless `--allow-production-writes` supplied |

`use_source_snapshot_isolation` = `false`; `default_lookback_seconds` = `300`; `staging_retention_days` = `7`; `DE_FOOD_SOURCE` permanently blocked.

---

## 5. Batch Execution History (`DE_FOOD_CONTROL_TEST.ctl.BatchRun`)

- **Pre-load:** `0` rows (all integration-test runs cleaned up on teardown).
- **Executed load:**
  - `BatchID = 978` | `PipelineID = 2` (`ETL_FOODSERVICE_DW`) | `TriggerSource = 'Manual'`
  - `Source = DE_FOOD_SOURCE_DEV` → `Target = DE_FOOD_DW_TEST`
  - `Status = 'Succeeded'` | Duration: **`3.748s`** (`08:28:34.009` → `08:28:37.757` UTC)
  - `RowsExtracted = 11,993` | `RowsStaged = 11,993` | `RowsInserted = 11,993` (`1,134` dims + `10,859` facts) | `RowsUpdated = 0` | `RowsRejected = 0`
  - `StagingRetainedUntilUtc = 2027-01-08 08:28:37.757`
  - `ctl.RejectQuarantine` = `0` rows
  - Health CLI: `ETL HEALTH [TEST]: HEALTHY (exit=0)`

---

## 6–7. Transformations & Populated Warehouse (`DE_FOOD_DW_TEST.dw.*`)

### Dimensions (`5,164` total rows)
| Dimension | Total Rows | Sentinel (`<=0`) | Real (`>0`) | SCD2 / Inferred Status |
|---|---:|---:|---:|---|
| `dw.DimDate` | `4,020` | `0` | `4,020` | Static calendar |
| `dw.DimDistributionCentre` | `16` | `2` | `14` | SCD1 |
| `dw.DimSupplier` | `63` | `2` | `61` | SCD1 |
| `dw.DimCarrier` | `9` | `2` | `7` | SCD1 |
| `dw.DimProduct` | `534` | `2` | `532` | SCD2: `532` current, `0` hist, `0` inferred |
| `dw.DimCustomer` | `522` | `2` | `520` | Hybrid SCD1+2: `520` current, `0` hist, `0` inferred |

### Facts (`10,859` total rows — `30/30` enabled & trusted FKs, `0` unknown `-1` keys)
| Fact Table | Source Grain Rows | Loaded DW Rows | FKs Checked | Unknown (`-1`) Keys |
|---|---:|---:|---:|---|
| `dw.FactSales` | `2,607` (`SalesOrderLine`) | **`2,607`** | `5` | `NONE` |
| `dw.FactPurchase` | `1,042` (`PurchaseOrderLine`) | **`1,042`** | `5` | `NONE` |
| `dw.FactPurchaseReceipt` | `1,044` (`PurchaseReceiptLine`) | **`1,044`** | `7` | `NONE` |
| `dw.FactInventoryTransaction` | `3,559` (`InventoryTransaction`) | **`3,559`** | `5` | `NONE` |
| `dw.FactDelivery` | `2,607` (`DeliveryLine`) | **`2,607`** | `8` | `NONE` |

### Critical Analytical Finding — `FactDelivery` OTIF = `0.00%` (Synthetic Timestamp Artifact)
| DeliveryStatus | Lines | OnTime=1 | OnTime=0 | OnTime=NULL | InFull=1 | InFull=0 | OTIF=1 | OTIF=0 | OTIF=NULL |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Cancelled` | `90` | `0` | `0` | `90` | `0` | `0` | `0` | `0` | `90` |
| `Delivered` | `1,667` | **`0`** | **`1,667`** | `0` | **`1,667`** | `0` | **`0`** | **`1,667`** | `0` |
| `Failed` | `179` | `0` | `0` | `179` | `0` | `179` | `0` | `179` | `0` |
| `PartiallyDelivered` | `545` | `0` | `0` | `545` | `434` | `111` | `0` | `111` | `434` |
| `Returned` | `126` | `0` | `0` | `126` | `0` | `126` | `0` | `126` | `0` |

- **Known-outcome OTIF:** `0 / 2,083` (**`0.00%`**) · **Unknown-outcome (`PartiallyDelivered` full):** `434` (**`17.24%`** of non-cancelled `2,517` lines).
- **Root cause (proven by SQL):** `PlannedDeliveryDate` spans **`2026-07-04` to `2026-12-18`**, whereas `DeliveredAtUtc` was stamped by `logistics.usp_ConfirmDelivery` (`SYSUTCDATETIME()`) during `SML02` generation on **`2026-12-30 17:39` – `2026-12-31 11:52`**. Thus **every single delivered line appears late** despite being `100%` In Full. The ETL OTIF calculation itself is **correct** — Power BI dashboards built on `SML02` will accurately display `0.00%` OTIF unless this synthetic-generator artifact is noted or fixed.

---

## 8–9. Reconciliation & Watermarks (`BatchID = 978`)

- **Staging DQ checks:** **`15/15` passed** (`0` failures).
- **Source-to-DW Reconciliation checks:** **`19/19` passed** (`0` failures):
  - Sales (`5`): view `0` violations, `2,607` lines, `NetLineTotal`, `AllocatedTaxAmount`, `LineTotalWithTax`.
  - Procurement & Receipts (`7`): view `0`, `1,042` PO lines, `Net=99,999,627.9950`, `Tax=14,999,884.2024`, `Received=73,620.600`, `Accepted=73,352.600`, `Rejected=268.000`.
  - Inventory (`3`): view `0`, `3,559` rows, `NetQty=62,009.600`.
  - Logistics (`4`): view `0`, `Dispatched=11,340.000`, `Delivered=9,854.000`, `Returned=549.000`.
- **Watermarks (`DE_FOOD_CONTROL_TEST.ctl.Watermark`):** **`14/14` advanced to `LastReconciledBatchID = 978`**:
  - `WM02`–`WM06` (`FULL_HASH`): `ts = 2027-01-01 08:28:34.009`
  - `WM07`–`WM08` (`SalesOrder`/`Line`): `2026-12-31 11:52:10.384 / .387`, `sk = 544 / 2638`
  - `WM09`–`WM10` (`PurchaseOrder`/`Line`): `2026-12-31 11:52:05.036`, `sk = 10218 / 11042`
  - `WM11`–`WM12` (`PurchaseReceipt`/`Line`): `2026-12-31 11:52:05.044 / .036`, `sk = 10217 / 11045`
  - `WM13`–`WM14` (`Delivery`/`Line`): `2026-12-31 11:52:10.394`, `sk = 574 / 2652`
  - `WM15` (`InventoryTransaction`, `MONOTONIC_PK`): `ts = NULL`, `sk = 13582`

---

## 10. Power BI Connection Diagnosis

- **Files found in `C:\DataEngineering\FoodserviceDataPlatform`:** **NONE** (no `04_PowerBI` folder).
- **Files found in `D:\DataEngineering\FoodserviceDataPlatform\04_PowerBI` (read-only):** 3 empty directories (`Datasets`, `Documentation`, `Reports`, created `2026-12-29`). Zero `.pbix`/`.pbit`/`.pbip`/`.tmdl` files exist.
- **No refresh performed or claimed.**
- **To connect Power BI Desktop to the populated `TEST` warehouse:**
  1. **Get Data → SQL Server database**
  2. **Server:** `localhost\DEPROJECT_RE`
  3. **Database:** `DE_FOOD_DW_TEST` *(NEVER `DE_FOOD_DW` for this exercise)*
  4. **Data Connectivity mode:** `Import` (recommended for `< 30k` rows) or `DirectQuery`
  5. **Authentication:** Windows (Use my current credentials)
  6. **Select tables in `dw` schema:** all `6` dimensions (`DimDate`, `DimDistributionCentre`, `DimSupplier`, `DimCarrier`, `DimProduct`, `DimCustomer`) and all `5` facts (`FactSales`, `FactPurchase`, `FactPurchaseReceipt`, `FactInventoryTransaction`, `FactDelivery`).
  7. **Verify relationships:** `30/30` SQL foreign keys are enabled & trusted; Power BI can auto-detect them (note role-playing `DimDate` keys on `FactDelivery`: `PlannedDeliveryDateKey`, `DispatchedDateKey`, `DeliveredDateKey` — mark one active and others inactive for `USERELATIONSHIP`).

---

## 11–13. Fixes Performed & Remaining Defects

- **Fixes performed:** Executed controlled `TEST` full load (`BatchID = 978`), populating `DE_FOOD_DW_TEST` (`10` staging tables = `11,993` rows, `6` dims = `5,164` rows, `5` facts = `10,859` rows) and `DE_FOOD_CONTROL_TEST` (`14/14` watermarks, `19/19` recon, `15/15` staging DQ). Zero code/schema/production changes made.
- **Remaining defects / gaps:**
  1. **No Power BI project (`.pbix`/`.pbip`) built yet** — final link in the chain remains unimplemented.
  2. **Synthetic `SML02` `DeliveredAtUtc` wall-clock artifact** — causes `0.00%` On-Time / `0.00%` OTIF across all `1,667` delivered lines (generator improvement needed if realistic OTIF demo visuals are desired).
  3. **Integration tests wipe `DE_FOOD_DW_TEST` on teardown** — running `pytest 06_Tests/Integration/etl` again will empty `DE_FOOD_DW_TEST` unless re-populated with the command in §14 afterward.
  4. **Production cutover remains blocked (`NO-GO`)** — see `APPROVAL_MEETING_PACK.md` & `PRODUCTION_GO_NO_GO_CHECKLIST.md`.

---

## 14. Exact Commands to Reproduce the `TEST` Load

```powershell
Set-Location "C:\DataEngineering\FoodserviceDataPlatform"

# 1. Read-only dry run (optional check)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --full-reload --dry-run

# 2. Controlled TEST full load (leaves DE_FOOD_DW_TEST populated for Power BI)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env test --full-reload

# 3. Verify TEST health (expect HEALTHY, exit=0)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\etl_health_report.py --env test --format text
```

---

## 15. Proof Production & Source Databases Were Not Modified

Fresh post-load read-only counts verified on `localhost\DEPROJECT_RE`:

| Database.Object | Count | Unchanged? |
|---|---:|---|
| `DE_FOOD_CONTROL.ctl.BatchRun` | `0` | **YES** |
| `DE_FOOD_CONTROL.ctl.Pipeline` | `1` | **YES** |
| `DE_FOOD_CONTROL.ctl.Watermark` (`LastReconciledBatchID IS NOT NULL`) | `0` | **YES** |
| `DE_FOOD_DW.dw.FactSales` / `FactPurchase` / `FactPurchaseReceipt` / `FactInventoryTransaction` / `FactDelivery` | `0 / 0 / 0 / 0 / 0` | **YES** |
| `DE_FOOD_DW.dw.DimDate` / `DimProduct` | `4,020 / 2` | **YES** |
| `DE_FOOD_SOURCE_DEV.sales.SalesOrderLine` | `2,607` | **YES** |
| `DE_FOOD_SOURCE.core.Product` | `0` | **YES** |
