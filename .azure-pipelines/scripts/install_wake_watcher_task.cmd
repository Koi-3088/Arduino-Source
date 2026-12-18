@echo off
rem Installs azure-queue-wake-watcher.ps1 as a per-user task that starts at every
rem logon (same pattern as the Local WiFi Wake listener task). No admin needed:
rem the watcher only talks to localhost, the LAN, and its own log file.
schtasks /create /f /tn "AzureQueueWakeWatcher" /sc onlogon /rl limited /tr "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%~dp0azure-queue-wake-watcher.ps1\""
if errorlevel 1 (
    echo Failed to create the AzureQueueWakeWatcher task.
    exit /b 1
)
schtasks /run /tn "AzureQueueWakeWatcher"
echo Installed AzureQueueWakeWatcher (starts at logon). Log: %~dp0queue_wake_watcher.log
