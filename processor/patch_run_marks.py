#!/usr/bin/env python3
"""
patch_run_marks.py  —  Fix run-mark labelling in log files captured before the
                       WifiLoggerService label bug was corrected.

PROBLEM
-------
The old service code incremented an internal runCounter on *every* MARK intent
and hardcoded the label as "RUN_<N>_START" regardless of whether the mark was
the start or end of a run.  Because each CSV file is exactly one run, this
produced:

  event=RUN_START  extras=run=1,label=RUN_1_START              ← correct intent
  event=RUN_START  extras=run=2,label=RUN_2_START[,distance_m=…] ← wrong: should be RUN_END

WHAT THIS SCRIPT DOES
---------------------
For each file pair (wifi_<RUN_ID>.csv  +  logcat_<RUN_ID>.log):

  CSV rows
    run=1,label=RUN_1_START              →  label=<RUN_ID>_START  (event stays RUN_START)
    run=2,label=RUN_2_START[,distance…]  →  label=<RUN_ID>_END[,distance…]
                                            (event changes to RUN_END; distance preserved)

  Logcat lines (two patterns per MARK)
    MARK | label=RUN_1_START | t=   →  MARK | label=<RUN_ID>_START | t=
    MARK | label=RUN_2_START | t=   →  MARK | label=<RUN_ID>_END   | t=
    Echoed CSV row with run=1,...   →  corrected inline
    Echoed CSV row with run=2,...   →  corrected inline (event column also fixed)

ENCODING
--------
  CSV files are UTF-8.  Logcat and WhatsApp files produced by the PowerShell tee
  on Windows are UTF-16 LE (BOM 0xFF 0xFE).  The script detects the encoding
  automatically and writes patched files back in the same encoding.

USAGE
-----
  # Patch a single CSV (logcat auto-discovered in the same directory):
  python3 processor/patch_run_marks.py wifi_s25edge_2026-06-11_r02.csv

  # Patch a single logcat only:
  python3 processor/patch_run_marks.py logcat_s25edge_2026-06-11_r02.log

  # Patch everything in a directory:
  python3 processor/patch_run_marks.py processor/

  # Dry-run — print what would change without touching files:
  python3 processor/patch_run_marks.py --dry-run processor/

  # Override the RUN_ID used for label construction (when filename is non-standard):
  python3 processor/patch_run_marks.py --run-id s25edge_2026-06-11_r02 wifi_run2.csv
"""

import argparse
import os
import re
import shutil
import tempfile


# ---------------------------------------------------------------------------
# Encoding detection
# ---------------------------------------------------------------------------

def _detect_encoding(path: str) -> str:
    """
    Return the file's text encoding based on its BOM.
      UTF-16 LE (0xFF 0xFE) → 'utf-16'   (Python codec handles BOM automatically)
      UTF-16 BE (0xFE 0xFF) → 'utf-16'
      anything else          → 'utf-8'
    """
    with open(path, 'rb') as f:
        bom = f.read(2)
    return 'utf-16' if bom in (b'\xff\xfe', b'\xfe\xff') else 'utf-8'


# ---------------------------------------------------------------------------
# RUN_ID extraction
# ---------------------------------------------------------------------------

def run_id_from_path(path: str) -> str | None:
    """
    Extract the RUN_ID from a filename that follows the convention:
      wifi_<RUN_ID>.csv   or   logcat_<RUN_ID>.log   or   WhatsApp_<RUN_ID>.log
    Returns None when the name does not match.
    """
    name = os.path.basename(path)
    m = re.match(r'^(?:wifi|logcat|WhatsApp)_(.+?)\.(?:csv|log)$', name, re.IGNORECASE)
    return m.group(1) if m else None


# ---------------------------------------------------------------------------
# CSV patching
# ---------------------------------------------------------------------------

# Buggy extras prefixes produced by the old service (literal substring match).
# The END prefix may be followed by ",distance_m=…" which must be preserved.
_OLD_START_EXTRAS = "run=1,label=RUN_1_START"
_OLD_END_EXTRAS   = "run=2,label=RUN_2_START"


