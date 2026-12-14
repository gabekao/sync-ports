[CmdletBinding()]
param(
    [string]$TaskName = "SyncPorts-ProtonVPN-qBittorrent"
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\sync-common.ps1"

$config = Get-SyncConfig -ScriptRoot $PSScriptRoot
$status = $null

if (Test-Path -LiteralPath $config.StatusPath) {
    $status = Get-Content -LiteralPath $config.StatusPath -Raw | ConvertFrom-Json
}

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
$taskState = if ($task) { [string]$task.State } else { "Missing" }

$powerShellProcesses = @(Get-CimInstance Win32_Process |
    Where-Object { $_.Name -in @("powershell.exe", "pwsh.exe") })
$processes = @($powerShellProcesses |
    Where-Object { $_.CommandLine -match [regex]::Escape("watch-port.ps1") })

$watcherProcess = $null
if ($status -and $status.watcherPid) {
    # The watcher runs elevated, so a non-elevated shell cannot read its CommandLine (it is null).
    # In that case trust the PID the watcher recorded, as long as it is still a PowerShell process.
    $watcherProcess = $powerShellProcesses | Where-Object {
        $_.ProcessId -eq [int]$status.watcherPid -and
        (-not $_.CommandLine -or $_.CommandLine -match [regex]::Escape("watch-port.ps1"))
    } | Select-Object -First 1
}
if (-not $watcherProcess) {
    $watcherProcess = $processes | Select-Object -First 1
}

$heartbeatAgeSeconds = $null
$heartbeatFresh = $false
if ($status -and $status.lastHeartbeatAt) {
    $heartbeatAt = ConvertTo-SyncTimestamp $status.lastHeartbeatAt
    $heartbeatAgeSeconds = [math]::Round(([datetimeoffset]::Now - $heartbeatAt).TotalSeconds, 1)
    $heartbeatFresh = $heartbeatAgeSeconds -le ($config.HeartbeatIntervalSeconds + 30)
}

$effectiveState = "unknown"
if ($watcherProcess -and $heartbeatFresh) {
    $effectiveState = "running"
}
elseif ($watcherProcess) {
    $effectiveState = "stale-heartbeat"
}
elseif ($status -and $status.state -eq "terminated") {
    $effectiveState = "terminated"
}
elseif ($taskState -eq "Running") {
    $effectiveState = "starting"
}
elseif ($taskState -eq "Ready") {
    $effectiveState = "not-running"
}

function Get-StatusField {
    param([string]$Name)
    if ($status -and ($status.PSObject.Properties.Name -contains $Name)) {
        return $status.$Name
    }
    return $null
}

$firewallLock = "none (firewall-lock.ps1 has not been run)"
try {
    $lock = Get-QbtFirewallLockState
    if ($lock) {
        $firewallLock = "$($lock.Rules) rules allow only $(@($lock.AllowedAddresses) -join ', ') on $($lock.InterfaceAlias)"
        if (@($lock.UnallowedAddresses).Count) {
            $firewallLock = "BLOCKING $(@($lock.UnallowedAddresses) -join ', ') (the adapter's new address); run firewall-lock.ps1 again. $firewallLock"
        }
        elseif ($lock.Disabled) {
            $firewallLock += "; $($lock.Disabled) disabled"
        }
    }
}
catch {
    $firewallLock = "unknown ($($_.Exception.Message))"
}

[pscustomobject]@{
    EffectiveState = $effectiveState
    TaskState = $taskState
    WatcherPid = if ($watcherProcess) { $watcherProcess.ProcessId } else { $null }
    ProtonPortState = Get-StatusField -Name "protonPortState"
    ProtonPortAgeSeconds = Get-StatusField -Name "protonPortAgeSeconds"
    ProtonPortTimestamp = Get-StatusField -Name "protonPortTimestamp"
    LogWatchMode = Get-StatusField -Name "logWatchMode"
    ConnectionStatus = Get-StatusField -Name "connectionStatus"
    DhtNodes = Get-StatusField -Name "dhtNodes"
    DhtStallSince = Get-StatusField -Name "dhtStallSince"
    QbtRestartCount = Get-StatusField -Name "qbtRestartCount"
    LastQbtRestartAt = Get-StatusField -Name "lastQbtRestartAt"
    ActiveTorrents = Get-StatusField -Name "activeTorrents"
    LastAppliedPort = Get-StatusField -Name "lastAppliedPort"
    PendingPort = Get-StatusField -Name "pendingPort"
    BindAddress = Get-StatusField -Name "bindAddress"
    FirewallLock = $firewallLock
    BindFailedPort = Get-StatusField -Name "bindFailedPort"
    LastPortReservation = Get-StatusField -Name "lastPortReservation"
    BindRepairCount = Get-StatusField -Name "bindRepairCount"
    LastBindRepairAt = Get-StatusField -Name "lastBindRepairAt"
    WinnatRestartCount = Get-StatusField -Name "winnatRestartCount"
    LastWinnatRestartAt = Get-StatusField -Name "lastWinnatRestartAt"
    ReconnectCount = Get-StatusField -Name "reconnectCount"
    LastReconnectAt = Get-StatusField -Name "lastReconnectAt"
    ProtonVpnLogPath = $config.ProtonVpnLogPath
    LastHeartbeatAt = Get-StatusField -Name "lastHeartbeatAt"
    HeartbeatAgeSeconds = $heartbeatAgeSeconds
    StatusPath = $config.StatusPath
    LogPath = $config.LogPath
    LastError = Get-StatusField -Name "error"
} | Format-List
