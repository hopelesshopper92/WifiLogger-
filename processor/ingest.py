#!/usr/bin/env python3
"""
ingest.py — per-run ingestion and analysis for the WifiLogger research project.

Ingests one run's three data files (WifiLogger CSV, adb logcat, WhatsApp internal
log), aligns them on monotonic uptime_ms, and writes:

  out/<run_id>_events.csv   — long-format, all surfaces, sorted by uptime_ms
  out/runs_summary.csv      — one row appended per run (feeds cross-run analysis)

Usage:
  python ingest.py \\
      --csv   wifi_s25edge_2026-06-04_r01.csv \\
      --logcat logcat_s25edge_2026-06-04_r01.log \\
      --whatsapp WhatsApp_s25edge_2026-06-04_r01.log

  python ingest.py --csv wifi_log_20260604_163256.csv \\
      --logcat samsung-s25edge-test_run0-1.log \\
      --whatsapp WhatsApp_samsungs25edge_run0-1.log \\
      --device s25edge --run-id s25edge_20260604_r01

Options:
  --device TEXT        Device label (default: derived from logcat filename)
  --run-id TEXT        Override run ID base (default: derived from CSV filename)
  --out-dir DIR        Output directory (default: ./out)
  --speed-mps FLOAT    Walking speed m/s for distance estimate (default: 1.4)
  --year INT           Year for logcat/WA timestamps when not present (default: from CSV)
  --show-samples       Print first 10 lines of each file for format inspection, then exit
  --wa-timestamp REGEX Custom Python regex with named groups year, month, day, hour,
                       minute, second, ms for WhatsApp log timestamp extraction
"""

import argparse
import csv
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple  # noqa: UP035


# ── Data types ────────────────────────────────────────────────────────────────

@dataclass
class Event:
    uptime_ms: int
    wall_time: str           # ISO-8601 or empty
    surface: str             # csv | logcat | whatsapp
    event_type: str
    rssi: Optional[int] = None
    ssid: Optional[str] = None
    bssid: Optional[str] = None
    extras: str = ""

@dataclass
class RunSummary:
    run_id: str
    device: str
    mark_pair: int           # which (start, end) mark pair within the session
    # Timing — all in uptime_ms (monotonic)
    run_start_uptime_ms: Optional[int] = None
    run_end_uptime_ms: Optional[int] = None
    run_duration_ms: Optional[int] = None
    # Disconnect cascade
    t_supplicant_disc_ms: Optional[int] = None   # wpa_supplicant CTRL-EVENT-DISCONNECTED
    t_csv_wifi_lost_ms: Optional[int] = None      # CB_WIFI_LOST in CSV
    t_csv_net_disc_ms: Optional[int] = None       # BR_NETWORK_STATE_DISCONNECTED
    t_wa_disc_ms: Optional[int] = None            # first WA network event after disconnect
    # Latencies
    lat_supplicant_to_wifi_lost_ms: Optional[int] = None
    lat_wifi_lost_to_wa_ms: Optional[int] = None
    lat_supplicant_to_wa_ms: Optional[int] = None
    # RSSI
    rssi_at_start: Optional[int] = None
    rssi_floor_30s: Optional[int] = None          # min RSSI in 30 s window before disconnect
    rssi_at_disconnect: Optional[int] = None      # last RSSI reading before CB_WIFI_LOST
    # Disconnect metadata (from logcat)
    disconnect_reason: Optional[int] = None
    locally_generated: Optional[bool] = None
    disconnect_bssid: Optional[str] = None
    # Distance estimate
    estimated_distance_m: Optional[float] = None  # speed × elapsed_to_disconnect
    # NTP drift
    ntp_drift_ms: Optional[int] = None   # None = files missing/unparseable
    # Measured covariates (from covariates_<RUN_ID>.txt sidecar)
    measured_distance_m: Optional[float] = None   # field measurement at AP disconnect
    pocket_side: Optional[str]  = None            # left / right
    elapsed_walk_s: Optional[float] = None        # start-mark to end-mark wall time (s)
    speed_mps_computed: Optional[float] = None    # distance_m / elapsed_walk_s
    # Validation
    warnings: List[str] = field(default_factory=list)


# ── CSV parser ────────────────────────────────────────────────────────────────
# Schema: wall_time,uptime_ms,event,network_id,ssid,bssid,rssi_dbm,link_speed_mbps,extras

_REDACTED_SSID  = {"unknown", "<unknown ssid>", ""}
_REDACTED_BSSID = {"unknown", "02:00:00:00:00:00", ""}

_CSV_HEADER = ["wall_time", "uptime_ms", "event", "network_id",
               "ssid", "bssid", "rssi_dbm", "link_speed_mbps", "extras"]
_N_FIXED = len(_CSV_HEADER) - 1  # columns before extras

def _split_csv_row(line: str) -> Optional[Dict]:
    """Split a CSV line whose last column (extras) may contain unquoted commas."""
    parts = line.rstrip("\r\n").split(",", _N_FIXED)
    if len(parts) < _N_FIXED:
        return None
    row: Dict[str, str] = {}
    for i, key in enumerate(_CSV_HEADER[:-1]):
        row[key] = parts[i]
    # Everything from column N_FIXED onward is the extras value.
    # Strip RFC 4180 quoting if present ("value with, commas" → value with, commas).
    raw = parts[_N_FIXED] if len(parts) > _N_FIXED else ""
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        raw = raw[1:-1].replace('""', '"')
    row["extras"] = raw
    return row