def _patch_csv_line(line: str, run_id: str) -> tuple[str, str | None]:
    """
    Returns (new_line, description_of_change | None).
    Operates on the raw text line (may or may not end with newline).
    Any ,distance_m=… that follows the end-mark extras is kept intact.
    """
    if _OLD_START_EXTRAS in line:
        new_line = line.replace(_OLD_START_EXTRAS, f"label={run_id}_START")
        return new_line, f"START extras: '{_OLD_START_EXTRAS}' → 'label={run_id}_START'"

    if _OLD_END_EXTRAS in line:
        # Replace the buggy prefix; anything after it (e.g. ,distance_m=…) is kept.
        new_line = line.replace(_OLD_END_EXTRAS, f"label={run_id}_END")
        # Fix the event-type column: wall_time,uptime_ms,RUN_START,… → RUN_END
        new_line = re.sub(
            r'(^[^,]+,[^,]+,)RUN_START(,)',
            r'\1RUN_END\2',
            new_line,
        )
        return new_line, (
            f"END extras: '{_OLD_END_EXTRAS}[,…]' → 'label={run_id}_END[,…]'  "
            f"+ event: RUN_START → RUN_END"
        )

    return line, None


def patch_csv(path: str, run_id: str, dry_run: bool,
              backup_dir: str | None = None) -> int:
    """Patch a CSV file in-place. Returns number of lines changed."""
    encoding = _detect_encoding(path)
    changed = 0
    new_lines: list[str] = []

    with open(path, encoding=encoding) as fh:
        for lineno, line in enumerate(fh, start=1):
            new_line, desc = _patch_csv_line(line, run_id)
            if desc:
                print(f"  CSV  line {lineno:4d}: {desc}")
                changed += 1
            new_lines.append(new_line)

    if changed and not dry_run:
        _write_backup_and_replace(path, new_lines, encoding, backup_dir)

    return changed


# ---------------------------------------------------------------------------
# Logcat patching
# ---------------------------------------------------------------------------

def _patch_logcat_line(line: str, run_id: str) -> tuple[str, str | None]:
    """
    Handles both logcat line patterns emitted by WifiLoggerService:
      1.  MARK | label=RUN_1_START | t=…   (human-readable summary)
      2.  <full CSV row echoed via Log.i>   (same format as the CSV file)
    """
    # Pattern 1 — MARK summary line
    if "MARK | label=RUN_1_START |" in line:
        new_line = line.replace("MARK | label=RUN_1_START |",
                                f"MARK | label={run_id}_START |")
        return new_line, f"logcat MARK: RUN_1_START → {run_id}_START"

    if "MARK | label=RUN_2_START |" in line:
        new_line = line.replace("MARK | label=RUN_2_START |",
                                f"MARK | label={run_id}_END |")
        return new_line, f"logcat MARK: RUN_2_START → {run_id}_END"

    # Pattern 2 — echoed CSV row (same rules as the CSV patcher)
    if _OLD_START_EXTRAS in line or _OLD_END_EXTRAS in line:
        new_line, desc = _patch_csv_line(line, run_id)
        if desc:
            return new_line, f"logcat echo — {desc}"

    return line, None


def patch_logcat(path: str, run_id: str, dry_run: bool,
                 backup_dir: str | None = None) -> int:
    """Patch a logcat (or WhatsApp) log file in-place. Returns number of lines changed."""
    encoding = _detect_encoding(path)
    changed = 0
    new_lines: list[str] = []

    with open(path, encoding=encoding) as fh:
        for lineno, line in enumerate(fh, start=1):
            new_line, desc = _patch_logcat_line(line, run_id)
            if desc:
                print(f"  LOG  line {lineno:4d}: {desc}")
                changed += 1
            new_lines.append(new_line)

    if changed and not dry_run:
        _write_backup_and_replace(path, new_lines, encoding, backup_dir)

    return changed


# ---------------------------------------------------------------------------
# File helpers
# ---------------------------------------------------------------------------

