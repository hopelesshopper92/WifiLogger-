#!/usr/bin/env bash
set -euo pipefail

# ── Config ───────────────────────────────────────────────────────────────────
ADB="adb"
SERVICE="com.wifilogger/.WifiLoggerService"
DEVICE="${DEVICE:-}"   # optional adb serial; export DEVICE=... or leave blank

# adb wrapper that honours an optional device serial
adb_() { if [[ -n "$DEVICE" ]]; then "$ADB" -s "$DEVICE" "$@"; else "$ADB" "$@"; fi; }
run()  { adb_ shell am "$@"; }

# Capture network time service state to a file and echo it.
# Uses the service that actually works on-device: `network_time_update_service`
# (plain `dumpsys network_time` is not a valid service here). No `sync` arg here
# so this READS state rather than forcing a sync.
record_time() {  # $1 = output file
  echo "  --- dumpsys network_time_update_service ---"
  if [[ "${ROOTED:-1}" -eq 1 ]]; then
    adb_ shell "su -c 'dumpsys network_time_update_service'" | tee "$1"
  else
    adb_ shell "dumpsys network_time_update_service" | tee "$1"
  fi
  echo "  -------------------------------------------"
  echo "  (saved to $1)"
}

# Natural NTP trigger: toggle Wi-Fi so Android re-syncs on re-association.
# NOTE: this produces a 'reason=3 locally_generated=1' disconnect, so it is run
# BEFORE the logcat tee starts to keep that artefact out of the run log.
ntp_toggle() {
  echo "  Toggling Wi-Fi to trigger NTP re-sync..."
  adb_ shell svc wifi disable
  sleep 2
  adb_ shell svc wifi enable
  echo "  Waiting for re-association + sync..."
  sleep 8
}

# Format a unix epoch (seconds) as HH:MM:SS UTC.
# Tries GNU date (-d), then BSD date (-r), then python3 as a final fallback.
fmt_epoch() {
  local e=$1
  date -u -d "@$e" '+%H:%M:%S UTC' 2>/dev/null && return
  date -u -r  "$e" '+%H:%M:%S UTC' 2>/dev/null && return
  python3 -c "import datetime; print(datetime.datetime.utcfromtimestamp($e).strftime('%H:%M:%S UTC'))" 2>/dev/null && return
  echo "epoch $e"
}