def parse_csv(path: Path) -> Tuple[List[Event], int]:
    """Return (events, boot_epoch_ms). boot_epoch_ms = wall_epoch_ms − uptime_ms."""
    events: List[Event] = []
    boot_epoch_ms: Optional[int] = None

    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            if line.startswith("wall_time"):   # header
                continue
            row = _split_csv_row(line)
            if row is None:
                continue
            try:
                uptime_ms = int(row["uptime_ms"])
                wall_time  = row["wall_time"].strip()

                if boot_epoch_ms is None and wall_time:
                    try:
                        dt = datetime.strptime(wall_time, "%Y-%m-%dT%H:%M:%S.%f")
                        boot_epoch_ms = int(dt.timestamp() * 1000) - uptime_ms
                    except ValueError:
                        pass

                rssi_str = row.get("rssi_dbm", "").strip()
                rssi = int(rssi_str) if rssi_str not in ("", "-999") else None

                ssid  = row.get("ssid",  "").strip()
                bssid = row.get("bssid", "").strip()
                ssid  = None if ssid  in _REDACTED_SSID  else ssid
                bssid = None if bssid in _REDACTED_BSSID else bssid

                events.append(Event(
                    uptime_ms  = uptime_ms,
                    wall_time  = wall_time,
                    surface    = "csv",
                    event_type = row["event"].strip(),
                    rssi       = rssi,
                    ssid       = ssid,
                    bssid      = bssid,
                    extras     = row.get("extras", "").strip(),
                ))
            except (KeyError, ValueError):
                pass

    return events, boot_epoch_ms or 0


# ── Logcat parser ─────────────────────────────────────────────────────────────
# adb logcat -v threadtime format:
#   MM-DD HH:MM:SS.mmm  PID   TID  LEVEL  TAG  : message

_LOGCAT_LINE = re.compile(
    r"^(\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2}\.\d{3})\s+\d+\s+\d+\s+[A-Z]\s+([\w.]+)\s*:\s*(.*)"
)
_WPA_DISC    = re.compile(
    r"CTRL-EVENT-DISCONNECTED\s+bssid=([\w:]+).*?reason=(\d+)(?:.*locally_generated=(\d))?"
)
_WIFI_LOST   = re.compile(r"onLost\s+network", re.I)
_CSV_ECHO    = re.compile(
    r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+),(\d+),(\w+),(.*)"
)

def parse_logcat(path: Path, boot_epoch_ms: int, year: int) -> List[Event]:
    events: List[Event] = []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            raw = raw.rstrip()
            m = _LOGCAT_LINE.match(raw)
            if not m:
                continue
            mmdd, time_s, tag, message = m.groups()
            try:
                dt = datetime.strptime(f"{year}-{mmdd} {time_s}", "%Y-%m-%d %H:%M:%S.%f")
                uptime_ms = int(dt.timestamp() * 1000) - boot_epoch_ms
            except ValueError:
                continue

            if tag == "wpa_supplicant":
                wm = _WPA_DISC.search(message)
                if wm:
                    events.append(Event(
                        uptime_ms  = max(0, uptime_ms),
                        wall_time  = f"{year}-{mmdd}T{time_s}",
                        surface    = "logcat",
                        event_type = "CTRL-EVENT-DISCONNECTED",
                        bssid      = wm.group(1),
                        extras     = (f"reason={wm.group(2)},"
                                      f"locally_generated={wm.group(3) or '0'}"),
                    ))

            elif tag in ("WifiClientModeImpl", "WifiStateMachine", "ClientModeImpl"):
                if _WIFI_LOST.search(message):
                    events.append(Event(
                        uptime_ms  = max(0, uptime_ms),
                        wall_time  = f"{year}-{mmdd}T{time_s}",
                        surface    = "logcat",
                        event_type = "FRAMEWORK_ON_LOST",
                        extras     = message[:200],
                    ))

            elif tag == "WifiLoggerService":
                # Every CSV row is echoed here — use echoed uptime_ms for clock-alignment
                # verification but only surface key events to avoid row duplication.
                em = _CSV_ECHO.match(message)
                if em and em.group(3) in {
                    "CB_WIFI_LOST", "RUN_START", "LOGGER_STARTED", "LOGGER_STOPPED"
                }:
                    events.append(Event(
                        uptime_ms  = int(em.group(2)),  # use the CSV's own monotonic value
                        wall_time  = em.group(1),
                        surface    = "logcat",
                        event_type = f"ECHO_{em.group(3)}",
                        extras     = em.group(4),
                    ))

    return events


# ── WhatsApp log parser ───────────────────────────────────────────────────────
# The internal log is captured via: adb shell "su -c 'tail -f .../whatsapp.log'"
# WhatsApp's log format varies by version — we try several common patterns.

_WA_PATTERNS: List[Tuple[re.Pattern, str]] = [
    # Pattern A: YYYY-MM-DD HH:MM:SS.mmm [LEVEL/TAG]: message
    (re.compile(r"^(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})\.(\d+)"),
     "%Y-%m-%d %H:%M:%S"),
    # Pattern B: MM-DD HH:MM:SS.mmm LEVEL/TAG: message  (logcat-style, year-less)
    (re.compile(r"^(\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})\.(\d+)"),
     None),  # year-less; injected below
    # Pattern C: [YYYY-MM-DD HH:MM:SS] message
    (re.compile(r"^\[(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})\]"),
     "%Y-%m-%d %H:%M:%S"),
    # Pattern D: YYYY/MM/DD HH:MM:SS.mmm message
    (re.compile(r"^(\d{4}/\d{2}/\d{2})\s+(\d{2}:\d{2}:\d{2})\.(\d+)"),
     "%Y/%m/%d %H:%M:%S"),
    # Pattern E: L/YYYY-MM-DD HH:MM:SS.mmm [TAG] message
    (re.compile(r"^[A-Z]/(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})\.(\d+)"),
     "%Y-%m-%d %H:%M:%S"),
]

_WA_NETWORK_KW = re.compile(
    r"(?:disconnect|network.?lost|conn(?:ection)?.?(?:lost|fail|drop|close)|"
    r"no.?network|socket.?clos|network.?unavail|call.?drop|voip.?fail|"
    r"stream.?error|network_event_type|conn_state|wifi.?lost|link.?lost)",
    re.IGNORECASE,
)