def _write_backup_and_replace(path: str, new_lines: list[str], encoding: str,
                               backup_dir: str | None = None) -> None:
    """
    Write a .bak backup then overwrite the original in the detected encoding.

    Backup location priority:
      1. backup_dir argument (explicit --backup-dir)
      2. Same directory as the source file (default, if writable)
      3. ./patch_backups/ in the current working directory (fallback)
    """
    src_dir = os.path.dirname(os.path.abspath(path))
    bak_name = os.path.basename(path) + ".bak"

    # Determine where to write the backup
    if backup_dir:
        os.makedirs(backup_dir, exist_ok=True)
        bak_path = os.path.join(backup_dir, bak_name)
    else:
        bak_path = os.path.join(src_dir, bak_name)
        # Check if we can create a file in the source directory
        try:
            probe = os.path.join(src_dir, ".patch_probe")
            open(probe, 'w').close()
            os.unlink(probe)
        except OSError:
            # Source directory is not writable for new files; use local fallback
            fallback = os.path.join(os.getcwd(), "patch_backups")
            os.makedirs(fallback, exist_ok=True)
            bak_path = os.path.join(fallback, bak_name)

    shutil.copy2(path, bak_path)
    with open(path, "w", encoding=encoding) as fh:
        fh.writelines(new_lines)
    print(f"  → written  (backup: {bak_path}, encoding: {encoding})")


def _companion_path(path: str) -> str | None:
    """
    Given a CSV path return the likely logcat path and vice-versa,
    if the companion file actually exists.
    """
    name = os.path.basename(path)
    directory = os.path.dirname(path) or "."

    if name.startswith("wifi_") and name.endswith(".csv"):
        run_id = name[len("wifi_"):-len(".csv")]
        companion = os.path.join(directory, f"logcat_{run_id}.log")
    elif name.startswith("logcat_") and name.endswith(".log"):
        run_id = name[len("logcat_"):-len(".log")]
        companion = os.path.join(directory, f"wifi_{run_id}.csv")
    else:
        return None

    return companion if os.path.isfile(companion) else None


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def process_file(path: str, run_id_override: str | None, dry_run: bool,
                 backup_dir: str | None = None) -> None:
    run_id = run_id_override or run_id_from_path(path)
    if not run_id:
        print(f"SKIP {path}  — cannot infer RUN_ID from filename "
              f"(use --run-id to specify it)")
        return

    name = os.path.basename(path)
    enc  = _detect_encoding(path)
    print(f"\n{'[DRY-RUN] ' if dry_run else ''}Processing: {name}  "
          f"(RUN_ID={run_id}, encoding={enc})")

    if name.endswith(".csv"):
        n = patch_csv(path, run_id, dry_run, backup_dir)
    elif name.endswith(".log"):
        n = patch_logcat(path, run_id, dry_run, backup_dir)
    else:
        print("  SKIP — unrecognised extension")
        return

    if n == 0:
        print("  (no matching lines — file may already be patched or has no run marks)")
    else:
        action = "would change" if dry_run else "changed"
        print(f"  {n} line(s) {action}.")


def collect_targets(targets: list[str]) -> list[str]:
    """Expand any directories to their csv/log children."""
    paths: list[str] = []
    for t in targets:
        if os.path.isdir(t):
            for fname in sorted(os.listdir(t)):
                if fname.endswith(".csv") or fname.endswith(".log"):
                    paths.append(os.path.join(t, fname))
        else:
            paths.append(t)
    return paths


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Patch run-mark labels in WifiLogger CSV and logcat files.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument(
        "targets", nargs="+",
        help="CSV file(s), logcat file(s), or directories to scan",
    )
    parser.add_argument(
        "--run-id",
        metavar="RUN_ID",
        help="Override the RUN_ID used for label construction "
             "(useful when the filename does not follow the standard convention)",
    )
    parser.add_argument(
        "--dry-run", action="store_true",
        help="Print what would change without modifying any files",
    )
    parser.add_argument(
        "--backup-dir",
        metavar="DIR",
        help="Directory to write .bak backups (default: same dir as source file; "
             "falls back to ./patch_backups/ when that directory is not writable)",
    )
    args = parser.parse_args()

    paths = collect_targets(args.targets)
    seen: set[str] = set()

    for path in paths:
        real = os.path.realpath(path)
        if real in seen:
            continue
        seen.add(real)

        if not os.path.isfile(path):
            print(f"SKIP {path}  — not found")
            continue

        process_file(path, args.run_id, args.dry_run, args.backup_dir)

        # Auto-patch the companion file (CSV ↔ logcat) so you don't have to
        # list both explicitly.
        companion = _companion_path(path)
        if companion:
            real_c = os.path.realpath(companion)
            if real_c not in seen:
                seen.add(real_c)
                process_file(companion, args.run_id, args.dry_run, args.backup_dir)

    print("\nDone." if not args.dry_run else "\nDry-run complete — no files were modified.")


if __name__ == "__main__":
    main()