# Compare laptop clock against device clock.
# Returns 0 (pass) if offset ≤ 1 second, 1 (fail) otherwise.
# The adb round-trip is ~50-200 ms; a 1-second gate absorbs this comfortably.
check_clock_alignment() {
  local laptop_s device_raw device_s diff abs_diff

  laptop_s=$(date +%s)

  # Guard with || true so a missing/disconnected device doesn't trigger set -e
  device_raw=""
  device_raw=$(adb_ shell date +%s 2>/dev/null) || true
  device_raw=$(printf '%s' "$device_raw" | tr -d '\r\n ')

  if ! [[ "$device_raw" =~ ^[0-9]{9,11}$ ]]; then
    echo "  ! Could not read device clock."
    echo "    Check: device is connected, USB debugging is enabled, and the"
    echo "    'Allow USB debugging' dialog has been accepted on the device."
    [[ -n "$device_raw" ]] && echo "    (adb returned: '$device_raw')"
    return 1
  fi

  device_s="$device_raw"
  diff=$(( laptop_s - device_s ))
  abs_diff=${diff#-}   # strip leading minus → absolute value

  printf "  Laptop : %s  (epoch %s)\n" "$(fmt_epoch "$laptop_s")" "$laptop_s"
  printf "  Device : %s  (epoch %s)\n" "$(fmt_epoch "$device_s")" "$device_s"

  if (( abs_diff > 1 )); then
    printf "  Offset : %+ds  ✗  clocks differ by %d second(s) — too large\n" \
      "$diff" "$abs_diff"
    return 1
  else
    printf "  Offset : %+ds  ✓  within 1-second tolerance\n" "$diff"
    return 0
  fi
}

# Forced root sync (fallback if the toggle did not refresh the clock).
ntp_force() {
  if [[ "${ROOTED:-1}" -eq 0 ]]; then
    echo "  Skipping forced NTP sync (device not rooted)."
    return
  fi
  echo "  Forcing NTP sync via root..."
  adb_ shell "su -c 'dumpsys network_time_update_service sync'" || \
    echo "  ! Forced sync failed (root unavailable?)."
  sleep 3
}

# ── Terminal auto-open ─────────────────────────────────────────────────────────
# Opens a new terminal window/tab and runs $cmd in it.
# Writes the command to a temp script to avoid quoting issues.
# Returns 1 on unsupported platforms (native Linux) so the caller prints a fallback.
open_terminal_window() {
  local title="$1" cmd="$2" end_cmd="${3:-exec bash}"
  local workdir; workdir="$(pwd)"

  # For WSL: write the temp script to the Windows TEMP dir so it is reachable
  # from any WSL instance. wt.exe may launch a different distro whose /tmp is
  # separate, but all WSL instances share the same Windows FS at /mnt/c/...
  local tmp_dir="/tmp"
  if grep -qi microsoft /proc/version 2>/dev/null; then
    local win_tmp
    win_tmp=$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r\n')
    [[ -n "$win_tmp" ]] && tmp_dir=$(wslpath "$win_tmp" 2>/dev/null) || true
  fi

  # macOS BSD mktemp requires X's at the end — no suffix allowed.
  local tmp
  tmp=$(mktemp "${tmp_dir}/wifilogger_XXXXXX") || return 1
  {
    echo "#!/usr/bin/env bash"
    printf 'cd %q\n' "$workdir"
    printf 'printf "\\033]0;%%s\\007" "%s"\n' "$title"  # set terminal window title
    echo "$cmd"
    echo "$end_cmd"
  } > "$tmp"
  chmod +x "$tmp"

  if [[ "$(uname)" == "Darwin" ]]; then
    if pgrep -xq "iTerm2" 2>/dev/null; then
      osascript \
        -e 'tell application "iTerm2"' \
        -e '  tell current window' \
        -e '    create tab with default profile' \
        -e "    tell current session of current tab to write text \"$tmp\"" \
        -e '  end tell' \
        -e 'end tell'
    else
      osascript -e "tell application \"Terminal\" to do script \"$tmp\""
    fi

  elif grep -qi microsoft /proc/version 2>/dev/null; then
    # WSL: open a new WSL tab in Windows Terminal; fall back to cmd /c start.
    # bash -i sources ~/.bashrc so ANDROID_ADB_SERVER_ADDRESS is set in the new tab.
    if command -v wt.exe &>/dev/null; then
      wt.exe -w 0 nt --title "$title" wsl.exe bash -i "$tmp"
    else
      local winpath; winpath=$(wslpath -w "$tmp")
      cmd.exe /c "start \"$title\" wsl.exe bash -i \"$winpath\""
    fi

  else
    rm -f "$tmp"
    return 1  # native Linux — caller will print the command instead
  fi
}

# ── Device connectivity check ─────────────────────────────────────────────────
# Uses get-state which returns immediately — unlike adb shell which hangs when
# no device is present.
check_device_connected() {
  adb_ get-state 2>/dev/null | grep -q "^device$"
}

# ── App presence check ────────────────────────────────────────────────────────
check_app_installed() {
  adb_ shell pm list packages com.wifilogger 2>/dev/null | grep -q "com.wifilogger"
}

# ── Laptop NTP sync ───────────────────────────────────────────────────────────
# Forces an NTP step on the laptop before comparing clocks with the device.
# Failures are non-fatal — the clock alignment check below will catch any drift.
sync_laptop_clock() {
  echo "Syncing laptop clock..."
  if [[ "$(uname)" == "Darwin" ]]; then
    sudo sntp -sS time.apple.com
  elif grep -qi microsoft /proc/version 2>/dev/null; then
    # WSL2's clock drifts from the Windows host after sleep/wake; re-read the RTC.
    sudo hwclock --hctosys
  else
    if command -v chronyc &>/dev/null; then
      sudo chronyc makestep
    elif command -v ntpdate &>/dev/null; then
      sudo ntpdate -u pool.ntp.org
    else
      echo "  ! No NTP sync tool found (tried chronyc, ntpdate). Skipping."
      return 0
    fi
  fi
  echo "  ✓ Laptop clock synced."
}

# ── Device registry ───────────────────────────────────────────────────────────
DEVICE_NAMES=("Samsung S25 Edge" "Google Pixel 10" "Samsung Galaxy A52s" "Xiaomi Redmi A3")
DEVICE_IDS=("s25edge"            "pixel10"          "a52s"                "redmia3")
DEVICE_ROOTED=(1                  1                  1                     0)

select_device() {
  echo "Select device:"
  for i in "${!DEVICE_NAMES[@]}"; do
    local tag=""
    [[ "${DEVICE_ROOTED[$i]}" -eq 0 ]] && tag="  [not rooted — no WhatsApp log]"
    echo "  $((i+1)). ${DEVICE_NAMES[$i]}${tag}"
  done
  echo
  while true; do
    read -rp "Enter number (1-${#DEVICE_NAMES[@]}): " choice
    if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice >= 1 && choice <= ${#DEVICE_NAMES[@]} )); then
      local idx=$(( choice - 1 ))
      MODEL="${DEVICE_IDS[$idx]}"
      DEVICE_DISPLAY="${DEVICE_NAMES[$idx]}"
      ROOTED="${DEVICE_ROOTED[$idx]}"
      return
    fi
    echo "  Please enter a number between 1 and ${#DEVICE_NAMES[@]}."
  done
}

# ── Build the RUN_ID ─────────────────────────────────────────────────────────
# One identifier, reused across all three logging surfaces and the MARK label.
RUN_N="${1:-}"
TYPE="${2:-}"   # optional tag: POSCTL | NEGCTL | HYSTCTL  (blank for a normal run)

if [[ -z "$RUN_N" ]]; then
  echo "Usage: $0 <run-number> [POSCTL|NEGCTL|HYSTCTL]"
  echo "Example: $0 3"
  echo "Example: $0 3 NEGCTL"
  exit 1
fi

echo "=== WiFi Logger Control ==="
echo
select_device
echo "  Selected: $DEVICE_DISPLAY (id=$MODEL)"
echo

RUN_N=$(printf "%02d" "$RUN_N")
RUN_ID="${MODEL}_$(date +%F)_r${RUN_N}"
[[ -n "$TYPE" ]] && RUN_ID="${RUN_ID}_${TYPE}"

echo "RUN_ID: $RUN_ID"
[[ -n "$DEVICE" ]] && echo "ADB serial: $DEVICE"
echo

# ── Pre-check: ADB device ─────────────────────────────────────────────────────
echo "Checking ADB connection..."
if check_device_connected; then
  echo "  ✓ $DEVICE_DISPLAY is connected and authorized."
else
  echo "  ! No authorized ADB device found."
  echo "    Check:"
  echo "      1. USB cable is connected"
  echo "      2. USB debugging is enabled on the device"
  echo "      3. The 'Allow USB debugging' dialog has been accepted on the device"
  if grep -qi microsoft /proc/version 2>/dev/null; then
    echo "      4. start_adb_server.ps1 is running in a Windows terminal (WSL setup)"
  fi
  [[ -n "$DEVICE" ]] && echo "      - ADB serial '${DEVICE}' is set — run 'adb devices' to confirm it appears"
  exit 1
fi
echo

# ── Pre-check: app installed ──────────────────────────────────────────────────
echo "Checking WifiLogger app on device..."
if check_app_installed; then
  echo "  ✓ com.wifilogger found on $DEVICE_DISPLAY."
else
  echo "  ! WifiLogger is not installed on $DEVICE_DISPLAY."
  echo "    Build and install it first:"
  echo "      ./gradlew installDebug"
  echo "    or use Android Studio → Run"
  exit 1
fi
echo

# ── Pre-check: clock alignment ────────────────────────────────────────────────
# Sync the laptop first, then compare against the device.
# Both clocks must agree within 1 second before the NTP toggle runs, establishing
# a clean baseline. Retries until aligned or the operator aborts.
echo "Pre-check — clock alignment (laptop vs device)"
sync_laptop_clock
echo
while true; do
  if check_clock_alignment; then
    echo "  ✓ Clocks aligned."
    break
  fi
  echo
  echo "  Possible fixes:"
  echo "    - Wait a few seconds for device NTP to settle, then retry"
  echo "    - On device: Settings → General Management → Date and Time → Auto date/time ON"
  echo "    - Ensure the device has a working internet connection"
  echo
  read -rp "  Retry? (y/N): " _retry
  if [[ "${_retry,,}" != "y" ]]; then
    echo "Aborted — clock alignment is required to proceed."
    exit 1
  fi
done
echo

# ── Step 0 — NTP time sync (BEFORE starting the tee logs) ────────────────────
# Toggles Wi-Fi so the device re-syncs its clock via NTP on re-association, then
# records the NTP state as the pre-run baseline for drift analysis.
# Must run BEFORE the logcat tee starts — the toggle itself produces a
# reason=3 locally_generated=1 disconnect that must not appear in run data.
echo "Step 0 — NTP time sync"
ntp_toggle
record_time "ntp_${RUN_ID}_pre.txt"
echo

# Re-verify alignment after the toggle. If still off, attempt a forced root sync
# once automatically, then fall back to the same retry loop as the pre-check.
echo "Post-toggle clock check..."
_force_tried=0
while true; do
  if check_clock_alignment; then
    echo "  ✓ Clocks aligned. Pre-run time recorded (ntp_${RUN_ID}_pre.txt)."
    break
  fi
  if (( _force_tried == 0 )); then
    echo "  Clocks still off after toggle — trying forced root sync..."
    ntp_force
    record_time "ntp_${RUN_ID}_pre.txt"
    _force_tried=1
  else
    echo
    echo "  Possible fixes:"
    echo "    - Ensure the device has internet access for NTP"
    echo "    - On device: Settings → General Management → Date and Time → Auto date/time ON"
    echo
    read -rp "  Retry? (y/N): " _retry
    if [[ "${_retry,,}" != "y" ]]; then
      echo "Aborted — clock alignment is required to proceed."
      exit 1
    fi
  fi
done
echo

# ── Clear logcat buffer ───────────────────────────────────────────────────────
# Purge the ring buffer so tee files and the watch window contain only events
# from this run, not pre-existing history.
echo "Clearing logcat buffer..."
adb_ logcat -c
echo "  ✓ Logcat buffer cleared."
echo

# ── Open tee terminals ────────────────────────────────────────────────────────
DSEL=""; [[ -n "$DEVICE" ]] && DSEL="-s $DEVICE"
# In POSCTL mode the windows are auto-terminated after the run; use exit 0 so
# the terminal window closes cleanly once the streaming command is killed.
_tee_end_cmd="exec bash"
[[ "$TYPE" == "POSCTL" ]] && _tee_end_cmd="exit 0"

logcat_cmd="$ADB $DSEL logcat -b all -v threadtime | tee logcat_${RUN_ID}.log"
if open_terminal_window "Logcat" "$logcat_cmd" "$_tee_end_cmd"; then
  echo "  ✓ Logcat terminal opened."
else
  echo "Open a new terminal and run:"
  echo "  $logcat_cmd"
fi
echo

if [[ "$ROOTED" -eq 1 ]]; then
  wa_cmd="$ADB $DSEL shell \"su -c 'tail -f /data/data/com.whatsapp/files/Logs/whatsapp.log'\" | tee WhatsApp_${RUN_ID}.log"
  if open_terminal_window "WhatsApp" "$wa_cmd" "$_tee_end_cmd"; then
    echo "  ✓ WhatsApp terminal opened."
  else
    echo "Open a new terminal and run:"
    echo "  $wa_cmd"
  fi
  echo
else
  echo "  ┌─────────────────────────────────────────────────────────────────┐"
  echo "  │  $DEVICE_DISPLAY is not rooted.                        "
  echo "  │  WhatsApp internal logs require root — skipping that terminal.  │"
  echo "  │  WA latency metrics will be blank for this device.              │"
  echo "  └─────────────────────────────────────────────────────────────────┘"
  echo
fi

# ── Watch terminal ────────────────────────────────────────────────────────────
# Narrow WifiLoggerService-only view — no wpa_supplicant noise.
# The operator watches this window for CB_WIFI_LOST to trigger the run-end mark.
# Not opened in POSCTL mode (fully automated; no human trigger needed).
if [[ "$TYPE" != "POSCTL" ]]; then
  watch_cmd="$ADB $DSEL logcat -s WifiLoggerService:V | grep 'CB_WIFI_LOST'"
  if open_terminal_window "WifiLogger Watch" "$watch_cmd"; then
    echo "  ✓ Watch terminal opened (WifiLogger events only — CB_WIFI_LOST trigger)."
  else
    echo "Open a new terminal and run:"
    echo "  $watch_cmd"
  fi
  echo
fi

if [[ "$TYPE" == "POSCTL" ]]; then
  if [[ "$ROOTED" -eq 1 ]]; then
    echo "Press ENTER once both tee commands are running..."
  else
    echo "Press ENTER once the logcat tee command is running..."
  fi
else
  if [[ "$ROOTED" -eq 1 ]]; then
    echo "Press ENTER once all three terminals are running (logcat tee, WhatsApp tee, watch)..."
  else
    echo "Press ENTER once both terminals are running (logcat tee, watch)..."
  fi
fi
read -r
echo

# ── Step 1 — Start logging ───────────────────────────────────────────────────
echo "Step 1/4 — Start Logging"
echo "Press ENTER to start logging..."
read -r
run start-foreground-service -n "$SERVICE" -a com.wifilogger.START
echo "  ✓ Logging started."
echo

# ── Step 2 — Run start mark ──────────────────────────────────────────────────
# Passes RUN_ID through as intent extras. The app should echo run_id/label into
# the CSV. (If the current build ignores unknown extras, this is harmless; reading
# them is a one-line app change.)
echo "Step 2/4 — Run Start (mark)"
echo "Press ENTER at GO to stamp run start..."
read -r
run startservice -n "$SERVICE" -a com.wifilogger.MARK \
  --es run_id "$RUN_ID" --es label "${RUN_ID}_START"
_MARK_START_EPOCH=$(date +%s)   # used to compute elapsed walk time at run end
echo "  ✓ RUN_START marked ($RUN_ID)."
echo

if [[ "$TYPE" == "POSCTL" ]]; then
  # ── POSCTL: automated WiFi toggle cycles ─────────────────────────────────
  # Runs N disable/enable cycles with timestamps, then automatically stamps
  # the run end mark and stops logging — no operator input needed.
  POSCTL_CYCLES=50
  POSCTL_DISABLE_WAIT=5    # seconds after disable  (allow CB_WIFI_LOST to fire)
  POSCTL_ENABLE_WAIT=20    # seconds after enable   (CB_WIFI_AVAILABLE typically arrives 3-10s post-enable; 20s gives ~10s margin)

  POSCTL_TIMES_LOG="posctl_times_${RUN_ID}.log"
  # tlog: write to stdout AND to the POSCTL times log file
  tlog() { echo "$*" | tee -a "$POSCTL_TIMES_LOG"; }

  echo "POSCTL mode — $POSCTL_CYCLES automated WiFi toggle cycles"
  echo "  disable wait: ${POSCTL_DISABLE_WAIT}s   enable wait: ${POSCTL_ENABLE_WAIT}s"
  tlog "POSCTL run: $RUN_ID  cycles=$POSCTL_CYCLES  disable_wait=${POSCTL_DISABLE_WAIT}s  enable_wait=${POSCTL_ENABLE_WAIT}s"
  echo

  for (( i=1; i<=POSCTL_CYCLES; i++ )); do
    tlog "  Cycle $i/$POSCTL_CYCLES"
    tlog "    [$(date '+%H:%M:%S')] disabling WiFi..."
    adb_ shell svc wifi disable
    tlog "    [$(date '+%H:%M:%S')] disabled — waiting ${POSCTL_DISABLE_WAIT}s..."
    sleep "$POSCTL_DISABLE_WAIT"
    tlog "    [$(date '+%H:%M:%S')] enabling WiFi..."
    adb_ shell svc wifi enable
    tlog "    [$(date '+%H:%M:%S')] enabled — waiting ${POSCTL_ENABLE_WAIT}s for reconnect..."
    sleep "$POSCTL_ENABLE_WAIT"
    tlog "    [$(date '+%H:%M:%S')] cycle $i complete."
    echo
  done

  # ── Step 3 — Run End mark [auto] ─────────────────────────────────────────
  tlog "  [$(date '+%H:%M:%S')] Step 3/4 — Run End (mark)  [auto]"
  echo "Step 3/4 — Run End (mark)  [auto]"
  run startservice -n "$SERVICE" -a com.wifilogger.MARK \
    --es run_id "$RUN_ID" --es label "${RUN_ID}_END"
  echo "  ✓ RUN_END marked ($RUN_ID)."
  echo

  # ── Step 4 — Stop logging [auto] ─────────────────────────────────────────
  tlog "  [$(date '+%H:%M:%S')] Step 4/4 — Stop Logging  [auto]"
  echo "Step 4/4 — Stop Logging  [auto]"
  run startservice -n "$SERVICE" -a com.wifilogger.STOP
  echo "  ✓ Logging stopped."
  echo

  # ── Terminate logcat / WhatsApp terminal windows ──────────────────────────
  echo "Terminating logcat/WhatsApp terminal windows..."
  pkill -f "logcat_${RUN_ID}.log"   2>/dev/null || true
  pkill -f "WhatsApp_${RUN_ID}.log" 2>/dev/null || true
  sleep 1
  if [[ "$(uname)" == "Darwin" ]]; then
    if pgrep -xq "iTerm2" 2>/dev/null; then
      osascript \
        -e 'tell application "iTerm2"' \
        -e '  repeat with w in windows' \
        -e '    tell w' \
        -e '      repeat with t in tabs' \
        -e '        set sname to name of (current session of t)' \
        -e '        if sname contains "Logcat" or sname contains "WhatsApp" then' \
        -e '          close t' \
        -e '        end if' \
        -e '      end repeat' \
        -e '    end tell' \
        -e '  end repeat' \
        -e 'end tell' 2>/dev/null || true
    else
      osascript \
        -e 'tell application "Terminal"' \
        -e '  repeat with w in windows' \
        -e '    set wtitle to name of w' \
        -e '    if wtitle contains "Logcat" or wtitle contains "WhatsApp" then' \
        -e '      close w' \
        -e '    end if' \
        -e '  end repeat' \
        -e 'end tell' 2>/dev/null || true
    fi
  fi
  echo "  ✓ Terminal windows closed."
  echo

else
  # ── Steps 3 & 4 — manual (normal / NEGCTL / HYSTCTL) ─────────────────────
  # ── Step 3 — Run end mark ──────────────────────────────────────────────────
  # ENTER is first to preserve timing, then distance is collected.
  # Speed is computed from distance / elapsed time (start mark to end mark).
  echo "Step 3/4 — Run End (mark)"
  echo "Press ENTER after onLost is confirmed to stamp run end..."
  read -r
  _MARK_END_EPOCH=$(date +%s)
  _ELAPSED_S=$(( _MARK_END_EPOCH - _MARK_START_EPOCH ))
  read -rp "  Distance at disconnect (metres, ENTER to skip / enter later): " DIST_M
  if [[ -n "$DIST_M" ]]; then
    run startservice -n "$SERVICE" -a com.wifilogger.MARK \
      --es run_id "$RUN_ID" --es label "${RUN_ID}_END" --es distance_m "$DIST_M"
    echo "  ✓ RUN_END marked ($RUN_ID, distance_m=${DIST_M}m)."
  else
    run startservice -n "$SERVICE" -a com.wifilogger.MARK \
      --es run_id "$RUN_ID" --es label "${RUN_ID}_END"
    echo "  ✓ RUN_END marked ($RUN_ID) — distance not recorded yet."
    echo "    Run  ./amend_run.sh $RUN_ID <metres>  to add it later."
  fi
  echo

  # ── Step 4 — Stop logging ──────────────────────────────────────────────────
  echo "Step 4/4 — Stop Logging"
  echo "Press ENTER to stop logging..."
  read -r
  run startservice -n "$SERVICE" -a com.wifilogger.STOP
  echo "  ✓ Logging stopped."
  echo

  # ── Per-run covariates sidecar ────────────────────────────────────────────
  echo "Per-run covariates (press ENTER to skip):"
  COV_POCKET=""
  while true; do
    read -rp "  Pocket side (l/r, ENTER to skip): " _pocket
    case "${_pocket,,}" in
      "")  break ;;
      "l") COV_POCKET="left";  break ;;
      "r") COV_POCKET="right"; break ;;
      *)   echo "    Please enter l or r." ;;
    esac
  done
  COV_FILE="covariates_${RUN_ID}.txt"
  {
    echo "run_id=$RUN_ID"
    echo "elapsed_walk_s=$_ELAPSED_S"
    if [[ -n "$DIST_M" ]]; then
      echo "distance_m=$DIST_M"
      if (( _ELAPSED_S > 0 )); then
        awk "BEGIN {printf \"speed_mps_computed=%.3f\n\", $DIST_M / $_ELAPSED_S}"
      fi
    else
      echo "distance_pending=true"
    fi
    [[ -n "$COV_POCKET" ]] && echo "pocket_side=$COV_POCKET"
  } > "$COV_FILE"
  echo "  ✓ Covariates saved to $COV_FILE"
  echo
