# Dual Scheduled Task Configuration (NOT REGISTERED)

> **Status:** Configuration templates only. **Do not register tasks without explicit scheduling approval.**

Because `register_etl_scheduled_task.ps1` defaults to `-TaskName "FoodserviceDataPlatform_ETL_Daily"`, registering both incremental and nightly full-reload jobs requires **distinct task names** and **non-overlapping schedules**:

```powershell
# 1. Hourly/Daily Incremental ETL (adjust trigger as approved)
.\05_Deployment\Scheduler\register_etl_scheduled_task.ps1 `
  -TaskName "FoodserviceDataPlatform_ETL_Incremental" `
  -Env dev `
  -StartTime "06:00" `
  -TimeoutSeconds 1800

# 2. Nightly Full Reload (drift closure & -1 surrogate-key self-heal)
.\05_Deployment\Scheduler\register_etl_scheduled_task.ps1 `
  -TaskName "FoodserviceDataPlatform_ETL_NightlyFullReload" `
  -Env dev `
  -StartTime "02:00" `
  -TimeoutSeconds 3600 `
  -FullReload
```

## Safety Invariants
- Both tasks call `02_ETL\Python\scripts\scheduled_etl_wrapper.ps1`.
- Wrapper **never** passes `--allow-production-writes` or `--abandon-stale`.
- `MultipleInstances = IgnoreNew` + SQL Server `sp_getapplock` prevent overlapping runs (exit code `5`).
- `StartWhenAvailable = $true` recovers missed runs; exact exit codes (`0–5`, `124` timeout) preserved.
