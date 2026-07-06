# WifiLogger

Android foreground service that logs Wi-Fi network-change events to a timestamped
CSV file. Companion scripts handle field-test orchestration and post-run analysis.

| Script | Platform | Purpose |
|--------|----------|---------|
| `wifi_logger_ctl.sh` | Mac · Linux · WSL | Full test run orchestration |
| `wifi_logger_ctl.ps1` | Windows (native) | PowerShell port — no WSL needed |
| `amend_run.sh` | Mac · Linux · WSL | Patch a deferred distance into a run's covariates file and CSV |
| `amend_run.ps1` | Windows (native) | PowerShell version of `amend_run.sh` |
| `rename_run.sh` | Mac · Linux · WSL | Rename a run's files to a different run number |
| `rename_run.ps1` | Windows (native) | PowerShell version of `rename_run.sh` |
| `start_adb_server.ps1` | Windows | Starts adb server so WSL can use `wifi_logger_ctl.sh` |
| `wsl_adb_setup.sh` | WSL (one-time) | Points WSL adb client at the Windows server |
| `processor/ingest.py` | Any Python 3.8+ | Per-run analysis and metric extraction |

---

## Contents

1. [Build & install the app](#1-build--install-the-app)
2. [Running a test — wifi_logger_ctl.sh](#2-running-a-test--wifi_logger_ctlsh)
3. [Deferred distance — amend_covariates](#3-deferred-distance--amend_covariates)
4. [Processing results — processor/ingest.py](#4-processing-results--processoringestpy)
5. [CSV schema](#5-csv-schema)
6. [Permissions](#6-permissions)
7. [Notes](#7-notes)

---

## 1. Build & install the app

1. Open Android Studio (Koala 2024.1.1 or later recommended)
2. **File → Open** → select the `WifiLogger/` folder
3. When prompted about the missing `gradle-wrapper.jar`, click OK — Android Studio
   generates it automatically during the first Gradle sync
4. Wait for Gradle sync to finish (~1–2 min first time)
5. Plug in your Android device with USB debugging enabled
6. Press **Run** (green triangle)

### AGP / Gradle compatibility reference

| Android Studio | AGP | Gradle |
|---------------|-----|--------|
| Hedgehog 2023.1.1 | 8.2 | 8.2 |
| Iguana 2023.2.1 | 8.3 | 8.4 |
| Jellyfish 2023.3.1 | 8.4 | 8.6 |
| **Koala 2024.1.1** ← this project | **8.5** | **8.7** |
| Ladybug 2024.2.1 | 8.7 | 8.9 |
| Meerkat 2024.3.1 | 8.9 | 8.11.1 |
| Narwhal 2025.1.1 | 8.11 | 8.11.1 |

If you get a Gradle version error: **File → Project Structure → Project** and match
the AGP version to your Studio version in the root `build.gradle`.

---

## 2. Running a test — `wifi_logger_ctl.sh`

The control script orchestrates a full test run across three logging surfaces
(WifiLogger CSV, logcat, WhatsApp internal log) and pulls the CSV at the end.

### Prerequisites

- `adb` on your `PATH` and the phone connected with USB debugging enabled
- WifiLogger app installed and running (at least once to create its storage directory)
- Phone associated to an **internet-connected** AP before starting (for NTP sync)

### Usage

```
./wifi_logger_ctl.sh <run-number> [TYPE]
```

| Argument | Description |
|----------|-------------|
| `<run-number>` | Integer run counter, zero-padded to two digits (e.g. `3` → `r03`) |
| `[TYPE]` | Optional condition tag: `POSCTL` · `NEGCTL` · `HYSTCTL`. Omit for a normal walk-away run. |

The script opens with a **device selection menu** — type the number and press ENTER:

```
Select device:
  1. Samsung S25 Edge
  2. Google Pixel 10
  3. Samsung Galaxy A52s
  4. Xiaomi Redmi A3  [not rooted — no WhatsApp log]

Enter number (1-4):
```

The chosen device's short ID is embedded in all output filenames automatically
(e.g. selecting S25 Edge for run 3 produces `wifi_s25edge_2026-06-04_r03.csv`).

**Examples:**

```bash
# Normal run, run 3  (device chosen interactively)
./wifi_logger_ctl.sh 3

# Negative control run, run 1
./wifi_logger_ctl.sh 1 NEGCTL

# Multi-device setup — set the adb serial to avoid ambiguity when >1 phone is connected
DEVICE=R3CX204ABCD ./wifi_logger_ctl.sh 3
```

#### Windows — two options

**Option A — Native PowerShell (no WSL needed)**

`wifi_logger_ctl.ps1` is a complete PowerShell port. Usage is identical to the
bash script:

```powershell
.\wifi_logger_ctl.ps1 3           # run 3, device chosen interactively
.\wifi_logger_ctl.ps1 1 NEGCTL    # negative control, run 1
$env:DEVICE = "R3CX204ABCD"; .\wifi_logger_ctl.ps1 3   # multi-device
```

First-time only — PowerShell blocks unsigned scripts by default:
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

---

**Option B — WSL hybrid (recommended if you already use WSL)**

Windows owns the USB connection (adb server); WSL runs `wifi_logger_ctl.sh`
as-is. This means you only maintain one script for the test logic, and the
Windows side shrinks to a five-line server launcher.

**Step 1 — Windows terminal (keep open for the whole session):**
```powershell
.\start_adb_server.ps1
```
This kills any existing server and starts a new one bound to all interfaces
(`adb -a -P 5037 nodaemon server start`). The window must stay open.

**Step 2 — WSL terminal (one-time per machine, or after a Windows IP change):**
```bash
bash wsl_adb_setup.sh
```
Detects the Windows host IP from `/etc/resolv.conf`, kills any WSL-local adb
server, sets `ANDROID_ADB_SERVER_ADDRESS` and saves it to `~/.bashrc` so it
persists. Ends with `adb devices` to confirm the phone is visible.

**Step 3 — WSL terminal (every run, same as Mac/Linux):**
```bash
./wifi_logger_ctl.sh 3
```

> **After a Windows reboot** the host IP may change. Re-run `wsl_adb_setup.sh`
> if `adb devices` returns an empty list.

### What the script does, step by step

**Step 0 — NTP time sync** *(before starting any log captures)*
The script toggles Wi-Fi off and on to force Android to re-sync the clock against
NTP on re-association. It then records the network time state to
`ntp_<RUN_ID>_pre.txt`. If the clocks are still misaligned after the toggle, the
script automatically attempts a forced root sync (rooted devices only) before
falling back to a manual retry prompt. NTP files are collected for all devices,
including unrooted ones — `dumpsys network_time_update_service` is accessible via
ADB shell without root. This step runs *before* the logcat/WA tees start to keep
the toggle artefact out of the run logs.

**Logcat buffer clear** *(before terminal windows open)*
Immediately after the NTP step, the script runs `adb logcat -c` to flush the
device's ring buffer. All three log windows (logcat tee, WhatsApp tee, watch)
therefore contain only events from this run onwards — not accumulated history from
earlier in the session.

**Terminal setup**
The script automatically opens the extra terminal windows and starts the tee
commands inside them. On each platform it picks the right mechanism:

| Platform | Method |
|----------|--------|
| Mac + iTerm2 running | New tab via AppleScript `write text` |
| Mac + Terminal.app | New window via `do script` |
| WSL + Windows Terminal | `wt.exe -w 0 nt` → new tab, `wsl.exe bash -i` (sources `~/.bashrc` so `ANDROID_ADB_SERVER_ADDRESS` is set) |
| WSL + no Windows Terminal | `cmd.exe /c start wsl.exe bash -i` → new window |
| Native Linux | Prints the commands to paste manually (too many terminal emulators to detect) |

After opening the windows the script pauses with:
```
Press ENTER once both tee commands are running...
```
Verify both streams are live before continuing.

> **Xiaomi Redmi A3** — when this device is selected the script skips the
> WhatsApp terminal entirely and only opens the logcat window.
> `processor/ingest.py` likewise skips WA log processing for this device.
> NTP pre/post files are still collected normally — root is not required to
> read `dumpsys network_time_update_service`.

**Step 1 — Start logging**
Sends `com.wifilogger.START` via `adb shell am start-foreground-service`. The app
begins writing events to the CSV on device.

**Step 2 — Run start mark**
Press ENTER at the agreed **GO** signal (e.g. researcher shouts "go"). Sends
`com.wifilogger.MARK` which stamps a `RUN_START` event in the CSV — this is the
`t=0` for distance and latency calculations.

**Step 3 — Run end mark**
Press ENTER once `CB_WIFI_LOST` is confirmed on the logcat stream. The script
prompts for the walk distance in metres and then sends `com.wifilogger.MARK` with
the `_END` label, stamping a `RUN_END` event in the CSV. Distance can be skipped
here and added later — see [§3 Deferred distance](#3-deferred-distance--amend_covariates).

**Step 4 — Stop logging**
Sends `com.wifilogger.STOP`. The app flushes and closes the CSV.

**CSV pull**
The script automatically pulls the CSV from
`/sdcard/Android/data/com.wifilogger/files/` and renames it to
`wifi_<RUN_ID>.csv`. If the pull fails (path not found), it prints the manual
`adb pull` command.

**Post-run NTP drift check**
Records the clock state again to `ntp_<RUN_ID>_post.txt`. Compare pre and post to
confirm negligible drift.

### Understanding the NTP pre/post files

Each run produces `ntp_<RUN_ID>_pre.txt` and `ntp_<RUN_ID>_post.txt` from
`dumpsys network_time_update_service`. You do not need to interpret them manually —
pass them to `processor/ingest.py` and it reports the drift for you:

```bash
python3 processor/ingest.py \
  --csv   wifi_<RUN_ID>.csv \
  --logcat logcat_<RUN_ID>.log \
  --ntp-pre  ntp_<RUN_ID>_pre.txt \
  --ntp-post ntp_<RUN_ID>_post.txt
```

The script prints one of three outcomes:

| Output | Meaning |
|--------|---------|
| `✓ negligible drift: +N ms` | No meaningful clock jump. All timestamps reliable. |
| `⚠ moderate drift: +N ms` | Android applied a small NTP correction mid-run. `uptime_ms`-based metrics (latency, distance) are unaffected. `wall_time` values shifted by N ms. |
| `✗ SIGNIFICANT drift: +N ms` | Large correction mid-run. Treat `wall_time` column as unreliable for this run. Use `uptime_ms` only. |
| `no new NTP sync during run` | Both files show the same sync timestamp — no correction occurred. Drift is effectively zero. |

**Why `uptime_ms` is immune:** the Android app records `SystemClock.elapsedRealtime()`
for every event. This is a hardware monotonic counter that NTP corrections cannot
affect. All latency and distance calculations use this column, so drift only matters
if you later try to correlate `wall_time` with an external data source.

### Output files per run

| File | Description |
|------|-------------|
| `wifi_<RUN_ID>.csv` | WifiLogger events pulled from device |
| `logcat_<RUN_ID>.log` | Filtered logcat stream (wpa_supplicant, ConnectivityService, etc.) |
| `WhatsApp_<RUN_ID>.log` | WhatsApp internal log *(rooted devices only)* |
| `ntp_<RUN_ID>_pre.txt` | Network time state before run |
| `ntp_<RUN_ID>_post.txt` | Network time state after run (drift check) |
| `covariates_<RUN_ID>.txt` | Per-run covariates: elapsed time, distance, speed, pocket side. Contains `distance_pending=true` when distance was not entered at run-end time. |

The `RUN_ID` format is: `<model>_<YYYY-MM-DD>_r<NN>[_TYPE]`
e.g. `s25edge_2026-06-04_r03` or `pixel10_2026-06-04_r01_NEGCTL`

---

## 3. Deferred distance — `amend_run`

During a run the control script prompts for walk distance immediately after the
run-end mark. If the distance cannot be read at that moment (e.g. Researcher 2
is still measuring while Researcher 1 presses ENTER), press ENTER to skip it.

The script then writes `distance_pending=true` in `covariates_<RUN_ID>.txt` so
the missing value is explicit rather than silently absent. The `RUN_END` CSV row
is stamped without a `distance_m` extra.

Once the distance is known, patch it in with the amend helper:

```bash
# Mac / Linux / WSL
./amend_run.sh s25edge_2026-06-11_r02 14.5
```

```powershell
# Windows native
.\amend_run.ps1 s25edge_2026-06-11_r02 14.5
```

The script resolves distance from the first available source (argument → covariates
file → CSV `RUN_END` extras), then:

1. Validates the distance is a positive number
2. Updates `covariates_<RUN_ID>.txt`: removes `distance_pending=true` and any old
   `distance_m=` / `speed_mps_computed=` lines, appends the new values, and
   recomputes `speed_mps_computed` from the stored `elapsed_walk_s`
3. Updates `wifi_<RUN_ID>.csv`: patches or appends `distance_m=<value>` in the
   `RUN_END` row's extras column

Pass `--covariates covariates_<RUN_ID>.txt` to `processor/ingest.py` to include
the covariates in analysis output.

> If a run has `distance_pending=true` in its covariates file and the distance is
> never amended, `processor/ingest.py` will leave `distance_m` and
> `speed_mps_computed` blank in `runs_summary.csv` rather than silently computing
> a wrong value.

---

## 4. Processing results — `processor/ingest.py`

Ingests one run's data files, aligns all three logging surfaces on the monotonic
`uptime_ms` clock, and writes two output files.

### Prerequisites

Python 3.8+, no third-party packages needed.

### Usage

```bash
cd WifiLogger/

python3 processor/ingest.py \
  --csv      wifi_<RUN_ID>.csv \
  --logcat   logcat_<RUN_ID>.log \
  --whatsapp WhatsApp_<RUN_ID>.log
```

On first run (or when `--device` is not supplied) the script shows a device
selection menu:

```
Select device:
  1. Samsung S25 Edge
  2. Google Pixel 10
  3. Samsung Galaxy A52s
  4. Xiaomi Redmi A3  [not rooted — no WhatsApp log]

Enter number (1–4):
```

Selecting **4 (Xiaomi Redmi A3)** prints a notice and automatically skips
WhatsApp log processing — even if `--whatsapp` was passed by mistake.

You can bypass the menu by passing `--device <short_id>` on the command line
(useful when scripting multiple runs):

```bash
python3 processor/ingest.py \
  --csv    wifi_s25edge_2026-06-04_r03.csv \
  --logcat logcat_s25edge_2026-06-04_r03.log \
  --whatsapp WhatsApp_s25edge_2026-06-04_r03.log \
  --device s25edge
```

### All options

| Flag | Default | Purpose |
|------|---------|---------|
| `--csv FILE` | *(required)* | WifiLogger CSV from the Android app |
| `--logcat FILE` | *(optional)* | `adb logcat -v threadtime` capture |
| `--whatsapp FILE` | *(optional)* | WhatsApp internal log |
| `--device ID` | interactive menu | Short device ID from the table above; skips the menu |
| `--run-id TEXT` | auto from filename | Override the base string used in output filenames |
| `--out-dir DIR` | `./out` | Where to write output files |
| `--speed-mps FLOAT` | `1.4` | Walking speed (m/s) for distance estimate |
| `--year INT` | from CSV | Year for logcat/WA timestamps (which record MM-DD only) |
| `--show-samples` | — | Print first 10 lines of each file and exit — use when WhatsApp format detection fails |
| `--ntp-pre FILE` | *(optional)* | Pre-run NTP snapshot (`ntp_<RUN_ID>_pre.txt`) for clock-drift checking |
| `--ntp-post FILE` | *(optional)* | Post-run NTP snapshot (`ntp_<RUN_ID>_post.txt`) for clock-drift checking |
| `--wa-timestamp REGEX` | — | Custom Python regex with named groups `month`, `day`, `hour`, `minute`, `second` (and optionally `year`, `ms`) for unusual WhatsApp log formats |

### Output files

| File | Description |
|------|-------------|
| `out/<run_id>_events.csv` | Long-format event table — all three surfaces merged, sorted by `uptime_ms` |
| `out/runs_summary.csv` | One row appended per run — feeds cross-run RSSI/latency analysis |

### Metrics in `runs_summary.csv`

| Column | Source |
|--------|--------|
| `t_supplicant_disc_ms` | Logcat `wpa_supplicant: CTRL-EVENT-DISCONNECTED` |
| `t_csv_wifi_lost_ms` | CSV `CB_WIFI_LOST` (ConnectivityManager callback) |
| `t_csv_net_disc_ms` | CSV `BR_NETWORK_STATE_DISCONNECTED` (broadcast) |
| `t_wa_disc_ms` | First WhatsApp network log line within ±60 s of disconnect |
| `lat_supplicant_to_wifi_lost_ms` | Supplicant → app callback latency |
| `lat_wifi_lost_to_wa_ms` | App callback → WhatsApp reaction latency |
| `rssi_at_start` | First RSSI reading after the RUN_START mark |
| `rssi_floor_30s` | Minimum RSSI in the 30 s window before disconnect |
| `rssi_at_disconnect` | Last RSSI reading before `CB_WIFI_LOST` |
| `disconnect_reason` | Numeric code from `CTRL-EVENT-DISCONNECTED` |
| `locally_generated` | `true` if disconnect was self-triggered (not a walk-away) |
| `estimated_distance_m` | `speed_mps × (t_disconnect − t_run_start)` |
| `ntp_drift_ms` | Wall-clock correction applied mid-run (0 = no new sync occurred; blank = NTP files not provided) |

### If WhatsApp format detection fails

```bash
python3 processor/ingest.py --csv ... --whatsapp WhatsApp_....log --show-samples
```

This prints the first 10 lines of each file and reports which format pattern was
detected. If the result is `UNDETECTED`, pass a custom timestamp regex:

```bash
# Example — if lines look like: [06-04 16:32:56.789] [NETJNI] socket lost
--wa-timestamp '^\[(?P<month>\d{2})-(?P<day>\d{2})\s+(?P<hour>\d{2}):(?P<minute>\d{2}):(?P<second>\d{2})\.(?P<ms>\d+)\]'
```

---

## 5. CSV schema

Columns written by the Android app:

| Column | Description |
|--------|-------------|
| `wall_time` | ISO-8601 timestamp with milliseconds — may jump if NTP syncs mid-run |
| `uptime_ms` | Device uptime, monotonic — use this for all interval calculations |
| `event` | Event type (see below) |
| `network_id` | Android `Network` object identifier |
| `ssid` | Network name — requires location permission |
| `bssid` | Access point MAC address — requires location permission |
| `rssi_dbm` | Signal strength in dBm (`-999` = unavailable) |
| `link_speed_mbps` | Negotiated link speed (`-1` = unavailable) |
| `extras` | Key=value pairs specific to the event type |

**Event types:**

| Prefix | Source | Key events |
|--------|--------|------------|
| `CB_` | ConnectivityManager callback | `CB_WIFI_AVAILABLE`, `CB_WIFI_LOST`, `CB_CAPS_CHANGED`, `CB_LINK_CHANGED` |
| `BR_` | BroadcastReceiver | `BR_RSSI_CHANGED`, `BR_NETWORK_STATE_DISCONNECTED`, `BR_SUPPLICANT_DISCONNECTED`, `BR_CONNECTIVITY_DISCONNECTED`, `BR_WIFI_RADIO_DISABLING/DISABLED` |
| `RUN_` | Manual mark | `RUN_START` / `RUN_END` — stamped by the control script; the pair delimits walk start/end. `extras` contains `label=<RUN_ID>_START` or `label=<RUN_ID>_END[,distance_m=<m>]`; RFC 4180-quoted when it contains a comma |
| `LOGGER_` | Service lifecycle | `LOGGER_STARTED`, `LOGGER_STOPPED` |

---

## 6. Permissions

Grant these when prompted on first launch:

- **Precise location** — required for SSID/BSSID on Android 8.1+
- **Notifications** — required for the foreground service on Android 13+

---

## 7. Notes

- The foreground service keeps logging with the screen locked and after reboot
  (`BootReceiver` auto-restarts it)
- Both `wall_time` and `uptime_ms` are recorded on every row. Always use `uptime_ms`
  for computing intervals — `wall_time` can jump if Android syncs NTP during a run
- The logcat stream echoes every CSV row under the `WifiLoggerService` tag
  (`Log.i`), which `processor/ingest.py` uses to cross-verify clock alignment
- To pull logs manually (without the control script):
  ```bash
  adb pull /sdcard/Android/data/com.wifilogger/files/ ./wifi_logs/
  ```