def _detect_wa_format(path: Path) -> Optional[int]:
    """Return index into _WA_PATTERNS that matches the first parseable line."""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                for i, (pat, _) in enumerate(_WA_PATTERNS):
                    if pat.match(line.rstrip()):
                        return i
    except OSError:
        pass
    return None

def _wa_to_uptime_ms(line: str, fmt_idx: int, boot_epoch_ms: int, year: int) -> Optional[int]:
    pat, fmt = _WA_PATTERNS[fmt_idx]
    m = pat.match(line)
    if not m:
        return None
    g = m.groups()
    if fmt is None:
        # year-less: groups are (mmdd, time, ms?)
        date_part, time_part = g[0], g[1]
        ms_frac = g[2] if len(g) > 2 else "0"
        wall_str = f"{year}-{date_part} {time_part}"
        parse_fmt = "%Y-%m-%d %H:%M:%S"
    else:
        date_part, time_part = g[0], g[1]
        ms_frac = g[2] if len(g) > 2 else "0"
        wall_str = f"{date_part} {time_part}"
        parse_fmt = fmt
    try:
        dt = datetime.strptime(wall_str, parse_fmt)
        epoch_ms = int(dt.timestamp() * 1000) + int(ms_frac[:3].ljust(3, "0"))
        return max(0, epoch_ms - boot_epoch_ms)
    except (ValueError, IndexError):
        return None

def parse_whatsapp(
    path: Path,
    boot_epoch_ms: int,
    year: int,
    custom_pattern: Optional[re.Pattern] = None,
) -> Tuple[List[Event], str]:
    """Return (events, format_description)."""
    fmt_idx = _detect_wa_format(path)
    fmt_desc = f"pattern_{fmt_idx}" if fmt_idx is not None else "undetected"
    events: List[Event] = []

    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            raw = raw.rstrip()
            if not _WA_NETWORK_KW.search(raw):
                continue

            uptime_ms = None
            if custom_pattern:
                cm = custom_pattern.match(raw)
                if cm:
                    try:
                        d = cm.groupdict()
                        dt = datetime(
                            int(d.get("year", year)), int(d["month"]), int(d["day"]),
                            int(d["hour"]), int(d["minute"]), int(d["second"]),
                        )
                        ms_str = d.get("ms", "0").ljust(3, "0")[:3]
                        epoch_ms = int(dt.timestamp() * 1000) + int(ms_str)
                        uptime_ms = max(0, epoch_ms - boot_epoch_ms)
                    except (KeyError, ValueError):
                        pass
            elif fmt_idx is not None:
                uptime_ms = _wa_to_uptime_ms(raw, fmt_idx, boot_epoch_ms, year)

            if uptime_ms is not None:
                events.append(Event(
                    uptime_ms  = uptime_ms,
                    wall_time  = "",
                    surface    = "whatsapp",
                    event_type = "WA_NETWORK_EVENT",
                    extras     = raw[:300],
                ))

    return events, fmt_desc


# ── Run segmentation ──────────────────────────────────────────────────────────
# Supports two formats:
#
#   Patched format (patch_run_marks.py applied):
#     RUN_START = actual walk start
#     RUN_END   = actual walk end
#     Each RUN_START is paired with the next RUN_END after it.
#
#   Legacy format (old app bug, unpatched files):
#     Both marks logged as RUN_START; consecutive pairs form (start, end).
#     Detected by the absence of any RUN_END events.