fi

# ── Pull the CSV, renamed with RUN_ID ────────────────────────────────────────
echo "Pulling log and renaming with RUN_ID..."
SRC=$(adb_ shell 'ls /sdcard/Android/data/com.wifilogger/files/*.csv | tail -1' | tr -d '\r')
if [[ -n "$SRC" ]]; then
  adb_ pull "$SRC" "wifi_${RUN_ID}.csv"
  echo "  ✓ Pulled to wifi_${RUN_ID}.csv"
else
  echo "  ! Could not locate CSV on device; pull manually:"
  echo "    $ADB $DSEL pull \$($ADB $DSEL shell 'ls /sdcard/Android/data/com.wifilogger/files/*.csv | tail -1')"
fi
echo

# ── Post-run NTP drift check ─────────────────────────────────────────────────
echo "Recording post-run time (drift check)..."
record_time "ntp_${RUN_ID}_post.txt"
echo

echo "Done. Post-run check:"
if [[ "$ROOTED" -eq 1 ]]; then
  echo "  - confirm logcat_${RUN_ID}.log, WhatsApp_${RUN_ID}.log, wifi_${RUN_ID}.csv all exist and are non-empty"
else
  echo "  - confirm logcat_${RUN_ID}.log, wifi_${RUN_ID}.csv exist and are non-empty"
  echo "  - (WhatsApp log not collected — $DEVICE_DISPLAY is not rooted)"
