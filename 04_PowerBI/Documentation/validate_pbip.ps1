<#
.SYNOPSIS
    Validates FoodserviceAnalytics.pbip using Power BI Desktop's bundled Microsoft.PowerBI.Tabular.dll TMDL parser.
#>
$ErrorActionPreference = 'Stop'

$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$PbiDef   = Join-Path $RepoRoot '04_PowerBI\Datasets\FoodserviceAnalytics.SemanticModel\definition'
$Pbip     = Join-Path $RepoRoot '04_PowerBI\Datasets\FoodserviceAnalytics.pbip'
$Report   = Join-Path $RepoRoot '04_PowerBI\Datasets\FoodserviceAnalytics.Report\report.json'

if (-not (Test-Path $Pbip)) { throw "Missing PBIP: $Pbip" }
$null = Get-Content $Pbip -Raw | ConvertFrom-Json
$rj   = Get-Content $Report -Raw | ConvertFrom-Json
if ($rj.sections.Count -ne 5) { throw "Expected 5 report pages, found $($rj.sections.Count)" }

$pkg = (Get-AppxPackage -Name '*PowerBI*').InstallLocation
if (-not $pkg) { throw 'Power BI Desktop MSIX package not found.' }
$bin = Join-Path $pkg 'bin'

[System.Reflection.Assembly]::LoadFrom((Join-Path $bin 'Microsoft.PowerBI.Tabular.Json.dll')) | Out-Null
[System.Reflection.Assembly]::LoadFrom((Join-Path $bin 'Microsoft.PowerBI.Tabular.dll')) | Out-Null

$db = [Microsoft.AnalysisServices.Tabular.TmdlSerializer]::DeserializeDatabaseFromFolder($PbiDef)

# Check QueryGroups & Expression references
$qgNames = @($db.Model.QueryGroups | ForEach-Object { $_.Folder })
foreach ($ex in $db.Model.Expressions) {
    if ($ex.QueryGroup -and ($qgNames -notcontains $ex.QueryGroup.Folder)) {
        throw "Expression '$($ex.Name)' references missing QueryGroup '$($ex.QueryGroup.Folder)'."
    }
    if ($ex.Expression -match 'DE_FOOD_DW"|DE_FOOD_CONTROL|DE_FOOD_SOURCE') {
        throw "Expression '$($ex.Name)' contains a non-TEST database reference."
    }
}

$pServer = ($db.Model.Expressions | Where-Object Name -eq 'pServer').Expression
$pDb     = ($db.Model.Expressions | Where-Object Name -eq 'pDatabase').Expression
if ($pServer -notmatch 'localhost\\DEPROJECT_RE') { throw "Unexpected pServer: $pServer" }
if ($pDb -notmatch 'DE_FOOD_DW_TEST') { throw "Unexpected pDatabase: $pDb" }

$mCount = ($db.Model.Tables | ForEach-Object { $_.Measures.Count } | Measure-Object -Sum).Sum
foreach ($t in $db.Model.Tables) {
    foreach ($p in $t.Partitions) {
        if ($p.Mode -ne 'Import') { throw "Table $($t.Name) partition is not Import mode." }
        if ($p.QueryGroup -and ($qgNames -notcontains $p.QueryGroup.Folder)) {
            throw "Table $($t.Name) partition references missing QueryGroup '$($p.QueryGroup.Folder)'."
        }
        if ($p.Source.Expression -match '"DE_FOOD_DW"|DE_FOOD_CONTROL|DE_FOOD_SOURCE') {
            throw "Table $($t.Name) partition contains a non-TEST database reference."
        }
    }
}

Write-Output "PBIP/TMDL VALIDATION PASSED:"
Write-Output "  Tables       : $($db.Model.Tables.Count) (11 data + _Measures)"
Write-Output "  Relationships: $($db.Model.Relationships.Count)"
Write-Output "  Measures     : $mCount"
Write-Output "  QueryGroups  : $($db.Model.QueryGroups.Count) ($($qgNames -join ', '))"
Write-Output "  Expressions  : $($db.Model.Expressions.Count) (pServer -> localhost\DEPROJECT_RE, pDatabase -> DE_FOOD_DW_TEST)"
Write-Output "  Report Pages : $($rj.sections.Count)"