def segment_runs(
    events: List[Event],
) -> List[Tuple[int, int, Optional[int]]]:
    """Return list of (pair_index, start_uptime_ms, end_uptime_ms_or_None)."""
    csv_ev = sorted(
        (e for e in events if e.surface == "csv"),
        key=lambda x: x.uptime_ms,
    )
    starts = [e.uptime_ms for e in csv_ev if e.event_type == "RUN_START"]
    ends   = [e.uptime_ms for e in csv_ev if e.event_type == "RUN_END"]

    pairs: List[Tuple[int, int, Optional[int]]] = []

    if ends:
        # Patched format: pair each RUN_START with the next RUN_END after it.
        end_q = list(ends)
        for i, start_ms in enumerate(starts):
            while end_q and end_q[0] < start_ms:
                end_q.pop(0)
            end_ms = end_q.pop(0) if end_q else None
            pairs.append((i + 1, start_ms, end_ms))
    else:
        # Legacy format: consecutive RUN_START pairs.
        for i in range(0, len(starts), 2):
            start_ms = starts[i]
            end_ms   = starts[i + 1] if i + 1 < len(starts) else None
            pairs.append((i // 2 + 1, start_ms, end_ms))

    if not pairs and events:
        pairs = [(1, events[0].uptime_ms, None)]
    return pairs


# ── Metric computation ────────────────────────────────────────────────────────

def compute_summary(
    pair_idx: int,
    start_ms: int,
    end_ms: Optional[int],
    run_events: List[Event],
    run_id_base: str,
    device: str,
    speed_mps: float,
    wa_available: bool = True,
) -> RunSummary:
    s = RunSummary(
        run_id    = f"{run_id_base}_p{pair_idx:02d}",
        device    = device,
        mark_pair = pair_idx,
        run_start_uptime_ms = start_ms,
        run_end_uptime_ms   = end_ms,
    )
    if start_ms and end_ms:
        s.run_duration_ms = end_ms - start_ms

    csv_ev = [e for e in run_events if e.surface == "csv"]
    lc_ev  = [e for e in run_events if e.surface == "logcat"]
    wa_ev  = [e for e in run_events if e.surface == "whatsapp"]

    # RSSI at run start
    for e in sorted(csv_ev, key=lambda x: x.uptime_ms):
        if e.rssi is not None and e.uptime_ms >= start_ms:
            s.rssi_at_start = e.rssi
            break

    # CSV disconnect cascade (use first occurrence after run start)
    for e in sorted(csv_ev, key=lambda x: x.uptime_ms):
        if e.uptime_ms < start_ms:
            continue
        if e.event_type == "CB_WIFI_LOST" and s.t_csv_wifi_lost_ms is None:
            s.t_csv_wifi_lost_ms = e.uptime_ms
        if e.event_type == "BR_NETWORK_STATE_DISCONNECTED" and s.t_csv_net_disc_ms is None:
            s.t_csv_net_disc_ms = e.uptime_ms

    # Logcat: wpa_supplicant disconnect (first after run start)
    for e in sorted(lc_ev, key=lambda x: x.uptime_ms):
        if e.uptime_ms < start_ms:
            continue
        if e.event_type == "CTRL-EVENT-DISCONNECTED" and s.t_supplicant_disc_ms is None:
            s.t_supplicant_disc_ms = e.uptime_ms
            rm = re.search(r"reason=(\d+)", e.extras)
            lm = re.search(r"locally_generated=(\d)", e.extras)
            if rm:
                s.disconnect_reason = int(rm.group(1))
            if lm:
                s.locally_generated = lm.group(1) == "1"
            s.disconnect_bssid = e.bssid

    # Anchor for post-disconnect lookups
    anchor = s.t_csv_wifi_lost_ms or s.t_supplicant_disc_ms or s.t_csv_net_disc_ms

    # WhatsApp: first network event in [anchor − 2s, anchor + 60s]
    if anchor:
        window_lo = anchor - 2_000
        window_hi = anchor + 60_000
        for e in sorted(wa_ev, key=lambda x: x.uptime_ms):
            if window_lo <= e.uptime_ms <= window_hi:
                s.t_wa_disc_ms = e.uptime_ms
                break

    # RSSI floor: min RSSI in 30 s before disconnect
    if anchor:
        rssi_vals = [
            e.rssi for e in csv_ev
            if e.rssi is not None
            and e.event_type in ("BR_RSSI_CHANGED", "CB_CAPS_CHANGED")
            and (anchor - 30_000) <= e.uptime_ms <= anchor
        ]
        if rssi_vals:
            s.rssi_floor_30s    = min(rssi_vals)
            s.rssi_at_disconnect = rssi_vals[-1]

    # Latencies
    if s.t_supplicant_disc_ms and s.t_csv_wifi_lost_ms:
        s.lat_supplicant_to_wifi_lost_ms = (
            s.t_csv_wifi_lost_ms - s.t_supplicant_disc_ms)
    if s.t_csv_wifi_lost_ms and s.t_wa_disc_ms:
        s.lat_wifi_lost_to_wa_ms = s.t_wa_disc_ms - s.t_csv_wifi_lost_ms
    if s.t_supplicant_disc_ms and s.t_wa_disc_ms:
        s.lat_supplicant_to_wa_ms = s.t_wa_disc_ms - s.t_supplicant_disc_ms

    # Distance estimate: speed × time from run start to disconnect
    if anchor and start_ms:
        elapsed_s = (anchor - start_ms) / 1000.0
        if elapsed_s > 0:
            s.estimated_distance_m = round(speed_mps * elapsed_s, 1)

    # ── Validation gates ──────────────────────────────────────────────────────
    if s.t_csv_wifi_lost_ms is None:
        s.warnings.append("MISSING: CB_WIFI_LOST not found in CSV — no disconnect cascade?")
    if s.t_supplicant_disc_ms is None:
        s.warnings.append("MISSING: CTRL-EVENT-DISCONNECTED absent from logcat")
    if s.t_wa_disc_ms is None and wa_available:
        s.warnings.append("MISSING: no WhatsApp network event found within ±60 s of disconnect")
    if s.run_start_uptime_ms is None:
        s.warnings.append("MISSING: no RUN_START mark — run boundaries unknown")
    if s.locally_generated is True:
        s.warnings.append("NOTE: locally_generated=1 → disconnect was self-triggered "
                           "(manual Wi-Fi toggle, not walk-away)")
    if s.lat_supplicant_to_wifi_lost_ms is not None and s.lat_supplicant_to_wifi_lost_ms < -500:
        s.warnings.append(
            f"WARN: supplicant→CB_WIFI_LOST latency = {s.lat_supplicant_to_wifi_lost_ms} ms "
            f"(large negative → possible clock drift; check NTP files)")
    if s.disconnect_reason == 3:
        s.warnings.append("NOTE: reason=3 (DEAUTH_LEAVING) — may be AP-side disconnect")

    return s


# ── Covariates sidecar parser ─────────────────────────────────────────────────
# Reads a key=value file written by the control script after each manual run.
# Lines starting with # are ignored. Returns a plain dict of string values;
# callers are responsible for type-converting individual fields.

def parse_covariates(path: Path) -> Dict[str, str]:
    result: Dict[str, str] = {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if "=" in line:
                    k, _, v = line.partition("=")
                    result[k.strip()] = v.strip()
    except OSError as e:
        print(f"[!] Could not read covariates file: {e}")
    return result


# ── NTP drift parser ─────────────────────────────────────────────────────────
#
# `dumpsys network_time_update_service` format varies across Android versions.
# All variants expose the same two numbers in different keys:
#   ntp_wall_ms   — unix epoch ms at the moment the NTP sync was accepted
#   ntp_elapsed_ms — device uptime ms at the same instant
#
# Drift between a pre-run and post-run snapshot is:
#   drift_ms = (post_ntp_wall - pre_ntp_wall) - (post_ntp_elapsed - pre_ntp_elapsed)
#
# Interpretation:
#   drift ≈ 0        → no clock correction during the run  ✓
#   |drift| < 50 ms  → negligible
#   |drift| 50–500   → moderate; note it; uptime_ms-based metrics unaffected
#   |drift| > 500    → significant jump; wall_time column unreliable for this run
#
# If both files report the *same* ntp_wall/elapsed pair it means no new NTP sync
# occurred between them — drift cannot be measured but is assumed zero.

# Patterns tried in order; each must yield (ntp_wall_ms, ntp_elapsed_ms).
# Android 8-10: mNtpTime=<wall> … mNtpElapsedRealtime=<elapsed>
_NTP_WALL_PATTERNS = [
    re.compile(r"mNtpTime\s*=\s*(\d{10,13})"),
    re.compile(r"unixEpochTime\s*=\s*(\d{10,13})"),
    re.compile(r"unix(?:_ms|EpochMs|Time)\s*[=:]\s*(\d{10,13})"),
    re.compile(r"(?:ntp|network)_?time\s*[=:]\s*(\d{10,13})", re.I),
    re.compile(r"timeMs\s*=\s*(\d{10,13})"),
]
_NTP_ELAPSED_PATTERNS = [
    re.compile(r"mNtpElapsedRealtime\s*=\s*(\d+)"),
    re.compile(r"unixEpochTime\s*=\s*\d+@(\d+)"),         # combined e.g. 1234@5678
    re.compile(r"elapsed(?:Realtime|_ms|Ms)?\s*[=:]\s*(\d+)", re.I),
    re.compile(r"elapsedMs\s*=\s*(\d+)"),
    re.compile(r"ntpElapsed\s*[=:]\s*(\d+)", re.I),
]

# Android 14+ (TimeResult format): ISO-8601 datetime and PT duration
# e.g.  unixEpochTime=2026-06-17T08:41:20.605Z
#        elapsedRealtime=PT307H43M7.646S
_NTP_WALL_ISO_RE    = re.compile(
    r"unixEpochTime\s*=\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)")
_NTP_ELAPSED_ISO_RE = re.compile(
    r"elapsedRealtime\s*=\s*PT(?:(\d+)H)?(?:(\d+)M)?(\d+(?:\.\d+)?)S")

def _parse_iso_wall(text: str) -> Optional[int]:
    m = _NTP_WALL_ISO_RE.search(text)
    if not m:
        return None
    try:
        dt = datetime.fromisoformat(m.group(1).replace("Z", "+00:00"))
        return int(dt.timestamp() * 1000)
    except ValueError:
        return None

def _parse_iso_elapsed(text: str) -> Optional[int]:
    m = _NTP_ELAPSED_ISO_RE.search(text)
    if not m:
        return None
    hours   = int(m.group(1) or 0)
    minutes = int(m.group(2) or 0)
    seconds = float(m.group(3))
    return int((hours * 3600 + minutes * 60 + seconds) * 1000)

@dataclass
class NtpSnapshot:
    ntp_wall_ms: Optional[int]       # unix epoch ms of last successful sync
    ntp_elapsed_ms: Optional[int]    # device uptime ms at that sync
    raw_text: str                    # full file contents for debugging
    parse_note: str                  # what was found / why parsing failed

def _first_match(patterns: List[re.Pattern], text: str) -> Optional[int]:
    for pat in patterns:
        m = pat.search(text)
        if m:
            return int(m.group(1))
    return None

def parse_ntp_file(path: Path) -> NtpSnapshot:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as e:
        return NtpSnapshot(None, None, "", f"could not read file: {e}")

    wall    = _first_match(_NTP_WALL_PATTERNS,    text) or _parse_iso_wall(text)
    elapsed = _first_match(_NTP_ELAPSED_PATTERNS, text) or _parse_iso_elapsed(text)

    if wall is None and elapsed is None:
        note = ("no recognised NTP fields found — "
                "run with --show-samples to inspect the raw file")
    elif wall is None:
        note = f"elapsed={elapsed} found but unix wall time missing"
    elif elapsed is None:
        note = f"wall={wall} found but elapsed realtime missing"
    else:
        note = f"wall={wall} ms, elapsed={elapsed} ms"

    return NtpSnapshot(wall, elapsed, text, note)


@dataclass
class DriftResult:
    drift_ms: Optional[int]     # None if drift could not be computed
    new_sync_during_run: bool   # True if post shows a different sync than pre
    verdict: str                # human-readable one-liner
    pre: NtpSnapshot
    post: NtpSnapshot

_DRIFT_OK       = 50    # ms — below this is negligible
_DRIFT_MODERATE = 500   # ms — above this is a warning

def compute_ntp_drift(pre_path: Path, post_path: Path) -> DriftResult:
    pre  = parse_ntp_file(pre_path)
    post = parse_ntp_file(post_path)

    if pre.ntp_wall_ms is None or pre.ntp_elapsed_ms is None:
        return DriftResult(None, False,
            f"PRE file unparseable ({pre.parse_note})", pre, post)
    if post.ntp_wall_ms is None or post.ntp_elapsed_ms is None:
        return DriftResult(None, False,
            f"POST file unparseable ({post.parse_note})", pre, post)

    new_sync = (post.ntp_wall_ms != pre.ntp_wall_ms or
                post.ntp_elapsed_ms != pre.ntp_elapsed_ms)

    if not new_sync:
        return DriftResult(0, False,
            "no new NTP sync during run — drift not applicable (assumed 0)", pre, post)

    drift = ((post.ntp_wall_ms - pre.ntp_wall_ms) -
             (post.ntp_elapsed_ms - pre.ntp_elapsed_ms))

    abs_drift = abs(drift)
    if abs_drift < _DRIFT_OK:
        verdict = f"✓  negligible drift: {drift:+d} ms  (uptime_ms metrics unaffected)"
    elif abs_drift < _DRIFT_MODERATE:
        verdict = (f"⚠  moderate drift: {drift:+d} ms  "
                   f"(wall_time column shifted; uptime_ms metrics unaffected)")
    else:
        verdict = (f"✗  SIGNIFICANT drift: {drift:+d} ms  "
                   f"— wall_time unreliable for this run; use uptime_ms only")

    return DriftResult(drift, new_sync, verdict, pre, post)


# ── Output ────────────────────────────────────────────────────────────────────

_EVENTS_FIELDS = [
    "uptime_ms", "wall_time", "surface", "event_type",
    "rssi", "ssid", "bssid", "extras",
]

_SUMMARY_FIELDS = [
    "run_id", "device", "mark_pair",
    "run_start_uptime_ms", "run_end_uptime_ms", "run_duration_ms",
    "t_supplicant_disc_ms", "t_csv_wifi_lost_ms", "t_csv_net_disc_ms", "t_wa_disc_ms",
    "lat_supplicant_to_wifi_lost_ms", "lat_wifi_lost_to_wa_ms", "lat_supplicant_to_wa_ms",
    "rssi_at_start", "rssi_floor_30s", "rssi_at_disconnect",
    "disconnect_reason", "locally_generated", "disconnect_bssid",
    "estimated_distance_m", "ntp_drift_ms",
    "measured_distance_m", "pocket_side", "elapsed_walk_s", "speed_mps_computed",
    "warnings",
]

def write_events_csv(events: List[Event], path: Path) -> None:
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=_EVENTS_FIELDS)
        w.writeheader()
        for e in sorted(events, key=lambda x: x.uptime_ms):
            w.writerow({
                "uptime_ms":  e.uptime_ms,
                "wall_time":  e.wall_time,
                "surface":    e.surface,
                "event_type": e.event_type,
                "rssi":       "" if e.rssi is None else e.rssi,
                "ssid":       e.ssid or "",
                "bssid":      e.bssid or "",
                "extras":     e.extras,
            })

def append_summary_csv(s: RunSummary, path: Path) -> None:
    write_header = not path.exists()
    with open(path, "a", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=_SUMMARY_FIELDS)
        if write_header:
            w.writeheader()
        row = {fld: getattr(s, fld) for fld in _SUMMARY_FIELDS}
        row["warnings"] = " | ".join(s.warnings)
        w.writerow(row)


# ── Device registry ───────────────────────────────────────────────────────────

@dataclass
class DeviceInfo:
    number: int
    display_name: str   # human-readable label used in output files / summary rows
    short_id: str       # compact slug for filenames
    rooted: bool        # False → WhatsApp internal log unavailable, skip silently

DEVICE_REGISTRY: List[DeviceInfo] = [
    DeviceInfo(1, "Samsung S25 Edge",    "s25edge",  rooted=True),
    DeviceInfo(2, "Google Pixel 10",     "pixel10",  rooted=True),
    DeviceInfo(3, "Samsung Galaxy A52s", "a52s",     rooted=True),
    DeviceInfo(4, "Xiaomi Redmi A3",     "redmia3",  rooted=False),
]

def prompt_device_selection() -> DeviceInfo:
    """Print the numbered device menu and return the chosen DeviceInfo."""
    print()
    print("Select device:")
    for d in DEVICE_REGISTRY:
        tag = "  [not rooted — no WhatsApp log]" if not d.rooted else ""
        print(f"  {d.number}. {d.display_name}{tag}")
    print()
    while True:
        raw = input("Enter number (1–4): ").strip()
        if raw.isdigit():
            n = int(raw)
            for d in DEVICE_REGISTRY:
                if d.number == n:
                    return d
        print(f"  Please enter a number between 1 and {len(DEVICE_REGISTRY)}.")


# ── CLI ───────────────────────────────────────────────────────────────────────

def _derive_device(logcat_path: Optional[Path], csv_path: Path) -> str:
    stem = (logcat_path or csv_path).stem
    # samsung-s25edge-test_run0-1 → s25edge
    # logcat_s25edge_2026-06-04_r01 → s25edge
    m = re.search(r"(?:samsung-|logcat_)?(\w+?)(?:-test|_\d{4}|_run)", stem)
    return m.group(1) if m else stem

def _derive_run_id(csv_path: Path, device: str) -> str:
    stem = csv_path.stem
    # wifi_log_20260604_163256 → device_20260604_163256
    m = re.search(r"(\d{8}_\d{6})", stem)
    if m:
        return f"{device}_{m.group(1)}"
    # wifi_s25edge_2026-06-04_r01 → use as-is minus leading wifi_
    stem = re.sub(r"^wifi_", "", stem)
    return stem

def _prompt_path(label: str, required: bool = True) -> Optional[Path]:
    """Interactively ask for a file path. Loops until a valid file is given.
    If required=False, pressing Enter skips and returns None."""
    hint = "" if required else "  (press Enter to skip)"
    while True:
        raw = input(f"  {label}{hint}: ").strip()
        if not raw:
            if required:
                print("    Path is required — please enter a file path.")
                continue
            return None
        p = Path(raw)
        if not p.exists():
            print(f"    File not found: {p}")
            continue
        if not p.is_file():
            print(f"    Not a file: {p}")
            continue
        return p


def main() -> None:
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # All file paths are optional at the argparse level so the script can
    # prompt for any that are missing after device selection.
    ap.add_argument("--csv",       type=Path, default=None,
                    help="WifiLogger CSV (prompted if not supplied)")
    ap.add_argument("--logcat",    type=Path, default=None,
                    help="adb logcat -v threadtime capture (prompted if not supplied)")
    ap.add_argument("--whatsapp",  type=Path, default=None,
                    help="WhatsApp internal log (prompted for rooted devices if not supplied)")
    ap.add_argument("--device",    default=None)
    ap.add_argument("--run-id",    default=None, dest="run_id")
    ap.add_argument("--out-dir",   type=Path, default=Path("out"))
    ap.add_argument("--speed-mps", type=float, default=1.4)
    ap.add_argument("--year",      type=int, default=None)
    ap.add_argument("--ntp-pre",  type=Path, default=None,
                    help="Pre-run NTP snapshot (ntp_<RUN_ID>_pre.txt)")
    ap.add_argument("--ntp-post", type=Path, default=None,
                    help="Post-run NTP snapshot (ntp_<RUN_ID>_post.txt)")
    ap.add_argument("--covariates", type=Path, default=None,
                    help="Per-run covariates sidecar (covariates_<RUN_ID>.txt)")
    ap.add_argument("--show-samples", action="store_true")
    ap.add_argument("--wa-timestamp", default=None,
                    help="Custom regex with named groups: year(opt),month,day,hour,minute,second,ms(opt)")
    args = ap.parse_args()

    # ── Device selection (first, so prompts know whether WA is needed) ────────
    selected_device: Optional[DeviceInfo] = None
    if args.device:
        needle = args.device.lower()
        for d in DEVICE_REGISTRY:
            if d.short_id.lower() == needle or d.display_name.lower() == needle:
                selected_device = d
                break
        if selected_device is None:
            # Unknown name passed on CLI — honour it as-is, assume rooted
            selected_device = DeviceInfo(0, args.device, args.device, rooted=True)
    else:
        selected_device = prompt_device_selection()

    device = selected_device.display_name
    print(f"[*] Device  : {device} (id={selected_device.short_id})")

    # ── Prompt for any file paths not already supplied on the CLI ─────────────
    # Track whether we entered interactive mode — if so, also ask for optional
    # NTP files. If all required paths came from CLI args, don't interrupt a
    # scripted run with unexpected prompts.
    interactive = False

    needs_files = args.csv is None or args.logcat is None or (
        selected_device.rooted and args.whatsapp is None)

    if needs_files:
        interactive = True
        print()
        print("Enter file paths for this run:")
        if args.csv is None:
            args.csv     = _prompt_path("CSV file       (wifi_<RUN_ID>.csv)   ", required=True)
        if args.logcat is None:
            args.logcat  = _prompt_path("Logcat file    (logcat_<RUN_ID>.log) ", required=True)

    if not selected_device.rooted:
        if args.whatsapp is not None:
            args.whatsapp = None
        print()
        print("  ╔══════════════════════════════════════════════════════════════╗")
        print(f"  ║  {device} is not rooted.                          ")
        print("  ║  WhatsApp internal logs require root access (su) to read    ║")
        print("  ║  /data/data/com.whatsapp/files/Logs/whatsapp.log.           ║")
        print("  ║  Skipping WhatsApp log — WA latency metrics will be blank.  ║")
        print("  ╚══════════════════════════════════════════════════════════════╝")
        print()
    else:
        if args.whatsapp is None:
            interactive = True
            if not needs_files:
                print()
                print("Enter file paths for this run:")
            args.whatsapp = _prompt_path(
                "WhatsApp log   (WhatsApp_<RUN_ID>.log)", required=True)

    # NTP and covariates files are optional — only prompt for them in interactive mode
    if interactive:
        if args.ntp_pre is None:
            args.ntp_pre  = _prompt_path(
                "NTP pre file   (ntp_<RUN_ID>_pre.txt)     ", required=False)
        if args.ntp_post is None:
            args.ntp_post = _prompt_path(
                "NTP post file  (ntp_<RUN_ID>_post.txt)    ", required=False)
        if args.covariates is None:
            args.covariates = _prompt_path(
                "Covariates     (covariates_<RUN_ID>.txt)   ", required=False)
    print()

    # ── Show-samples mode ────────────────────────────────────────────────────
    if args.show_samples:
        for label, path in [("CSV", args.csv), ("LOGCAT", args.logcat), ("WHATSAPP", args.whatsapp)]:
            if path is None:
                continue
            print(f"\n=== {label}: {path} ===")
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    for i, line in enumerate(f):
                        if i >= 10:
                            break
                        print(f"  {line.rstrip()}")
            except OSError as e:
                print(f"  ERROR: {e}")
        if args.whatsapp:
            fi = _detect_wa_format(args.whatsapp)
            print(f"\nWhatsApp format detection: {'pattern_' + str(fi) if fi is not None else 'UNDETECTED'}")
            if fi is None:
                print("  → Use --wa-timestamp with a custom regex to handle this format.")
        return

    # ── Parse CSV ────────────────────────────────────────────────────────────
    print(f"[*] CSV     : {args.csv}")
    csv_events, boot_epoch_ms = parse_csv(args.csv)
    if not csv_events:
        sys.exit(f"[!] No events parsed from {args.csv} — check the file.")
    print(f"    {len(csv_events)} events  |  boot_epoch_ms={boot_epoch_ms}")

    year = args.year or int(csv_events[0].wall_time[:4]) if csv_events else datetime.now().year
    run_id_base = args.run_id or _derive_run_id(args.csv, selected_device.short_id)

    all_events: List[Event] = list(csv_events)

    # ── Parse logcat ─────────────────────────────────────────────────────────
    if args.logcat:
        print(f"[*] Logcat  : {args.logcat}")
        lc_events = parse_logcat(args.logcat, boot_epoch_ms, year)
        print(f"    {len(lc_events)} relevant events")
        all_events.extend(lc_events)
    else:
        print("[!] Logcat skipped")

    # ── Parse WhatsApp log ────────────────────────────────────────────────────
    custom_pat = None
    if args.wa_timestamp:
        try:
            custom_pat = re.compile(args.wa_timestamp)
        except re.error as e:
            sys.exit(f"[!] Invalid --wa-timestamp regex: {e}")

    if args.whatsapp:
        print(f"[*] WhatsApp: {args.whatsapp}")
        wa_events, wa_fmt = parse_whatsapp(
            args.whatsapp, boot_epoch_ms, year, custom_pat)
        print(f"    format={wa_fmt}  |  {len(wa_events)} network-related events")
        if not wa_events:
            print("    [!] Zero WA events matched — run with --show-samples to inspect format")
        all_events.extend(wa_events)

    # ── NTP drift check ───────────────────────────────────────────────────────
    drift_result: Optional[DriftResult] = None
    if args.ntp_pre and args.ntp_post:
        print(f"[*] NTP pre : {args.ntp_pre}")
        print(f"[*] NTP post: {args.ntp_post}")
        drift_result = compute_ntp_drift(args.ntp_pre, args.ntp_post)
        print(f"    {drift_result.verdict}")
        if drift_result.pre.parse_note:
            print(f"    pre  → {drift_result.pre.parse_note}")
        if drift_result.post.parse_note:
            print(f"    post → {drift_result.post.parse_note}")
    elif args.ntp_pre or args.ntp_post:
        print("[!] Provide both --ntp-pre and --ntp-post to compute drift (only one given)")
    else:
        print("[!] No NTP files → clock drift not checked (pass --ntp-pre / --ntp-post)")

    # ── Covariates ────────────────────────────────────────────────────────────
    covariates: Dict[str, str] = {}
    if args.covariates:
        print(f"[*] Covariates: {args.covariates}")
        covariates = parse_covariates(args.covariates)
        if covariates:
            print(f"    {len(covariates)} entries: {', '.join(covariates.keys())}")
        else:
            print("    [!] No entries parsed — check the file format (key=value)")
    else:
        print("[!] No covariates file → measured_distance_m and field covariates blank")

    # ── Segment runs ─────────────────────────────────────────────────────────
    all_events.sort(key=lambda x: x.uptime_ms)
    pairs = segment_runs(all_events)
    print(f"[*] Run mark pairs found: {len(pairs)}")

    # ── Process each pair ─────────────────────────────────────────────────────
    args.out_dir.mkdir(parents=True, exist_ok=True)
    summary_path = args.out_dir / "runs_summary.csv"

    for pair_idx, start_ms, end_ms in pairs:
        # Clip events to this run's window (+ 60 s after end/disconnect for tail)
        clip_lo = start_ms
        clip_hi = (end_ms or start_ms) + 120_000  # generous tail
        run_events = [e for e in all_events if clip_lo <= e.uptime_ms <= clip_hi]

        print(f"\n── Pair {pair_idx} ─────────────────────────────────────")
        print(f"   Events in window: {len(run_events)}")

        summary = compute_summary(
            pair_idx, start_ms, end_ms,
            run_events, run_id_base, device, args.speed_mps,
            wa_available=selected_device.rooted,
        )

        # Attach measured covariates from sidecar
        if covariates:
            for key, attr, label in [
                ("distance_m",        "measured_distance_m", "distance_m"),
                ("elapsed_walk_s",    "elapsed_walk_s",      "elapsed_walk_s"),
                ("speed_mps_computed","speed_mps_computed",  "speed_mps_computed"),
            ]:
                if key in covariates:
                    try:
                        setattr(summary, attr, float(covariates[key]))
                    except ValueError:
                        summary.warnings.append(
                            f"WARN: invalid {label} in covariates: {covariates[key]!r}")
            summary.pocket_side = covariates.get("pocket_side") or None

        # Attach drift to summary and add warning if significant
        if drift_result is not None and drift_result.drift_ms is not None:
            summary.ntp_drift_ms = drift_result.drift_ms
            if abs(drift_result.drift_ms) >= _DRIFT_MODERATE:
                summary.warnings.append(
                    f"DRIFT: NTP clock jumped {drift_result.drift_ms:+d} ms during run — "
                    f"wall_time column unreliable; use uptime_ms only")
            elif abs(drift_result.drift_ms) >= _DRIFT_OK:
                summary.warnings.append(
                    f"DRIFT: moderate NTP correction of {drift_result.drift_ms:+d} ms — "
                    f"uptime_ms metrics unaffected")

        events_path = args.out_dir / f"{summary.run_id}_events.csv"
        write_events_csv(run_events, events_path)
        append_summary_csv(summary, summary_path)

        # Console digest
        def _fmt(v: Optional[int]) -> str:
            return f"{v:,} ms" if v is not None else "—"
        def _fmf(v: Optional[float]) -> str:
            return f"{v:.1f} m" if v is not None else "—"

        print(f"   RSSI at start:                {summary.rssi_at_start} dBm")
        print(f"   RSSI floor (30 s):            {summary.rssi_floor_30s} dBm")
        print(f"   RSSI at disconnect:           {summary.rssi_at_disconnect} dBm")
        print(f"   t_supplicant_disc:            {_fmt(summary.t_supplicant_disc_ms)}")
        print(f"   t_csv_wifi_lost:              {_fmt(summary.t_csv_wifi_lost_ms)}")
        print(f"   t_wa_disc:                    {_fmt(summary.t_wa_disc_ms)}")
        print(f"   lat supplicant → CB_WIFI_LOST: {_fmt(summary.lat_supplicant_to_wifi_lost_ms)}")
        print(f"   lat CB_WIFI_LOST → WhatsApp:  {_fmt(summary.lat_wifi_lost_to_wa_ms)}")
        print(f"   lat supplicant → WhatsApp:    {_fmt(summary.lat_supplicant_to_wa_ms)}")
        print(f"   estimated distance:           {_fmf(summary.estimated_distance_m)}")
        print(f"   measured distance (field):    "
              f"{_fmf(summary.measured_distance_m) if summary.measured_distance_m is not None else '— (no covariates)'}")
        if summary.elapsed_walk_s is not None:
            print(f"   elapsed walk time:            {summary.elapsed_walk_s:.1f} s")
        if summary.speed_mps_computed is not None:
            print(f"   computed speed:               {summary.speed_mps_computed:.3f} m/s")
        print(f"   pocket side:                  {summary.pocket_side or '—'}")
        print(f"   disconnect reason:            {summary.disconnect_reason}  "
              f"(locally_generated={summary.locally_generated})")
        drift_str = (f"{summary.ntp_drift_ms:+d} ms" if summary.ntp_drift_ms is not None
                     else "— (no NTP files)")
        print(f"   NTP clock drift:              {drift_str}")
        if summary.warnings:
            print(f"   Validation:")
            for w in summary.warnings:
                print(f"     ⚠ {w}")
        print(f"   → {events_path}")

    print(f"\n[✓] Done. Summary appended to {summary_path}")


if __name__ == "__main__":
    main()
