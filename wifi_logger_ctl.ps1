#Requires -Version 5.1
<#
.SYNOPSIS
    WiFi Logger test run controller - Windows PowerShell version of wifi_logger_ctl.sh.

.DESCRIPTION
    Orchestrates a full test run across three logging surfaces:
      - WifiLogger CSV (pulled from device at the end)
      - Filtered adb logcat (tee command printed for a separate terminal)
      - WhatsApp internal log (tee command printed for a separate terminal, rooted devices only)

    Performs NTP clock sync before starting, stamps RUN_START and RUN_END marks
    in the CSV, and records pre/post NTP state for drift verification.

.PARAMETER RunNumber
    Integer run counter. Zero-padded to two digits in the RUN_ID
    (e.g. 3 becomes r03).

.PARAMETER Type
    Optional condition tag appended to the RUN_ID.
    Accepted values: POSCTL, NEGCTL, HYSTCTL. Omit for a normal walk-away run.

.EXAMPLE
    # Normal run, run 3  (device chosen interactively)
    .\wifi_logger_ctl.ps1 3

.EXAMPLE
    # Negative control run, run 1
    .\wifi_logger_ctl.ps1 1 NEGCTL

.EXAMPLE
    # Multi-device setup - set the adb serial to avoid ambiguity
    $env:DEVICE = "R3CX204ABCD"; .\wifi_logger_ctl.ps1 3
#>

