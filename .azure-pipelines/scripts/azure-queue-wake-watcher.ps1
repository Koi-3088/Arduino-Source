<#
  azure-queue-wake-watcher.ps1

  Runs 24/7 on the always-on AlarmClock mini PC, next to the Local WiFi Wake
  relay listener. It polls Azure DevOps for pipeline jobs sitting queued on
  WindowsPool / LinuxPool and, when such a job has waited longer than a normal
  boot+agent-online period and the host does not answer its /ping/ endpoint,
  pulses that host's power-button relay through the local listener's HTTP API.

  Why this exists: Azure's "re-run failed jobs" never re-runs jobs that
  already succeeded, so the pipeline's Wake_Windows / Wake_Linux stages do
  not fire on a retry attempt - the retried build job just waits forever for
  its sleeping agent. This watcher notices the stuck queue instead. It also
  self-heals a normal run whose Wake stage pulsed a relay that failed.

  Safety - a power-button pulse on an AWAKE PC turns it off, so:
    - A job must sit queued for at least MinimumQueueAgeSec (comfortably
      longer than boot + agent online, so this never races the pipeline's own
      Wake stage which runs before the build job is ever queued).
    - The host's /ping/ endpoint must fail PingAttempts checks in a row.
      An awake host with a dead agent is logged, never pulsed.
    - Per-relay cooldown between pulses.
    - -DryRun logs intended pulses without sending them.

  One-time setup, PAT scopes and the scheduled task:
  azure-queue-wake-watcher.README.md
#>

param(
    [switch]$Probe,  # Print raw Azure responses (validates the API shape), then exit.
    [switch]$DryRun  # Log instead of pulsing the relay.
)

$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

###########################################
#              Configuration              #
###########################################
# Edit here or supply via the environment variables in parentheses.

# Azure DevOps organization and project that host the pipeline.
$Org     = if ($env:QUEUE_WATCHER_ORG)     { $env:QUEUE_WATCHER_ORG }     else { 'EDIT-ME-org' }
$Project = if ($env:QUEUE_WATCHER_PROJECT) { $env:QUEUE_WATCHER_PROJECT } else { 'EDIT-ME-project' }
# PAT scope: Agent Pools and Queues = Read & query.
$Pat     = if ($env:QUEUE_WATCHER_PAT)     { $env:QUEUE_WATCHER_PAT }     else { 'EDIT-ME-PAT' }

# The Local WiFi Wake listener on THIS mini PC (it owns the relays).
$RelayBaseUrl = if ($env:QUEUE_WATCHER_RELAY) { $env:QUEUE_WATCHER_RELAY } else { 'http://127.0.0.1:8090/relay/' }
# Shared secret: same value the listener and the pipeline template use.
$RelaySecret = if ($env:RELAY_LISTENER_SECRET) { $env:RELAY_LISTENER_SECRET } else { 'EDIT-ME-secret' }

# The build hosts' own /ping/ endpoint (same IPs the alarm_clock variable group
# calls host_ip_windows / host_ip_linux, same port + secret).
$PingPort = if ($env:QUEUE_WATCHER_PING_PORT) { [int]$env:QUEUE_WATCHER_PING_PORT } else { 8090 }

# Pool -> relay port that powers its host, and the host's ping address.
$Pools = @(
    [pscustomobject]@{ Pool = 'WindowsPool'; ComPort = 'COM3'; PingHost = 'EDIT-ME-windows-ip' }
    [pscustomobject]@{ Pool = 'LinuxPool';   ComPort = 'COM4'; PingHost = 'EDIT-ME-linux-ip' }
)

$ApiVersion         = '6.0'
$PollIntervalSec    = 60
$MinimumQueueAgeSec = 180   # Must exceed the worst normal boot+agent-online time.
$PingAttempts       = 3
$PingIntervalSec    = 10
$PulseCooldownSec   = 900
$LogFile            = Join-Path $PSScriptRoot 'queue_wake_watcher.log'

###########################################
#                 Helpers                 #
###########################################

