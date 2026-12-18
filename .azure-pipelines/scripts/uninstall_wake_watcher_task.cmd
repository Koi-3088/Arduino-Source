@echo off
schtasks /end /tn "AzureQueueWakeWatcher" 2>nul
schtasks /delete /f /tn "AzureQueueWakeWatcher"
echo Removed AzureQueueWakeWatcher (the log file stays where it is).
