# Synthetic Data Generator (`src.datagen`)

Deterministic, config-driven synthetic data generator targeting **`DE_FOOD_SOURCE_DEV` only**.

- Generator version: `1.0.0`
- Profiles: `02_ETL/Python/config/datagen/smoke.json`, `small.json`
- Business key prefix: `SYN-<run_id>-...` (preserves existing `TEST-` fixtures)
- Manifest output: `03_Data/Generated/<run_id>/manifest.json` (git-ignored)
- Transactional workflows execute strictly via existing stored procedures (`usp_PostPurchaseReceipt`, `usp_DispatchDelivery`, `usp_ConfirmDelivery`).

## Dry Run (No DB Writes)

```powershell
D:\DataEngineering\FoodserviceDataPlatform\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_datagen.py --profile smoke --run-id SMK01 --dry-run
```

## Execute (Only After Approval, DEV Only)

```powershell
D:\DataEngineering\FoodserviceDataPlatform\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_datagen.py --profile smoke --run-id SMK01 --confirm
```

## Safe Run-Scoped Cleanup

```powershell
D:\DataEngineering\FoodserviceDataPlatform\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_datagen.py --run-id SMK01 --cleanup --confirm
```

## Run-ID Rules & Isolation

- Run IDs must be strictly **2–16 uppercase alphanumeric characters** (`^[A-Z0-9]{2,16}$`).
- Underscores (`_`), hyphens (`-`), and SQL `LIKE` wildcard characters (`%`, `[`) are rejected.
- All run-scoped SQL queries use escaped prefix matching (`LIKE ? ESCAPE '\'`) and entity tags (e.g., `SYN-SMK01-PO-%`, `SYN-SMK01-LOT-%`) so no run can match another run's rows or existing `TEST-` fixtures.

## Failure Detection & Safe Recovery

### 1. Detecting a Partial or Failed Run
- Inspect `03_Data/Generated/<run_id>/manifest.json`:
  - `status`: `"FAILED"` (or `"RUNNING"` if the process crashed before catching the exception).
  - `completed_stages`: lists only stages that completed cleanly (`masters`, `procurement`, `sales_logistics`, `validation`).
  - `errors`: records the exception message or validation failure.
- Query `DE_FOOD_SOURCE_DEV` read-only for `SYN-<run_id>-` rows across tables and check the four `vw_*Reconciliation` views.
  - Because `masters`, `procurement` (per PO), and `sales_logistics` (per SO) commit incrementally, a failure between a header commit and a stored-procedure call can leave a committed `Received` receipt or `Dispatched` delivery until cleaned up.

### 2. Cleanup Eligibility Rules
The runner **never** automatically cleans up a failed run and blocks reusing `COMPLETED`, `RUNNING`, or `FAILED` run IDs. Cleanup (`--cleanup --confirm`) proceeds only when **all** of the following hold:
1. A valid `manifest.json` exists matching the requested `run_id`.
2. `manifest.target_database == "DE_FOOD_SOURCE_DEV"` and live `DB_NAME() == "DE_FOOD_SOURCE_DEV"`.
3. `manifest.dry_run` is `False`, `manifest.status` is `"COMPLETED"` or `"FAILED"`, and `manifest.cleanup_eligible` is `True`.
4. `manifest.business_key_prefix == "SYN-<run_id>-"`.
5. Pre-flight SQL ownership checks confirm zero conflicting rows matching `SYN-<run_id>-` with unexpected `SourceSystemCode` (`<> 'SYN_GEN'`), `InventoryTransaction.CreatedBy` (`<> 'datagen:<run_id>'`), or `DeliveryEvent.RecordedBy` (`<> 'datagen:<run_id>'`).

### 3. Safe Recovery Procedure for a `FAILED` Run
1. **Do not** re-run the same `--run-id` immediately (blocked by `_check_existing_manifest`).
2. Review `03_Data/Generated/<run_id>/manifest.json` (`errors`, `completed_stages`, `actual_counts`) and fix the root cause.
3. Verify `DE_FOOD_SOURCE_DEV` read-only to confirm only `SYN-<run_id>-` rows belong to the failed run.
4. Run explicit cleanup:
   ```powershell
   D:\DataEngineering\FoodserviceDataPlatform\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_datagen.py --run-id <RUN_ID> --cleanup --confirm
   ```
5. Confirm `manifest.json` transitions to `status = "CLEANED_UP"` and row counts match the pre-run baseline (with all `TEST-` fixtures untouched).
6. Only after verified cleanup may you reuse `<RUN_ID>` (or pick a new alphanumeric run ID).
