# Azure Queue Wake Watcher

Wakes a sleeping build PC when a pipeline job gets stuck **queued** against its
offline agent - the case Azure cannot fix by itself.

## Why

Azure's "re-run failed jobs" only re-runs jobs whose result was *Failed* (plus
jobs downstream of them). The pipeline's `Wake_Windows` / `Wake_Linux` stages
succeeded in the first attempt, so they are frozen in a retry and never pulse
the relay again - the retried `Windows`/`Ubuntu` job just waits for an agent
that is powered off. No YAML arrangement fixes this: the relay pulse must run
on the always-on AlarmClock PC *before* the build job, and any such upstream
job is always "already succeeded" on a retry (making it downstream would be a
dependency cycle).

So instead of changing the pipeline, this watcher runs continuously on the
AlarmClock mini PC and watches Azure itself: when a job sits queued on
`WindowsPool`/`LinuxPool` for too long and the host stops answering `/ping/`,
it pulses the same relay the pipeline template pulses. Normal runs keep using
the existing `Wake_*` stages; the watcher catches retries - and also rescues a
normal run whose wake pulse misfired.

The build hosts therefore **keep sleeping after a failed build** (unchanged
behavior); a later "re-run failed jobs" wakes them automatically, with no
manual action.

## Files

- `azure-queue-wake-watcher.ps1` - the watcher (Windows PowerShell 5.1, no
  external modules, like the Local WiFi Wake listener it runs next to).
- `install_wake_watcher_task.cmd` - per-user Task Scheduler task at logon +
  first run. Uninstall: `uninstall_wake_watcher_task.cmd`.
- `queue_wake_watcher.log` - created next to the script at runtime.

## How it decides to pulse (safety)

A power-button pulse on an *awake* PC turns it off, so a pulse requires all of:

1. A request queued on the pool for at least `MinimumQueueAgeSec` (default
   180 s). The build job is only queued *after* the pipeline's Wake stage
   completed, so a healthy host boots and connects its agent well inside this
   window and the watcher stays out of the way.
2. `PingAttempts` (default 3, 10 s apart) failed `/ping/` checks against the
   host - the same endpoint and secret the `sleep-wake-signal.yml` template
   uses. An awake host with an offline agent is logged, never pulsed.
3. The per-relay cooldown (`PulseCooldownSec`, default 15 min) has expired.
4. `-DryRun` is not set.

## Setup (on the AlarmClock mini PC)

The [Local WiFi Wake host listener](../../../Local%20WiFi%20Wake/) must already
be installed and running (the watcher pulses relays through its HTTP API).

1. **PAT**: Azure DevOps → User settings → Personal access tokens. Custom
   token, scope **Agent Pools and Queues = Read & query**, no expiration.
2. **Configure** the top of `azure-queue-wake-watcher.ps1` (or set the
   `QUEUE_WATCHER_ORG`, `QUEUE_WATCHER_PROJECT`, `QUEUE_WATCHER_PAT`,
   `QUEUE_WATCHER_RELAY`, `QUEUE_WATCHER_PING_PORT` and
   `RELAY_LISTENER_SECRET` environment variables instead of hardcoding):
   org, project, PAT, the pool → COM port + ping-IP table (same values as the
   `alarm_clock` variable group and the template's COM3/COM4 mapping).
3. **Probe the API once.** The pending-job queue list is not an officially
   documented Azure REST API, so the script tries known URL shapes and sticks
   with the first that parses. With *any* job queued in the pipeline (e.g. a
   run waiting on any pool), run:
   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File .\azure-queue-wake-watcher.ps1 -Probe
   ```
   At least one candidate should show entries with your pool name(s) and a
   `queueStatus` like `queued`. If all three fail or only return pool-to-project
   mappings, keep the log and adjust the URL list in `Get-QueueUrlCandidates`.
4. **Dry run** in a console window and watch one pipeline pass:
   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File .\azure-queue-wake-watcher.ps1 -DryRun
   ```
   A healthy run should log `Queued request seen...` then `Queue cleared...`
   with no pulse. Ctrl+C stops it.
5. **Install**: `install_wake_watcher_task.cmd` (task
   `AzureQueueWakeWatcher`, starts at every logon - same logon caveat as the
   listener: a headless mini PC needs automatic logon).
6. **End-to-end test**: let a build fail (host sleeps as usual), then use
   Azure's *Re-run failed jobs*. Within ~`MinimumQueueAgeSec` + ping time the
   watcher should log the ping failures, pulse the relay, and the retried job
   should start on its own.

## Tuning

| Setting | Default | Notes |
| --- | --- | --- |
| `PollIntervalSec` | 60 | Azure API poll cadence. |
| `MinimumQueueAgeSec` | 180 | Must stay comfortably above the host's worst boot-to-agent-online time, or the watcher could double-pulse a host that is merely still booting after the pipeline's own wake. Raise it if boots are slow. |
| `PingAttempts` / `PingIntervalSec` | 3 / 10 | Consecutive ping failures required before pulsing. |
| `PulseCooldownSec` | 900 | Minimum spacing per relay. |

## Troubleshooting

- **403 from Azure**: PAT scope missing ("Agent Pools and Queues: Read &
  query") or PAT expired.
- **"No usable queue endpoint" in the log**: run `-Probe` and compare the raw
  responses; adjust `Get-QueueUrlCandidates`.
- **Watched pool never triggers**: the `$Pools` table matches on exact pool
  name (`WindowsPool`, `LinuxPool`); `Agent.Name` demands are irrelevant here.
- **Host stays awake but job queued** (agent service broken): logged with
  `host is awake, NOT pulsing` - fix the agent; the watcher will not power off
  a running machine.
- The log file is append-only and rotates only by hand.
- Restart after edits: `schtasks /end /tn AzureQueueWakeWatcher` then
  `schtasks /run /tn AzureQueueWakeWatcher` (the mutex keeps double instances
  from racing each other, but don't rely on it).
