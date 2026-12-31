<#
.SYNOPSIS
    Windows Task Scheduler wrapper for FoodserviceDataPlatform ETL (run_etl.py).
.DESCRIPTION
    - Executes 02_ETL\Python\scripts\run_etl.py using the repository .venv Python.
    - Preserves exact run_etl.py exit codes (0, 1, 2, 3, 4, 5) and returns 124 on timeout.
    - NEVER passes --allow-production-writes and NEVER passes --abandon-stale.
    - Writes local status JSON and wrapper log files under 08_Logs\ (no external notifications).
#>
[CmdletBinding()]
param(
    [ValidateSet("test", "dev")]
    [string]$Env = "test",

    [string]$Pipeline = "ETL_FOODSERVICE_DW",

    [ValidateRange(1, 86400)]
    [int]$TimeoutSeconds = 1800,

    [switch]$DryRun,

    [switch]$FullReload,

    [string]$LogDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
$PythonExe = Join-Path $RepoRoot ".venv\Scripts\python.exe"
$RunnerScript = Join-Path $RepoRoot "02_ETL\Python\scripts\run_etl.py"

if ([string]::IsNullOrWhiteSpace($LogDir)) {
    $LogDir = Join-Path $RepoRoot "08_Logs"
}
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

$StatusFile = Join-Path $LogDir ("scheduler_status_{0}.json" -f $Env)
$LogFile = Join-Path $LogDir ("scheduler_wrapper_{0}.log" -f $Env)
$StdoutFile = Join-Path $LogDir ("scheduler_stdout_{0}_{1}.log" -f $Env, $PID)
$StderrFile = Join-Path $LogDir ("scheduler_stderr_{0}_{1}.log" -f $Env, $PID)

function Write-WrapperLog {
    param([string]$Level, [string]$Message)
    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    Add-Content -Path $LogFile -Value ("{0} [{1}] {2}" -f $ts, $Level, $Message) -Encoding UTF8
}

function Write-StatusJson {
    param(
        [string]$State,
        [int]$ExitCode,
        [string]$StartedAtUtc,
        [string]$EndedAtUtc,
        [double]$DurationSeconds,
        [int]$ChildPid,
        [string]$Message
    )
    $payload = [ordered]@{
        pipeline         = $Pipeline
        env              = $Env
        state            = $State
        exit_code        = $ExitCode
        started_at_utc   = $StartedAtUtc
        ended_at_utc     = $EndedAtUtc
        duration_seconds = [Math]::Round($DurationSeconds, 3)
        wrapper_pid      = $PID
        child_pid        = $ChildPid
        dry_run          = [bool]$DryRun
        full_reload      = [bool]$FullReload
        message          = $Message
    }
    $payload | ConvertTo-Json -Depth 4 | Set-Content -Path $StatusFile -Encoding UTF8
}

$startedAt = (Get-Date).ToUniversalTime()
$startedIso = $startedAt.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")

if (-not (Test-Path $PythonExe)) {
    $endedIso = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    Write-WrapperLog -Level "ERROR" -Message "Python executable not found: $PythonExe"
    Write-StatusJson -State "FAILED" -ExitCode 2 -StartedAtUtc $startedIso -EndedAtUtc $endedIso -DurationSeconds 0 -ChildPid 0 -Message "Python executable missing"
    exit 2
}

# Build safe argument list: NEVER pass production-write unlock or automatic stale-batch abandonment
$argParts = @("`"$RunnerScript`"", "--env", $Env, "--pipeline", $Pipeline)
if ($FullReload) {
    $argParts += "--full-reload"
}
if ($DryRun) {
    $argParts += "--dry-run"
}
$argString = $argParts -join " "

Write-WrapperLog -Level "INFO" -Message ("Starting ETL wrapper: env={0} pipeline={1} timeout={2}s dry_run={3} full_reload={4}" -f $Env, $Pipeline, $TimeoutSeconds, [bool]$DryRun, [bool]$FullReload)

$proc = $null
$exitCode = 1
$state = "FAILED"
$detail = ""
$childPid = 0

try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PythonExe
    $psi.Arguments = $argString
    $psi.WorkingDirectory = $RepoRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $childPid = $proc.Id

    # Drain streams asynchronously to prevent stdout/stderr buffer deadlocks
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $completed = $proc.WaitForExit($TimeoutSeconds * 1000)

    if (-not $completed) {
        $exitCode = 124
        $state = "TIMEOUT"
        $detail = "ETL process PID=$childPid exceeded timeout of ${TimeoutSeconds}s and was terminated."
        Write-WrapperLog -Level "ERROR" -Message $detail
        try {
            $proc.Kill()
            $proc.WaitForExit(5000) | Out-Null
        } catch {
            # Ignore if already exited
        }
    } else {
        $proc.WaitForExit()
        $exitCode = [int]$proc.ExitCode
        if ($exitCode -eq 0) {
            $state = "SUCCEEDED"
            $detail = "ETL batch completed successfully."
        } elseif ($exitCode -eq 5) {
            $state = "LOCKED_OR_STALE"
            $detail = "ETL refused to start due to active lock or stale Running batch (manual inspection required)."
        } elseif ($exitCode -eq 4) {
            $state = "DQ_OR_RECON_FAILED"
            $detail = "ETL failed data quality or reconciliation gate; watermarks held."
        } elseif ($exitCode -eq 3) {
            $state = "SAFETY_ABORT"
            $detail = "ETL safety gate aborted execution."
        } else {
            $state = "FAILED"
            $detail = "ETL exited with code $exitCode."
        }
        Write-WrapperLog -Level ($(if ($exitCode -eq 0) { "INFO" } else { "ERROR" })) -Message $detail
    }
} catch {
    $exitCode = 1
    $state = "FAILED"
    $detail = "Wrapper exception: $($_.Exception.Message)"
    Write-WrapperLog -Level "ERROR" -Message $detail
} finally {
    if ($null -ne $proc) { $proc.Dispose() }
}

$endedAt = (Get-Date).ToUniversalTime()
$duration = ($endedAt - $startedAt).TotalSeconds
Write-StatusJson -State $state -ExitCode $exitCode -StartedAtUtc $startedIso -EndedAtUtc $endedAt.ToString("yyyy-MM-ddTHH:mm:ss.fffZ") -DurationSeconds $duration -ChildPid $childPid -Message $detail

exit $exitCode
