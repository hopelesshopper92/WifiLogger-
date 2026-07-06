#Requires -Version 5.1
<#
.SYNOPSIS
    Rename all files for a run to a new run number.

.PARAMETER RunId
    The current full RUN_ID, e.g. redmia3_2026-06-17_r05

.PARAMETER NewRunNumber
    The new run number as an integer, e.g. 3 (becomes r03)

.EXAMPLE
    .\rename_run.ps1 redmia3_2026-06-17_r05 3
#>

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$RunId,

    [Parameter(Mandatory = $true, Position = 1)]
    [int]$NewRunNumber
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if ($RunId -notmatch '^(.*_r)(\d{2})(.*)$') {
    Write-Host "! Cannot parse run number from '$RunId'." -ForegroundColor Red
    Write-Host "  Expected: <device>_<date>_r<NN>[_TYPE]" -ForegroundColor Red
    exit 1
}
$NewRunId = $Matches[1] + ("{0:D2}" -f $NewRunNumber) + $Matches[3]

if ($NewRunId -eq $RunId) {
    Write-Host "! New RUN_ID equals old ($RunId) - nothing to do." -ForegroundColor Yellow
    exit 0
}

Write-Host "$RunId  ->  $NewRunId"
Write-Host ""

$dir   = Get-Location
$files = Get-ChildItem -Path $dir -File | Where-Object { $_.Name -like "*${RunId}*" }

if (-not $files) {
    Write-Host "! No files found containing '$RunId' in $dir." -ForegroundColor Red
    exit 1
}

foreach ($f in $files) {
    $newName = $f.Name -replace [regex]::Escape($RunId), $NewRunId
    Rename-Item -Path $f.FullName -NewName $newName
    Write-Host "  OK $($f.Name)  ->  $newName"
}

# Update run_id= inside the covariates file
$covPath = Join-Path $dir "covariates_${NewRunId}.txt"
if (Test-Path $covPath) {
    $lines   = Get-Content $covPath -Encoding UTF8
    $updated = $lines | ForEach-Object { $_ -replace '^run_id=.*$', "run_id=$NewRunId" }
    [System.IO.File]::WriteAllLines($covPath, $updated, [System.Text.UTF8Encoding]::new($false))
    Write-Host "  OK covariates run_id updated to $NewRunId"
}

Write-Host ""
Write-Host "Done. $($files.Count) file(s) renamed."
