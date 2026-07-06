#Requires -Version 5.1
<#
.SYNOPSIS
    Patch a deferred distance into a run's covariates file and CSV.

.DESCRIPTION
    Use this when distance could not be entered at run-end time.
    Updates covariates_<RUN_ID>.txt and wifi_<RUN_ID>.csv with distance_m.

    Distance resolution (first match wins):
      1. DistanceM argument
      2. distance_m already stored in covariates_<RUN_ID>.txt
      3. distance_m already stored in wifi_<RUN_ID>.csv (RUN_END extras)

.PARAMETER RunId
    The full RUN_ID string, e.g. s25edge_2026-06-11_r02

.PARAMETER DistanceM
    Walk distance in metres, e.g. 14.5 (optional if already stored in either file)

.EXAMPLE
    .\amend_run.ps1 s25edge_2026-06-11_r02 14.5
    .\amend_run.ps1 s25edge_2026-06-11_r02
#>

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$RunId,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$DistanceM = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$inv      = [System.Globalization.CultureInfo]::InvariantCulture
$numStyle = [System.Globalization.NumberStyles]::Float

$CovFile = Join-Path (Get-Location) "covariates_${RunId}.txt"
$CsvFile = Join-Path (Get-Location) "wifi_${RunId}.csv"

if (-not (Test-Path $CovFile)) {
    Write-Host "! covariates_${RunId}.txt not found in $(Get-Location)." -ForegroundColor Red
    exit 1
}

# -- Read covariates ----------------------------------------------------------
$covLines = Get-Content $CovFile -Encoding UTF8
$elapsedS  = 0.0
$covDistStr = ""
foreach ($line in $covLines) {
    if ($line -match '^elapsed_walk_s=(.+)$') {
        [double]::TryParse($Matches[1], $numStyle, $inv, [ref]$elapsedS) | Out-Null
    }
    if ($line -match '^distance_m=(.+)$') { $covDistStr = $Matches[1] }
}

# -- Read CSV RUN_END distance ------------------------------------------------
$csvDistStr = ""
if (Test-Path $CsvFile) {
    foreach ($line in (Get-Content $CsvFile -Encoding UTF8)) {
        $parts = $line -split ',', 9
        if ($parts.Count -ge 9 -and $parts[2].Trim() -eq 'RUN_END') {
            if ($parts[8] -match 'distance_m=([^,]+)') { $csvDistStr = $Matches[1] }
            break
        }
    }
}

# -- Resolve distance ---------------------------------------------------------
$finalDist = if ($DistanceM)   { $DistanceM }
             elseif ($covDistStr) { $covDistStr }
             elseif ($csvDistStr) { $csvDistStr }
             else               { "" }

if (-not $finalDist) {
    Write-Host "! No distance_m found. Pass it as an argument or ensure it exists in the covariates or CSV file." -ForegroundColor Red
    exit 1
}

$distVal = 0.0
if (-not [double]::TryParse($finalDist, $numStyle, $inv, [ref]$distVal) -or $distVal -le 0) {
    Write-Host "! distance_m must be a positive number (got: '$finalDist')." -ForegroundColor Red
    exit 1
}

$src = if ($DistanceM)      { "argument" }
       elseif ($covDistStr) { "covariates" }
       else                 { "CSV" }
Write-Host "  distance_m=${finalDist}m (from $src)"
Write-Host ""

# -- Update covariates --------------------------------------------------------
$kept = $covLines | Where-Object {
    $_ -notmatch '^distance_m=' -and
    $_ -notmatch '^speed_mps_computed=' -and
    $_ -notmatch '^distance_pending='
}
$out = @($kept) + @("distance_m=$finalDist")
if ($elapsedS -gt 0) {
    $speed = [math]::Round($distVal / $elapsedS, 3)
    $out += "speed_mps_computed=$speed"
}
[System.IO.File]::WriteAllLines($CovFile, $out, [System.Text.UTF8Encoding]::new($false))
Write-Host "  OK covariates_${RunId}.txt: distance_m=${finalDist}m"
if ($elapsedS -gt 0) {
    Write-Host "  OK speed_mps_computed=$([math]::Round($distVal / $elapsedS, 3)) (elapsed=${elapsedS}s)"
}

# -- Update CSV ---------------------------------------------------------------
if (-not (Test-Path $CsvFile)) {
    Write-Host "  ! wifi_${RunId}.csv not found - distance not patched in CSV." -ForegroundColor Yellow
} else {
    $csvLines   = Get-Content $CsvFile -Encoding UTF8
    $csvPatched = $false
    $newCsvLines = $csvLines | ForEach-Object {
        $parts = $_ -split ',', 9
        if ($parts.Count -ge 9 -and $parts[2].Trim() -eq 'RUN_END') {
            $extras = $parts[8]
            if ($extras -match 'distance_m=') {
                $parts[8] = $extras -replace 'distance_m=[^,]*', "distance_m=$finalDist"
            } else {
                $parts[8] = if ($extras) { "${extras},distance_m=$finalDist" } else { "distance_m=$finalDist" }
            }
            $script:csvPatched = $true
            $parts -join ','
        } else {
            $_
        }
    }
    if ($csvPatched) {
        [System.IO.File]::WriteAllLines($CsvFile, $newCsvLines, [System.Text.UTF8Encoding]::new($false))
        Write-Host "  OK wifi_${RunId}.csv: RUN_END distance_m=${finalDist}m"
    } else {
        Write-Host "  ! No RUN_END row found in wifi_${RunId}.csv." -ForegroundColor Yellow
    }
}
