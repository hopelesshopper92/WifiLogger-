#Requires -Version 5.1
<#
.SYNOPSIS
    Start the Windows adb server so WSL can reach it over TCP.
    Run this ONCE in a PowerShell window before starting wifi_logger_ctl.sh
    from WSL. Keep this window open for the duration of the test session.

.DESCRIPTION
    adb has a clean server/client split. This script makes Windows own the
    USB connection (server) while WSL runs the bash control script (client).
    The server listens on all interfaces (-a) so WSL2's virtual network can
    reach it at the Windows host IP on port 5037.

    One-time WSL setup (run wsl_adb_setup.sh once after this):
        wsl_adb_setup.sh points the WSL adb client at this server and saves
        the setting to ~/.bashrc so it persists across WSL sessions.

.NOTES
    If you see "error: no devices" in WSL, check:
      1. This window is still open (server is still running)
      2. The phone is connected and USB debugging is enabled
      3. You have accepted the "Allow USB debugging" dialog on the phone
      4. Re-run wsl_adb_setup.sh if Windows assigned a new host IP after reboot
#>

Write-Host ""
Write-Host "=== Windows adb Server for WSL ===" -ForegroundColor Cyan
Write-Host ""

# Kill any existing server first so the port binding is clean
Write-Host "Stopping any existing adb server..."
& adb kill-server
Start-Sleep -Milliseconds 500

# Start server bound to all interfaces on port 5037.
# nodaemon keeps it in the foreground — this window must stay open.
Write-Host "Starting adb server (listening on 0.0.0.0:5037)..."
Write-Host ""
Write-Host "Keep this window open during your test session." -ForegroundColor Yellow
Write-Host "In WSL, run wsl_adb_setup.sh if this is the first time, then wifi_logger_ctl.sh." -ForegroundColor Yellow
Write-Host ""
& adb -a -P 5037 nodaemon server start
