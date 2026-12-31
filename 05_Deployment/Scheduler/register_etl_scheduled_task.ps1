<#
.SYNOPSIS
    Defines and registers the Windows Task Scheduler job for FoodserviceDataPlatform ETL.
.DESCRIPTION
    PROVIDED FOR REVIEW ONLY — DO NOT EXECUTE WITHOUT EXPLICIT SCHEDULING APPROVAL.
    Note: Production scheduling remains NOT READY until the Phase 8B source-consistency
    policy (snapshot isolation vs cutoff-scoped reconciliation) is approved.

    Key safety settings:
    - MultipleInstances = IgnoreNew (prevents overlapping scheduled launches)
    - StartWhenAvailable = $true (handles missed runs when machine was offline)
    - ExecutionTimeLimit = 1 hour (hard OS-level ceiling matching wrapper timeout)
    - Runs scheduled_etl_wrapper.ps1, which NEVER passes production-write unlock or stale-batch abandonment
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TaskName = "FoodserviceDataPlatform_ETL_Daily",

    [ValidateSet("test", "dev")]
    [string]$Env = "test",

    [string]$StartTime = "02:00",

    [int]$TimeoutSeconds = 1800,

    [switch]$FullReload,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$WrapperScript = Join-Path $RepoRoot "02_ETL\Python\scripts\scheduled_etl_wrapper.ps1"

if (-not (Test-Path $WrapperScript)) {
    throw "Wrapper script not found: $WrapperScript"
}

$actionArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$WrapperScript`" -Env $Env -TimeoutSeconds $TimeoutSeconds"
if ($FullReload) {
    $actionArgs += " -FullReload"
}
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $actionArgs -WorkingDirectory $RepoRoot
$trigger = New-ScheduledTaskTrigger -Daily -At $StartTime
$settings = New-ScheduledTaskSettingsSet `
    -MultipleInstances IgnoreNew `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 1) `
    -RestartCount 0

$description = "FoodserviceDataPlatform daily incremental ETL ($Env). Uses Windows Auth, single-flight applock, and never auto-abandons stale Running batches."

if ($PSCmdlet.ShouldProcess($TaskName, "Register Windows Scheduled Task ($Env at $StartTime)")) {
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Settings $settings `
        -Description $description `
        -Force:$Force
    Write-Output "Registered scheduled task '$TaskName' -> $WrapperScript (-Env $Env)"
}