function Write-Log([string]$Message)
{
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

function Get-AzdoRest([string]$Uri)
{
    $auth = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$Pat"))
    return Invoke-RestMethod -Uri $Uri -Headers @{ Authorization = "Basic $auth" } -TimeoutSec 30
}

# The pending-job queue list is not an officially documented REST API, so try
# the known URL shapes in order and stick with the first that parses. Run with
# -Probe to see everything the service returns if none of them work.
function Get-QueueUrlCandidates
{
    @(
        "https://dev.azure.com/$Org/$Project/_apis/distributedtask/queues?api-version=$ApiVersion&queueStatus=Queued&queueStatus=Preparing"
        "https://dev.azure.com/$Org/$Project/_apis/distributedtask/queues?api-version=$ApiVersion&queueStatus=2&queueStatus=1"
        "https://dev.azure.com/$Org/$Project/_apis/distributedtask/queues?api-version=3.2&queueStatus=queued"
    )
}

$Script:TerminalStatuses = @('invalid', 'finished', 'cancelrequested', 'canceled', 'cancelled', 'timeout', '0', '3', '4', '5', '6')

function Test-PendingEntry($Entry)
{
    if ($null -eq $Entry.queueStatus) {
        return $false
    }
    $status = "$($Entry.queueStatus)".Trim().ToLowerInvariant()
    return ($Script:TerminalStatuses -notcontains $status)
}

# The documented queues API returns pool-to-project mappings (no queueStatus,
# but a projectId + pool on every entry). That shape is useless here.
function Test-LooksLikeQueueMappings($Entries)
{
    foreach ($entry in $Entries) {
        if ($null -ne $entry.queueStatus) {
            return $false
        }
    }
    foreach ($entry in $Entries) {
        if ($entry.projectId -and $entry.pool) {
            return $true
        }
    }
    return $false
}

$Script:PreferredQueueUrl = $null

# Returns a hashtable of pool name -> $true for pools with a queued request.
function Get-QueuedPoolNames
{
    $urls = Get-QueueUrlCandidates
    if ($Script:PreferredQueueUrl) {
        $urls = @($Script:PreferredQueueUrl) + @($urls | Where-Object { $_ -ne $Script:PreferredQueueUrl })
    }
    $lastError = 'none'
    foreach ($url in $urls) {
        try {
            $response = Get-AzdoRest $url
            $entries = @($response.value | Where-Object { $_ })
            if (Test-LooksLikeQueueMappings $entries) {
                $lastError = "returned pool mappings, not job requests: $url"
                continue
            }
            $names = @{}
            foreach ($entry in $entries) {
                if (-not (Test-PendingEntry $entry)) {
                    continue
                }
                $poolName = $null
                if ($entry.pool -and $entry.pool.name) {
                    $poolName = $entry.pool.name
                } elseif ($entry.poolName) {
                    $poolName = $entry.poolName
                }
                if ($poolName) {
                    $names[$poolName] = $true
                }
            }
            $Script:PreferredQueueUrl = $url
            return $names
        } catch {
            $lastError = "$url -> $_"
        }
    }
    throw "No usable queue endpoint. Last error: $lastError (run with -Probe to inspect the raw responses)"
}

function Test-HostAwake([string]$Ip)
{
    try {
        $response = Invoke-WebRequest -Uri "http://${Ip}:$PingPort/ping/" -Headers @{ 'X-Auth' = $RelaySecret } -TimeoutSec 5 -UseBasicParsing -ErrorAction Stop
        return ($response.Content.Trim() -eq 'ack')
    } catch {
        return $false
    }
}

function Send-RelayPulse([string]$ComPort)
{
    $uri = '{0}?port={1}&ch=1&action=pulse&ms=1000' -f $RelayBaseUrl.TrimEnd('/'), $ComPort
    $reply = Invoke-RestMethod -Uri $uri -Headers @{ 'X-Auth' = $RelaySecret } -TimeoutSec 30
    if ("$reply".Trim() -ne 'ok') {
        throw "relay replied '$reply'"
    }
}

###########################################
#                Probe mode               #
###########################################

if ($Probe) {
    foreach ($url in Get-QueueUrlCandidates) {
        Write-Log "PROBE $url"
        try {
            $json = (Get-AzdoRest $url) | ConvertTo-Json -Depth 8
            if ($json.Length -gt 4000) {
                $json = $json.Substring(0, 4000) + ' ...[truncated]'
            }
            Write-Log "PROBE response: $json"
        } catch {
            Write-Log "PROBE failed: $_"
        }
    }
    Write-Log 'Probe done. If no candidate listed queued entries with a pool name, adjust the URLs above.'
    exit 0
}

###########################################
#                 Main loop               #
###########################################

$Script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Local\AzureQueueWakeWatcher')
if (-not $Script:InstanceMutex.WaitOne(0)) {
    Write-Log 'Another watcher instance is already running. Exiting.'
    exit 0
}

Write-Log ("Watcher starting. org={0} project={1} poll={2}s minQueueAge={3}s dryRun={4}" -f $Org, $Project, $PollIntervalSec, $MinimumQueueAgeSec, [bool]$DryRun)

$queuedSince = @{}
$lastPulse   = @{}

while ($true) {
    try {
        $queuedPools = Get-QueuedPoolNames
        $now = Get-Date
        foreach ($poolConfig in $Pools) {
            $pool = $poolConfig.Pool
            if ($queuedPools.ContainsKey($pool)) {
                if (-not $queuedSince.ContainsKey($pool)) {
                    $queuedSince[$pool] = $now
                    Write-Log "Queued request seen on $pool."
                    continue
                }
                $ageSec = [int]($now - $queuedSince[$pool]).TotalSeconds
                if ($ageSec -lt $MinimumQueueAgeSec) {
                    continue
                }
                if ($lastPulse.ContainsKey($poolConfig.ComPort)) {
                    $sincePulseSec = [int]($now - $lastPulse[$poolConfig.ComPort]).TotalSeconds
                    if ($sincePulseSec -lt $PulseCooldownSec) {
                        Write-Log "Pool $pool queued ${ageSec}s; relay $($poolConfig.ComPort) still in cooldown (${sincePulseSec}s since last pulse)."
                        continue
                    }
                }
                $awake = $false
                for ($attempt = 1; $attempt -le $PingAttempts; $attempt++) {
                    if (Test-HostAwake $poolConfig.PingHost) {
                        $awake = $true
                        break
                    }
                    if ($attempt -lt $PingAttempts) {
                        Start-Sleep -Seconds $PingIntervalSec
                    }
                }
                if ($awake) {
                    Write-Log "Pool $pool queued ${ageSec}s but $($poolConfig.PingHost) answers /ping/ - host is awake, NOT pulsing. Agent-side problem?"
                    continue
                }
                Write-Log "Pool $pool queued ${ageSec}s and $($poolConfig.PingHost) unreachable across $PingAttempts pings. Host looks asleep."
                if ($DryRun) {
                    Write-Log "DRY RUN: would pulse $($poolConfig.ComPort) for pool $pool."
                    $lastPulse[$poolConfig.ComPort] = Get-Date
                    continue
                }
                try {
                    Send-RelayPulse $poolConfig.ComPort
                    $lastPulse[$poolConfig.ComPort] = Get-Date
                    Write-Log "Pulse sent on $($poolConfig.ComPort) to wake the $pool host."
                } catch {
                    Write-Log "Relay pulse failed on $($poolConfig.ComPort): $_"
                }
            } elseif ($queuedSince.ContainsKey($pool)) {
                $waitedSec = [int]($now - $queuedSince[$pool]).TotalSeconds
                Write-Log "Queue cleared on $pool (waited ${waitedSec}s)."
                $queuedSince.Remove($pool)
            }
        }
    } catch {
        Write-Log "Poll error: $_"
    }
    Start-Sleep -Seconds $PollIntervalSec
}