param(
    [Parameter(Mandatory = $true, Position = 0,
               HelpMessage = "Run number (e.g. 3 -> r03)")]
    [int]$RunNumber,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$Type = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Ensure the console displays UTF-8 so Unicode box/tick characters render correctly.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# -- Config --------------------------------------------------------------------
$ADB       = "adb"
$SERVICE   = "com.wifilogger/.WifiLoggerService"
$AdbSerial = $env:DEVICE   # optional; set $env:DEVICE before running the script

# -- adb helpers ---------------------------------------------------------------

# Wrapper that prepends -s <serial> when $AdbSerial is set.
# Uses @args so every positional argument - including flags like -n, --es - is
# forwarded verbatim to the external adb process.
function Invoke-Adb {
    if ($AdbSerial) {
        & $ADB -s $AdbSerial @args
    } else {
        & $ADB @args
    }
}

# Shorthand for `adb shell am <...>`
function Invoke-AdbAm {
    Invoke-Adb shell am @args
}

# -- Record NTP state ----------------------------------------------------------
# Reads (does NOT force) the network time state and saves it to $OutFile.
# Uses network_time_update_service - plain `dumpsys network_time` is not valid here.
function Invoke-RecordTime {
    param([string]$OutFile)
    Write-Host "  --- dumpsys network_time_update_service ---"
    $dumpsysCmd = if ($Dev.Rooted) {
        "su -c 'dumpsys network_time_update_service'"
    } else {
        "dumpsys network_time_update_service"
    }
    $lines = @(Invoke-Adb shell $dumpsysCmd)
    $lines | ForEach-Object { Write-Host $_ }
    $lines | Out-File -FilePath $OutFile -Encoding UTF8
    Write-Host "  -------------------------------------------"
    Write-Host "  (saved to $OutFile)"
}

# -- NTP Wi-Fi toggle ----------------------------------------------------------
# Toggles Wi-Fi off/on to prompt Android to re-sync the clock on re-association.
# NOTE: produces a reason=3 locally_generated=1 disconnect - run BEFORE the
# logcat tee starts so this artefact stays out of the run log.
function Invoke-NtpToggle {
    Write-Host "  Toggling Wi-Fi to trigger NTP re-sync..."
    Invoke-Adb shell svc wifi disable
    Start-Sleep -Seconds 2
    Invoke-Adb shell svc wifi enable
    Write-Host "  Waiting for re-association + sync..."
    Start-Sleep -Seconds 8
}

# -- Clock alignment check -----------------------------------------------------
# Compares the laptop clock (reference) against the device clock via adb.
# Returns $true if offset <= 1 second, $false otherwise.
# The adb round-trip is ~50-200 ms; a 1-second gate absorbs this comfortably.
function Test-ClockAlignment {
    $laptopS = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    # Suppress errors - a missing device should give a clear message, not a crash
    $deviceRaw = ""
    try {
        $deviceRaw = (Invoke-Adb shell date +%s 2>$null).Trim() -replace "`r|`n|`t| ", ""
    } catch { }

    if ($deviceRaw -notmatch '^\d{9,11}$') {
        Write-Host "  ! Could not read device clock."
        Write-Host "    Check: device is connected, USB debugging is enabled, and the"
        Write-Host "    'Allow USB debugging' dialog has been accepted on the device."
        if ($deviceRaw) { Write-Host "    (adb returned: '$deviceRaw')" }
        return $false
    }

    $deviceS = [long]$deviceRaw
    $diff     = $laptopS - $deviceS
    $absDiff  = [Math]::Abs($diff)
    $sign     = if ($diff -ge 0) { "+" } else { "" }

    $laptopFmt = [DateTimeOffset]::FromUnixTimeSeconds($laptopS).ToUniversalTime().ToString("HH:mm:ss 'UTC'")
    $deviceFmt = [DateTimeOffset]::FromUnixTimeSeconds($deviceS).ToUniversalTime().ToString("HH:mm:ss 'UTC'")

    Write-Host ("  Laptop : {0}  (epoch {1})" -f $laptopFmt, $laptopS)
    Write-Host ("  Device : {0}  (epoch {1})" -f $deviceFmt, $deviceS)

    if ($absDiff -gt 1) {
        Write-Host ("  Offset : {0}{1}s  X  clocks differ by {2} second(s) - too large" `
            -f $sign, $diff, $absDiff)
        return $false
    } else {
        Write-Host ("  Offset : {0}{1}s  OK  within 1-second tolerance" -f $sign, $diff)
        return $true
    }
}

# -- Forced root NTP sync ------------------------------------------------------
# Fallback if the toggle did not refresh the clock.
function Invoke-NtpForce {
    if (-not $Dev.Rooted) {
        Write-Host "  Skipping forced NTP sync (device not rooted)." -ForegroundColor Yellow
        return
    }
    Write-Host "  Forcing NTP sync via root..."
    Invoke-Adb shell "su -c 'dumpsys network_time_update_service sync'"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ! Forced sync failed (root unavailable?)."
    }
    Start-Sleep -Seconds 3
}

# -- POSCTL timestamp logger ---------------------------------------------------
# Writes $Message to both the console and the POSCTL times log file.
# $PosctlTimesLog must be set in the calling scope before using this.
function Write-TLog {
    param([string]$Message)
    Write-Host $Message
    Add-Content -Path $PosctlTimesLog -Value $Message -Encoding UTF8
}

# -- Terminal auto-open --------------------------------------------------------
# Opens a new terminal window/tab and runs $Command in it.
# Writes the command to a temp .ps1 script to avoid quoting issues.
# Prefers Windows Terminal (wt.exe) for a new tab; falls back to a new window.
# $KeepOpen = $false omits -NoExit so the tab closes when the command finishes
# (used in POSCTL mode where windows are auto-terminated after the run).
function Open-TerminalWindow {
    param(
        [string]$Title,
        [string]$Command,
        [bool]$KeepOpen = $true
    )
    $workdir = (Get-Location).Path

    $tmpFile = [System.IO.Path]::GetTempFileName() + ".ps1"
    "Set-Location '$workdir'" | Out-File -FilePath $tmpFile -Encoding UTF8
    $Command | Add-Content -Path $tmpFile -Encoding UTF8

    $psArgs = if ($KeepOpen) { @("-NoExit", "-File", $tmpFile) } else { @("-File", $tmpFile) }

    if (Get-Command wt.exe -ErrorAction SilentlyContinue) {
        # Pass as a single string so wt.exe receives a properly-formed command line.
        # Quoting $Title handles titles with spaces (e.g. "WifiLogger Watch").
        # The -- separator tells wt.exe that everything after it is the command to run,
        # preventing it from interpreting powershell flags as wt.exe flags.
        $quotedFile = '"' + $tmpFile + '"'
        $noExit     = if ($KeepOpen) { "-NoExit " } else { "" }
        $wtArgStr   = "-w 0 nt --title `"$Title`" -- powershell.exe ${noExit}-File $quotedFile"
        Start-Process wt.exe -ArgumentList $wtArgStr
    } else {
        Start-Process powershell.exe -ArgumentList $psArgs
    }
}

# -- Device connectivity check -------------------------------------------------
# Uses get-state which returns immediately - unlike adb shell which hangs when
# no device is present.
function Test-DeviceConnected {
    $state = (Invoke-Adb get-state 2>$null).Trim()
    return ($state -eq "device")
}

# -- App presence check --------------------------------------------------------
function Test-AppInstalled {
    $result = Invoke-Adb shell pm list packages com.wifilogger 2>$null
    return ($result -match "com\.wifilogger")
}

# -- Laptop NTP sync -----------------------------------------------------------
# Forces a Windows Time resync before comparing clocks with the device.
# Failure is non-fatal - the clock alignment check below will catch any drift.
function Invoke-SyncLaptopClock {
    Write-Host "Syncing laptop clock..."
    $result = & w32tm /resync /force 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  OK Laptop clock synced."
    } else {
        Write-Host "  ! w32tm resync failed - continuing anyway." -ForegroundColor Yellow
        Write-Host "    ($result)" -ForegroundColor Yellow
    }
}

# -- Device registry -----------------------------------------------------------
$DeviceNames  = @("Samsung S25 Edge", "Google Pixel 10", "Samsung Galaxy A52s", "Xiaomi Redmi A3")
$DeviceIds    = @("s25edge",           "pixel10",          "a52s",                "redmia3")
$DeviceRooted = @($true,               $true,              $true,                 $false)

function Select-Device {
    Write-Host "Select device:"
    for ($i = 0; $i -lt $DeviceNames.Count; $i++) {
        $tag = if (-not $DeviceRooted[$i]) { "  [not rooted - no WhatsApp log]" } else { "" }
        Write-Host ("  {0}. {1}{2}" -f ($i + 1), $DeviceNames[$i], $tag)
    }
    Write-Host ""

    while ($true) {
        $raw = Read-Host "Enter number (1-$($DeviceNames.Count))"
        $n   = 0
        if ([int]::TryParse($raw.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $DeviceNames.Count) {
            $idx = $n - 1
            return [PSCustomObject]@{
                Model   = $DeviceIds[$idx]
                Display = $DeviceNames[$idx]
                Rooted  = $DeviceRooted[$idx]
            }
        }
        Write-Host "  Please enter a number between 1 and $($DeviceNames.Count)."
    }
}

# -- Main ----------------------------------------------------------------------

Write-Host ""
Write-Host "=== WiFi Logger Control ==="
Write-Host ""
$Dev = Select-Device
Write-Host "  Selected: $($Dev.Display) (id=$($Dev.Model))"
Write-Host ""

$RunN  = "{0:D2}" -f $RunNumber
$RunId = "$($Dev.Model)_$(Get-Date -Format 'yyyy-MM-dd')_r$RunN"
if ($Type) { $RunId = "${RunId}_$Type" }

$AdbPrefix = if ($AdbSerial) { "$ADB -s $AdbSerial" } else { $ADB }

Write-Host "RUN_ID: $RunId"
if ($AdbSerial) { Write-Host "ADB serial: $AdbSerial" }
Write-Host ""

# -- Pre-check: ADB device -----------------------------------------------------
Write-Host "Checking ADB connection..."
if (Test-DeviceConnected) {
    Write-Host "  OK $($Dev.Display) is connected and authorized."
} else {
    Write-Host "  ! No authorized ADB device found." -ForegroundColor Red
    Write-Host "    Check:" -ForegroundColor Red
    Write-Host "      1. USB cable is connected" -ForegroundColor Red
    Write-Host "      2. USB debugging is enabled on the device" -ForegroundColor Red
    Write-Host "      3. The 'Allow USB debugging' dialog has been accepted on the device" -ForegroundColor Red
    if ($AdbSerial) {
        Write-Host "      - ADB serial '$AdbSerial' is set - run 'adb devices' to confirm it appears" -ForegroundColor Red
    }
    exit 1
}
Write-Host ""

# -- Pre-check: app installed --------------------------------------------------
Write-Host "Checking WifiLogger app on device..."
if (Test-AppInstalled) {
    Write-Host "  OK com.wifilogger found on $($Dev.Display)."
} else {
    Write-Host "  ! WifiLogger is not installed on $($Dev.Display)." -ForegroundColor Red
    Write-Host "    Build and install it first:" -ForegroundColor Red
    Write-Host "      .\gradlew.bat installDebug" -ForegroundColor Red
    Write-Host "    or use Android Studio -> Run" -ForegroundColor Red
    exit 1
}
Write-Host ""

# -- Pre-check: clock alignment ------------------------------------------------
# Sync the laptop first, then compare against the device.
# Both clocks must agree within 1 second before the NTP toggle runs, establishing
# a clean baseline. Retries until aligned or the operator aborts.
Write-Host "Pre-check - clock alignment (laptop vs device)"
Invoke-SyncLaptopClock
Write-Host ""
while ($true) {
    if (Test-ClockAlignment) {
        Write-Host "  OK Clocks aligned."
        break
    }
    Write-Host ""
    Write-Host "  Possible fixes:" -ForegroundColor Yellow
    Write-Host "    - Wait a few seconds for device NTP to settle, then retry" -ForegroundColor Yellow
    Write-Host "    - On device: Settings -> General Management -> Date and Time -> Auto date/time ON" -ForegroundColor Yellow
    Write-Host "    - Ensure the device has a working internet connection" -ForegroundColor Yellow
    Write-Host ""
    $retry = Read-Host "  Retry? (y/N)"
    if ($retry.Trim().ToLower() -ne "y") {
        Write-Host "Aborted - clock alignment is required to proceed."
        exit 1
    }
}
Write-Host ""

# -- Step 0 - NTP time sync (BEFORE starting the tee logs) --------------------
# Toggles Wi-Fi so the device re-syncs its clock via NTP on re-association, then
# records the NTP state as the pre-run baseline for drift analysis.
# Must run BEFORE the logcat tee starts - the toggle itself produces a
# reason=3 locally_generated=1 disconnect that must not appear in run data.
Write-Host "Step 0 - NTP time sync"
Invoke-NtpToggle
Invoke-RecordTime "ntp_${RunId}_pre.txt"
Write-Host ""

# Re-verify alignment after the toggle. If still off, attempt a forced root sync
# once automatically, then fall back to the same retry loop as the pre-check.
Write-Host "Post-toggle clock check..."
$forceTried = $false
while ($true) {
    if (Test-ClockAlignment) {
        Write-Host "  OK Clocks aligned. Pre-run time recorded (ntp_${RunId}_pre.txt)."
        break
    }
    if (-not $forceTried) {
        Write-Host "  Clocks still off after toggle - trying forced root sync..." -ForegroundColor Yellow
        Invoke-NtpForce
        Invoke-RecordTime "ntp_${RunId}_pre.txt"
        $forceTried = $true
    } else {
        Write-Host ""
        Write-Host "  Possible fixes:" -ForegroundColor Yellow
        Write-Host "    - Ensure the device has internet access for NTP" -ForegroundColor Yellow
        Write-Host "    - On device: Settings -> General Management -> Date and Time -> Auto date/time ON" -ForegroundColor Yellow
        Write-Host ""
        $retry = Read-Host "  Retry? (y/N)"
        if ($retry.Trim().ToLower() -ne "y") {
            Write-Host "Aborted - clock alignment is required to proceed."
            exit 1
        }
    }
}
Write-Host ""

# -- Clear logcat buffer -------------------------------------------------------
# Purge the ring buffer so tee files and the watch window contain only events
# from this run, not pre-existing history.
Write-Host "Clearing logcat buffer..."
Invoke-Adb logcat -c
Write-Host "  OK Logcat buffer cleared."
Write-Host ""

# -- Open tee terminals --------------------------------------------------------
# In POSCTL mode the windows are auto-terminated after the run; KeepOpen=$false
# omits -NoExit so each tab closes cleanly once its adb process is killed.
$teeKeepOpen = ($Type -ne "POSCTL")

$LogcatCmd = "$AdbPrefix logcat -b all -v threadtime | Tee-Object -FilePath logcat_${RunId}.log"
Open-TerminalWindow -Title "Logcat" -Command $LogcatCmd -KeepOpen $teeKeepOpen
Write-Host "  OK Logcat terminal opened."
Write-Host ""

if ($Dev.Rooted) {
    $WaCmd = "$AdbPrefix shell `"su -c 'tail -f /data/data/com.whatsapp/files/Logs/whatsapp.log'`" | Tee-Object -FilePath WhatsApp_${RunId}.log"
    Open-TerminalWindow -Title "WhatsApp" -Command $WaCmd -KeepOpen $teeKeepOpen
    Write-Host "  OK WhatsApp terminal opened."
    Write-Host ""
} else {
    Write-Host "  +-----------------------------------------------------------------+"
    Write-Host "  |  $($Dev.Display) is not rooted.                                 |"
    Write-Host "  |  WhatsApp internal logs require root - skipping that terminal.  |"
    Write-Host "  |  WA latency metrics will be blank for this device.              |"
    Write-Host "  +-----------------------------------------------------------------+"
    Write-Host ""
}

# -- Watch terminal ------------------------------------------------------------
# Narrow WifiLoggerService-only view - no wpa_supplicant noise.
# The operator watches this window for CB_WIFI_LOST to trigger the run-end mark.
# Not opened in POSCTL mode (fully automated; no human trigger needed).
if ($Type -ne "POSCTL") {
    $WatchCmd = "$AdbPrefix logcat -s WifiLoggerService:V | Select-String 'CB_WIFI_LOST'"
    Open-TerminalWindow -Title "WifiLogger Watch" -Command $WatchCmd -KeepOpen $true
    Write-Host "  OK Watch terminal opened (WifiLogger events only - CB_WIFI_LOST trigger)."
    Write-Host ""
}

if ($Type -eq "POSCTL") {
    if ($Dev.Rooted) {
        Read-Host "Press ENTER once both tee commands are running" | Out-Null
    } else {
        Read-Host "Press ENTER once the logcat tee command is running" | Out-Null
    }
} else {
    if ($Dev.Rooted) {
        Read-Host "Press ENTER once all three terminals are running (logcat tee, WhatsApp tee, watch)" | Out-Null
    } else {
        Read-Host "Press ENTER once both terminals are running (logcat tee, watch)" | Out-Null
    }
}
Write-Host ""

# -- Step 1 - Start logging ----------------------------------------------------
Write-Host "Step 1/4 - Start Logging"
Read-Host "Press ENTER to start logging" | Out-Null
Invoke-AdbAm start-foreground-service -n $SERVICE -a com.wifilogger.START
Write-Host "  OK Logging started."
Write-Host ""

# -- Step 2 - Run Start mark ---------------------------------------------------
# Stamps RUN_START in the CSV - this is t=0 for distance and latency calculations.
Write-Host "Step 2/4 - Run Start (mark)"
Read-Host "Press ENTER at GO to stamp run start" | Out-Null
Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.MARK --es run_id $RunId --es label "${RunId}_START"
$MarkStartTime = Get-Date   # used to compute elapsed walk time at run end
Write-Host "  OK RUN_START marked ($RunId)."
Write-Host ""

if ($Type -eq "POSCTL") {
    # -- POSCTL: automated WiFi toggle cycles ----------------------------------
    # Runs N disable/enable cycles with timestamps, then automatically stamps
    # the run end mark and stops logging - no operator input needed.
    $PosctlCycles      = 50
    $PosctlDisableWait = 5    # seconds after disable  (allow CB_WIFI_LOST to fire)
    $PosctlEnableWait  = 20   # seconds after enable   (CB_WIFI_AVAILABLE typically arrives 3-10s post-enable; 20s gives ~10s margin)
    $PosctlTimesLog    = "posctl_times_${RunId}.log"

    Write-Host "POSCTL mode - $PosctlCycles automated WiFi toggle cycles"
    Write-Host "  disable wait: ${PosctlDisableWait}s   enable wait: ${PosctlEnableWait}s"
    Write-TLog "POSCTL run: $RunId  cycles=$PosctlCycles  disable_wait=${PosctlDisableWait}s  enable_wait=${PosctlEnableWait}s"
    Write-Host ""

    for ($i = 1; $i -le $PosctlCycles; $i++) {
        Write-TLog "  Cycle $i/$PosctlCycles"
        Write-TLog ("    [{0}] disabling WiFi..." -f (Get-Date -Format 'HH:mm:ss'))
        Invoke-Adb shell svc wifi disable
        Write-TLog ("    [{0}] disabled - waiting ${PosctlDisableWait}s..." -f (Get-Date -Format 'HH:mm:ss'))
        Start-Sleep -Seconds $PosctlDisableWait
        Write-TLog ("    [{0}] enabling WiFi..." -f (Get-Date -Format 'HH:mm:ss'))
        Invoke-Adb shell svc wifi enable
        Write-TLog ("    [{0}] enabled - waiting ${PosctlEnableWait}s for reconnect..." -f (Get-Date -Format 'HH:mm:ss'))
        Start-Sleep -Seconds $PosctlEnableWait
        Write-TLog ("    [{0}] cycle $i complete." -f (Get-Date -Format 'HH:mm:ss'))
        Write-Host ""
    }

    # -- Step 3 - Run End mark [auto] ------------------------------------------
    Write-TLog ("  [{0}] Step 3/4 - Run End (mark)  [auto]" -f (Get-Date -Format 'HH:mm:ss'))
    Write-Host "Step 3/4 - Run End (mark)  [auto]"
    Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.MARK --es run_id $RunId --es label "${RunId}_END"
    Write-Host "  OK RUN_END marked ($RunId)."
    Write-Host ""

    # -- Step 4 - Stop logging [auto] ------------------------------------------
    Write-TLog ("  [{0}] Step 4/4 - Stop Logging  [auto]" -f (Get-Date -Format 'HH:mm:ss'))
    Write-Host "Step 4/4 - Stop Logging  [auto]"
    Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.STOP
    Write-Host "  OK Logging stopped."
    Write-Host ""

    # -- Terminate logcat / WhatsApp terminal windows --------------------------
    # Kill the adb streaming processes - Tee-Object gets EOF, the temp script
    # exits, and the tab closes automatically (KeepOpen=$false was set above).
    Write-Host "Terminating logcat/WhatsApp terminal windows..."
    Get-CimInstance Win32_Process -Filter "Name='adb.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'logcat|tail\s+-f' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
    Start-Sleep -Seconds 1
    Write-Host "  OK Terminal windows closed."
    Write-Host ""

} else {
    # -- Steps 3 & 4 - manual (normal / NEGCTL / HYSTCTL) ---------------------
    # -- Step 3 - Run End mark -------------------------------------------------
    # ENTER is first to preserve timing, then distance is collected.
    # Speed is computed from distance / elapsed time (start mark to end mark).
    Write-Host "Step 3/4 - Run End (mark)"
    Read-Host "Press ENTER after onLost is confirmed to stamp run end" | Out-Null
    $MarkEndTime = Get-Date
    $ElapsedS    = [math]::Round(($MarkEndTime - $MarkStartTime).TotalSeconds, 1)
    $DistM = (Read-Host "  Distance at disconnect (metres, ENTER to skip / enter later)").Trim()
    if ($DistM) {
        Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.MARK `
            --es run_id $RunId --es label "${RunId}_END" --es distance_m $DistM
        Write-Host "  OK RUN_END marked ($RunId, distance_m=${DistM}m)."
    } else {
        Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.MARK `
            --es run_id $RunId --es label "${RunId}_END"
        Write-Host "  OK RUN_END marked ($RunId) - distance not recorded yet."
        Write-Host "    Run  .\amend_run.ps1 $RunId <metres>  to add it later."
    }
    Write-Host ""

    # -- Step 4 - Stop logging -------------------------------------------------
    Write-Host "Step 4/4 - Stop Logging"
    Read-Host "Press ENTER to stop logging" | Out-Null
    Invoke-AdbAm startservice -n $SERVICE -a com.wifilogger.STOP
    Write-Host "  OK Logging stopped."
    Write-Host ""

    # -- Per-run covariates sidecar --------------------------------------------
    Write-Host "Per-run covariates (press ENTER to skip):"
    $CovPocket = ""
    while ($true) {
        $raw = (Read-Host "  Pocket side (l/r, ENTER to skip)").Trim().ToLower()
        if ($raw -eq "") { break }
        if ($raw -eq "l") { $CovPocket = "left";  break }
        if ($raw -eq "r") { $CovPocket = "right"; break }
        Write-Host "    Please enter l or r."
    }
    $CovFile   = "covariates_${RunId}.txt"
    $lines     = [System.Collections.Generic.List[string]]::new()
    $lines.Add("run_id=$RunId")
    $lines.Add("elapsed_walk_s=$ElapsedS")
    if ($DistM) {
        $lines.Add("distance_m=$DistM")
        if ($ElapsedS -gt 0) {
            $SpeedMps = [math]::Round([double]$DistM / $ElapsedS, 3)
            $lines.Add("speed_mps_computed=$SpeedMps")
        }
    } else {
        $lines.Add("distance_pending=true")
    }
    if ($CovPocket) { $lines.Add("pocket_side=$CovPocket") }
    $lines | Out-File -FilePath $CovFile -Encoding UTF8
    Write-Host "  OK Covariates saved to $CovFile"
    Write-Host ""
}

# -- Pull the CSV, renamed with RUN_ID -----------------------------------------
Write-Host "Pulling log and renaming with RUN_ID..."
$src = (Invoke-Adb shell 'ls /sdcard/Android/data/com.wifilogger/files/*.csv | tail -1').Trim() -replace "`r", ""
if ($src) {
    Invoke-Adb pull $src "wifi_${RunId}.csv"
    Write-Host "  OK Pulled to wifi_${RunId}.csv"
} else {
    Write-Host "  ! Could not locate CSV on device; pull manually:"
    Write-Host '    First get the latest CSV path:'
    Write-Host ('      ' + $AdbPrefix + ' shell "ls /sdcard/Android/data/com.wifilogger/files/*.csv | tail -1"')
    Write-Host '    Then pull it manually:'
    Write-Host ('      ' + $AdbPrefix + ' pull <remote-csv-path> "wifi_' + $RunId + '.csv"')
}
Write-Host ""

# -- Post-run NTP drift check --------------------------------------------------
Write-Host "Recording post-run time (drift check)..."
Invoke-RecordTime "ntp_${RunId}_post.txt"
Write-Host ""

Write-Host "Done. Post-run check:"
if ($Dev.Rooted) {
    Write-Host "  - confirm logcat_${RunId}.log, WhatsApp_${RunId}.log, wifi_${RunId}.csv all exist and are non-empty"
} else {
    Write-Host "  - confirm logcat_${RunId}.log, wifi_${RunId}.csv exist and are non-empty"
    Write-Host "  - (WhatsApp log not collected - $($Dev.Display) is not rooted)"
}
if ($Type -eq "POSCTL") {
    Write-Host "  - confirm posctl_times_${RunId}.log exists and contains all cycle timestamps"
}
if ($Type -ne "POSCTL") {
    Write-Host "  - confirm covariates_${RunId}.txt contains distance_m and other per-run covariates"
}
Write-Host "  - confirm the disconnect reads 'locally_generated=1' (reason=0 for a walk-away run)"
Write-Host "  - compare ntp_${RunId}_pre.txt vs ntp_${RunId}_post.txt - drift should be negligible"
Write-Host ""

Write-Host "Ingest command:"
if ($Dev.Rooted) {
    Write-Host "  python3 processor/ingest.py ``"
    Write-Host "    --csv      wifi_${RunId}.csv ``"
    Write-Host "    --logcat   logcat_${RunId}.log ``"
    Write-Host "    --whatsapp WhatsApp_${RunId}.log ``"
    Write-Host "    --ntp-pre  ntp_${RunId}_pre.txt ``"
    if ($Type -ne "POSCTL") {
        Write-Host "    --ntp-post ntp_${RunId}_post.txt ``"
        Write-Host "    --covariates covariates_${RunId}.txt"
    } else {
        Write-Host "    --ntp-post ntp_${RunId}_post.txt"
    }
} else {
    Write-Host "  python3 processor/ingest.py ``"
    Write-Host "    --csv      wifi_${RunId}.csv ``"
    Write-Host "    --logcat   logcat_${RunId}.log ``"
    Write-Host "    --ntp-pre  ntp_${RunId}_pre.txt ``"
    if ($Type -ne "POSCTL") {
        Write-Host "    --ntp-post ntp_${RunId}_post.txt ``"
        Write-Host "    --covariates covariates_${RunId}.txt"
    } else {
        Write-Host "    --ntp-post ntp_${RunId}_post.txt"
    }
}
