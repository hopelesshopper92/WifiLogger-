#!/usr/bin/env bash
# wsl_adb_setup.sh — one-time WSL setup to point the adb client at the
# Windows-side adb server started by start_adb_server.ps1.
#
# Run once per machine (or after a Windows IP change):
#   bash wsl_adb_setup.sh
#
# After this, wifi_logger_ctl.sh works in WSL exactly like it does on Mac/Linux.
# The ANDROID_ADB_SERVER_ADDRESS setting is saved to ~/.bashrc and survives
# WSL restarts, so you never need to run this again unless the IP changes.

set -euo pipefail

# ── Detect the Windows host IP ────────────────────────────────────────────────
# WSL2 routes through a virtual adapter; the Windows host is always the
# nameserver entry in /etc/resolv.conf.
WIN_HOST=$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf)

if [[ -z "$WIN_HOST" ]]; then
    echo "ERROR: could not detect Windows host IP from /etc/resolv.conf"
    echo "  Are you running this inside WSL2?"
    exit 1
fi

echo "Detected Windows host IP: $WIN_HOST"

# ── Kill any WSL-local adb server ─────────────────────────────────────────────
# A local server would shadow the Windows one and fail (no USB access in WSL).
echo "Killing any WSL-local adb server..."
adb kill-server 2>/dev/null || true

# ── Apply to current shell immediately ───────────────────────────────────────
export ANDROID_ADB_SERVER_ADDRESS="$WIN_HOST"
export ANDROID_ADB_SERVER_PORT=5037

# ── Persist across future WSL sessions ───────────────────────────────────────
PROFILE="${HOME}/.bashrc"

# Remove any old entry so we don't accumulate stale lines
sed -i '/ANDROID_ADB_SERVER_ADDRESS/d' "$PROFILE"
sed -i '/ANDROID_ADB_SERVER_PORT/d'    "$PROFILE"

{
    echo ""
    echo "# adb client → Windows server (set by wsl_adb_setup.sh)"
    echo "export ANDROID_ADB_SERVER_ADDRESS=$WIN_HOST"
    echo "export ANDROID_ADB_SERVER_PORT=5037"
} >> "$PROFILE"

echo "Saved to $PROFILE"

# ── Verify ────────────────────────────────────────────────────────────────────
echo ""
echo "Testing connection to Windows adb server at $WIN_HOST:5037..."
echo "(make sure start_adb_server.ps1 is running in a Windows terminal)"
echo ""
adb devices
echo ""
echo "Setup complete. You can now run wifi_logger_ctl.sh from WSL."
echo ""
echo "NOTE: if you reboot Windows and the IP changes, re-run this script."
echo "      The Windows server must be running (start_adb_server.ps1) before"
echo "      any adb commands will work."