fi
[[ "$TYPE" == "POSCTL" ]] && echo "  - confirm posctl_times_${RUN_ID}.log exists and contains all cycle timestamps"
[[ "$TYPE" != "POSCTL" ]] && echo "  - confirm covariates_${RUN_ID}.txt contains distance_m and other per-run covariates"
echo "  - confirm the disconnect reads 'locally_generated=1' (reason=0 for a walk-away run)"
echo "  - compare ntp_${RUN_ID}_pre.txt vs ntp_${RUN_ID}_post.txt — drift should be negligible"
echo

echo "Ingest command:"
if [[ "$ROOTED" -eq 1 ]]; then
  echo "  python3 processor/ingest.py \\"
  echo "    --csv      wifi_${RUN_ID}.csv \\"
  echo "    --logcat   logcat_${RUN_ID}.log \\"
  echo "    --whatsapp WhatsApp_${RUN_ID}.log \\"
  echo "    --ntp-pre  ntp_${RUN_ID}_pre.txt \\"
  if [[ "$TYPE" != "POSCTL" ]]; then
    echo "    --ntp-post ntp_${RUN_ID}_post.txt \\"
    echo "    --covariates covariates_${RUN_ID}.txt"
  else
    echo "    --ntp-post ntp_${RUN_ID}_post.txt"
  fi
else
  echo "  python3 processor/ingest.py \\"
  echo "    --csv      wifi_${RUN_ID}.csv \\"
  echo "    --logcat   logcat_${RUN_ID}.log \\"
  echo "    --ntp-pre  ntp_${RUN_ID}_pre.txt \\"
  if [[ "$TYPE" != "POSCTL" ]]; then
    echo "    --ntp-post ntp_${RUN_ID}_post.txt \\"
    echo "    --covariates covariates_${RUN_ID}.txt"
  else
    echo "    --ntp-post ntp_${RUN_ID}_post.txt"
  fi
fi
