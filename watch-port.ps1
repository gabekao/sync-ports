[CmdletBinding()]
param(
    [int]$QbtRetryDelaySeconds = 10
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\sync-common.ps1"
. "$PSScriptRoot\diagnostics.ps1"

$script:LogEventSource = "SyncPorts.ProtonLog"
$script:NetChangeSource = "SyncPorts.NetChange"

$script:Config = $null
$script:LastAppliedPort = $null
$script:PendingPort = $null
$script:LastRetryAt = $null
$script:WatcherStartedAt = $null
$script:LastPortStatus = $null
$script:LastLoggedPortMessage = $null
$script:ProtonLogWatcher = $null
$script:LastLogWatchMessage = $null

$script:QbtSession = $null
$script:NextLivenessAt = $null
$script:ConnectionStatus = $null
$script:ActiveTorrents = $null
$script:FirewalledSinceAt = $null
$script:DisconnectedSinceAt = $null
$script:StalePortSinceAt = $null
$script:LastReconnectAt = $null
$script:ReconnectCount = 0
$script:LastLoggedQbtError = $null
$script:LastLoggedLoopError = $null

$script:BindAddress = $null
$script:LastPortReservation = $null
$script:BindRepairCount = 0
$script:LastBindRepairAt = $null
$script:WinnatRestartCount = 0
$script:LastWinnatRestartAt = $null
$script:BindFailedPort = $null
$script:BindFailedAt = $null
$script:LastSkippedRepairMessage = $null

$script:DhtNodes = $null
$script:DhtStallSinceAt = $null
$script:DhtProbeFailed = $false
$script:QbtRestartCount = 0
$script:LastQbtRestartAt = $null
$script:QbtRestartsWithoutRecovery = 0
$script:LastStallMessage = $null
$script:LastFirewallLockMessage = $null

$script:NetChangeRegistered = $false
$script:AdapterAlias = "ProtonVPN"
$script:AdapterState = $null
# Proton's WireGuard tunnel address; replaced by the adapter's real address whenever it is seen.
$script:LastTunnelAddress = "10.2.0.2"
$script:ReconnectDiag = $null
$script:HangDiagFolder = $null

function Format-StatusTime {
    param($Time)
    if ($Time) {
        return $Time.ToString("o")
    }
    return $null
}

function Update-WatcherStatus {
    param(
        [string]$State,
        [switch]$HeartbeatOnly
    )

    $status = @{
        state = $State
        watcherPid = $PID
        watcherStartedAt = Format-StatusTime $script:WatcherStartedAt
        updatedAt = (Get-Date).ToString("o")
        lastHeartbeatAt = (Get-Date).ToString("o")
        lastAppliedPort = $script:LastAppliedPort
        pendingPort = $script:PendingPort
        protonPortState = $(if ($script:LastPortStatus) { $script:LastPortStatus.State } else { $null })
        protonPortAgeSeconds = $(if ($script:LastPortStatus) { $script:LastPortStatus.AgeSeconds } else { $null })
        protonPortTimestamp = $(if ($script:LastPortStatus) { $script:LastPortStatus.LineTimestamp } else { $null })
        logWatchMode = $(if ($script:ProtonLogWatcher) { "events" } else { "polling" })
        connectionStatus = $script:ConnectionStatus
        activeTorrents = $script:ActiveTorrents
        bindAddress = $script:BindAddress
        lastPortReservation = $script:LastPortReservation
        bindFailedPort = $script:BindFailedPort
        bindRepairCount = $script:BindRepairCount
        lastBindRepairAt = Format-StatusTime $script:LastBindRepairAt
        winnatRestartCount = $script:WinnatRestartCount
        lastWinnatRestartAt = Format-StatusTime $script:LastWinnatRestartAt
        reconnectCount = $script:ReconnectCount
        lastReconnectAt = Format-StatusTime $script:LastReconnectAt
        dhtNodes = $script:DhtNodes
        dhtStallSince = Format-StatusTime $script:DhtStallSinceAt
        qbtRestartCount = $script:QbtRestartCount
        lastQbtRestartAt = Format-StatusTime $script:LastQbtRestartAt
        protonVpnLogPath = $script:Config.ProtonVpnLogPath
        logPath = $script:Config.LogPath
    }

    Write-SyncStatus -StatusPath $script:Config.StatusPath -Status $status

    if (-not $HeartbeatOnly) {
        $details = "state=$State watcherPid=$PID"
        if ($script:LastPortStatus -and $script:LastPortStatus.State) {
            $details += " protonPortState=$($script:LastPortStatus.State)"
        }
        if ($script:LastAppliedPort) {
            $details += " lastAppliedPort=$($script:LastAppliedPort)"
        }
        if ($script:ConnectionStatus) {
            $details += " connectionStatus=$($script:ConnectionStatus)"
        }
        Write-SyncLog -LogPath $script:Config.LogPath -Message "Watcher status updated: $details"
    }
}

function Write-SyncLogOnce {
    # Logs a message only when it differs from the last one stored in the named script variable.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Key,
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [string]$Level = "INFO"
    )

    if ((Get-Variable -Name $Key -Scope Script -ValueOnly) -ne $Message) {
        Write-SyncLog -LogPath $script:Config.LogPath -Level $Level -Message $Message
        Set-Variable -Name $Key -Scope Script -Value $Message
    }
}

function Request-LivenessCheck {
    param(
        [int]$InSeconds = 0
    )

    $at = (Get-Date).AddSeconds($InSeconds)
    if (-not $script:NextLivenessAt -or $at -lt $script:NextLivenessAt) {
        $script:NextLivenessAt = $at
    }
}

function Start-ProtonLogWatcher {
    $logPath = $script:Config.ProtonVpnLogPath
    $pollSeconds = $script:Config.PollIntervalSeconds
    try {
        $script:ProtonLogWatcher = Start-FileChangeWatcher -Path $logPath -SourceIdentifier $script:LogEventSource
    }
    catch {
        $script:ProtonLogWatcher = $null
        Write-SyncLogOnce -Key "LastLogWatchMessage" -Level "WARN" -Message "Cannot watch the Proton VPN log for changes ($($_.Exception.Message)); re-reading it every ${pollSeconds}s instead."
        return
    }

    if ($script:ProtonLogWatcher) {
        Write-SyncLogOnce -Key "LastLogWatchMessage" -Message "Watching '$logPath' for changes; also re-reading it every ${pollSeconds}s."
    }
    else {
        Write-SyncLogOnce -Key "LastLogWatchMessage" -Message "Proton VPN log folder for '$logPath' does not exist yet; re-reading every ${pollSeconds}s until it appears."
    }
}

function Stop-ProtonLogWatcher {
    Stop-FileChangeWatcher -Watcher $script:ProtonLogWatcher -SourceIdentifier $script:LogEventSource
    $script:ProtonLogWatcher = $null
}

function Start-NetChangeWatcher {
    # Windows raises NetworkAddressChanged as soon as an adapter or address appears or goes away, which is how the
    # watcher sees Proton recreate its adapter seconds before Proton's log is flushed.
    try {
        Register-ObjectEvent -InputObject ([System.Net.NetworkInformation.NetworkChange]) -EventName NetworkAddressChanged -SourceIdentifier $script:NetChangeSource | Out-Null
        $script:NetChangeRegistered = $true
    }
    catch {
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Cannot watch for network changes ($($_.Exception.Message)); reconnect captures start only when Proton's port changes."
    }
}

function Stop-NetChangeWatcher {
    if ($script:NetChangeRegistered) {
        Unregister-Event -SourceIdentifier $script:NetChangeSource -ErrorAction SilentlyContinue
        Get-Event -SourceIdentifier $script:NetChangeSource -ErrorAction SilentlyContinue | Remove-Event -ErrorAction SilentlyContinue
        $script:NetChangeRegistered = $false
    }
}

function Update-AdapterState {
    $state = Get-ProtonAdapterState -Alias $script:AdapterAlias
    if ($state.IPv4) {
        $script:LastTunnelAddress = $state.IPv4
    }
    $previous = $script:AdapterState
    $script:AdapterState = $state
    if (-not $previous -or $previous.Signature -eq $state.Signature) {
        return
    }

    Write-SyncLog -LogPath $script:Config.LogPath -Message "The $($script:AdapterAlias) adapter changed: $($previous.Signature) -> $($state.Signature)."
    Request-LivenessCheck -InSeconds 2
    Update-FirewallLockState
    if ($script:ReconnectDiag) {
        # Proton takes the adapter down and up again; keep capturing until it has been stable for 3 minutes.
        $limit = $script:ReconnectDiag.StartedAt.AddMinutes(10)
        $until = (Get-Date).AddSeconds(180)
        $script:ReconnectDiag.EndAt = $(if ($until -lt $limit) { $until } else { $limit })
        Write-DiagNote -Folder $script:ReconnectDiag.Folder -Message "adapter changed again: $($state.Signature)"
    }
    elseif ($script:Config.DiagEnabled -and $script:Config.DiagReconnectCapture) {
        Start-ReconnectDiag -Trigger "the $($script:AdapterAlias) adapter changed from '$($previous.Signature)' to '$($state.Signature)'"
    }
}

function Update-FirewallLockState {
    # Logs what firewall-lock.ps1 set up, and warns when the VPN adapter has an address the lock would block: the
    # lock fails closed, so qBittorrent is cut off until firewall-lock.ps1 runs again.
    try {
        $lock = Get-QbtFirewallLockState
    }
    catch {
        Write-SyncLogOnce -Key "LastFirewallLockMessage" -Level "WARN" -Message "Cannot read the qBittorrent firewall lock rules: $($_.Exception.Message)"
        return
    }
    if (-not $lock) {
        Write-SyncLogOnce -Key "LastFirewallLockMessage" -Message "No qBittorrent firewall lock rules; firewall-lock.ps1 has not been run."
        return
    }
    $allowed = @($lock.AllowedAddresses) -join ", "
    if (@($lock.UnallowedAddresses).Count) {
        Write-SyncLogOnce -Key "LastFirewallLockMessage" -Level "WARN" -Message "The $($lock.InterfaceAlias) adapter now has $(@($lock.UnallowedAddresses) -join ', '), which the qBittorrent firewall lock does not allow (it allows $allowed), so qBittorrent cannot use it. Run firewall-lock.ps1 again as administrator."
    }
    elseif ($lock.Disabled) {
        Write-SyncLogOnce -Key "LastFirewallLockMessage" -Level "WARN" -Message "$($lock.Disabled) of the $($lock.Rules) qBittorrent firewall lock rules are disabled, so the lock is incomplete."
    }
    else {
        Write-SyncLogOnce -Key "LastFirewallLockMessage" -Message "qBittorrent firewall lock: $($lock.Rules) rules limit qBittorrent to $allowed on $($lock.InterfaceAlias)."
    }
}

function Start-ReconnectDiag {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Trigger,
        [int[]]$Ports = @()
    )

    try {
        $folder = New-DiagIncident -Config $script:Config -Kind "reconnect"
        Write-DiagNote -Folder $folder -Message "started because $Trigger"

        # Tunnel UDP (DHT and uTP on any port) plus qBittorrent's ports, at the network adapters only: one record
        # per packet keeps 3 minutes of a busy session to a few hundred MB.
        $filters = @(@{ Protocol = "UDP"; IP = $script:LastTunnelAddress })
        $capturePorts = @(@($Ports) + @($script:LastAppliedPort) | Where-Object { $_ } | ForEach-Object { [int]$_ } | Select-Object -Unique)
        foreach ($port in $capturePorts) {
            $filters += @{ Port = $port }
        }
        $capture = Start-DiagPacketCapture -Config $script:Config -Folder $folder -Name "reconnect" -Filters $filters -Components "nics" -FileSizeMB 512
        if (-not $capture.Started) {
            Write-DiagNote -Folder $folder -Message "no packet capture: $($capture.Message)"
        }

        $now = Get-Date
        $script:ReconnectDiag = @{
            Folder = $folder
            Capture = $capture
            StartedAt = $now
            EndAt = $now.AddSeconds(180)
            NextSampleAt = $now
            LastSample = $null
        }
        Save-DiagSnapshot -Folder $folder -Name "1-start" -Config $script:Config -Session $script:QbtSession -AdapterAlias $script:AdapterAlias -Extra @{
            trigger = $Trigger
            lastAppliedPort = $script:LastAppliedPort
            protonPort = $(if ($script:LastPortStatus) { "$($script:LastPortStatus.State):$($script:LastPortStatus.Port)" } else { $null })
            connectionStatus = $script:ConnectionStatus
            dhtNodes = $script:DhtNodes
        }
        Write-SyncLog -LogPath $script:Config.LogPath -Message "Capturing qBittorrent and the $($script:AdapterAlias) adapter for 3 minutes because $Trigger. Folder: $folder"
    }
    catch {
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Could not start the reconnect capture: $($_.Exception.Message)"
    }
}

function Update-ReconnectDiag {
    $diag = $script:ReconnectDiag
    if (-not $diag) {
        return
    }
    $now = Get-Date
    if ($now -ge $diag.NextSampleAt) {
        $diag.LastSample = Add-DiagTimelineSample -Folder $diag.Folder -Config $script:Config -Session (Get-QbtSession) -AdapterState $script:AdapterState -ProtonPortStatus $script:LastPortStatus
        $diag.NextSampleAt = $now.AddSeconds(5)
    }
    if ($now -ge $diag.EndAt) {
        Complete-ReconnectDiag
    }
}

function Complete-ReconnectDiag {
    # Ends the reconnect capture. When qBittorrent's DHT recovered, the packet capture is deleted to save space;
    # the timeline, snapshots and logs are kept either way. -Keep keeps the packet capture regardless.
    param([switch]$Keep)

    $diag = $script:ReconnectDiag
    if (-not $diag) {
        return
    }
    $script:ReconnectDiag = $null
    try {
        $stopped = Stop-DiagPacketCapture -Config $script:Config -Capture $diag.Capture
        if ($stopped) {
            Write-DiagNote -Folder $diag.Folder -Message $stopped
        }
        Save-DiagSnapshot -Folder $diag.Folder -Name "2-end" -Config $script:Config -Session $script:QbtSession -AdapterAlias $script:AdapterAlias
        Copy-DiagLogs -Folder $diag.Folder -Config $script:Config

        $nodes = $(if ($diag.LastSample) { $diag.LastSample.dht_nodes -as [int] } else { $null })
        if ($nodes -gt 0 -and -not $Keep) {
            Get-ChildItem -LiteralPath $diag.Folder -File | Where-Object { $_.Extension -in @(".etl", ".pcapng") } | Remove-Item -Force -ErrorAction SilentlyContinue
            $verdict = "qBittorrent recovered ($nodes DHT nodes); packet capture deleted."
        }
        else {
            $verdict = "qBittorrent did not recover (DHT nodes: $nodes); everything kept."
        }
        Write-DiagNote -Folder $diag.Folder -Message $verdict
        Write-SyncLog -LogPath $script:Config.LogPath -Message "Reconnect capture finished: $verdict Folder: $($diag.Folder)"
    }
    catch {
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Finishing the reconnect capture failed: $($_.Exception.Message)"
    }
}

function Get-QbtSession {
    if ($script:QbtSession) {
        return $script:QbtSession
    }

    try {
        $script:QbtSession = Connect-Qbt `
            -QbtUrl $script:Config.QbtUrl `
            -QbtUser $script:Config.QbtUser `
            -QbtPass $script:Config.QbtPass
        $script:LastLoggedQbtError = $null
        # A new session usually means qBittorrent (re)started, and a restart can fail to bind a reserved
        # port again. Check its listener soon instead of waiting for the next poll. Its DHT starts over too.
        $script:DhtStallSinceAt = $null
        Request-LivenessCheck -InSeconds 3
        return $script:QbtSession
    }
    catch {
        if ($script:LastLoggedQbtError -ne $_.Exception.Message) {
            Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "qBittorrent connection failed: $($_.Exception.Message)"
            $script:LastLoggedQbtError = $_.Exception.Message
        }
        return $null
    }
}

function Invoke-BindPort {
    # Runs the detect/release/bind/verify cycle and records the outcome for status reporting.
    param(
        [Parameter(Mandatory = $true)]
        $Session,
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [Parameter(Mandatory = $true)]
        [string]$Reason,
        $Preferences
    )

    $result = Invoke-QbtPortBind -Config $script:Config -Session $Session -Port $Port -Reason $Reason -Preferences $Preferences

    $script:BindAddress = $result.BindAddress
    $script:ConnectionStatus = $result.ConnectionStatus
    if ($result.WinnatRestarts -gt 0) {
        $script:WinnatRestartCount += $result.WinnatRestarts
        $script:LastWinnatRestartAt = Get-Date
    }
    if ($result.Collision -and $result.Collision.Blocked) {
        $script:LastPortReservation = "port ${Port}: $($result.Collision.Reasons -join '; ')"
    }

    if ($result.Success) {
        $script:BindFailedPort = $null
        $script:BindFailedAt = $null
        $script:DisconnectedSinceAt = $null
    }
    else {
        $script:BindFailedPort = "$Port"
        $script:BindFailedAt = Get-Date
    }
    return $result
}

function Invoke-ApplyPort {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Port
    )

    if ($script:LastAppliedPort -eq $Port) {
        $script:PendingPort = $null
        return
    }

    $session = Get-QbtSession
    if (-not $session) {
        $script:PendingPort = $Port
        Update-WatcherStatus -State "degraded" -HeartbeatOnly
        return
    }

    try {
        $prefs = Get-QbtPreferences -QbtUrl $script:Config.QbtUrl -Session $session
        if ([int]$prefs.listen_port -eq [int]$Port) {
            # Already set, e.g. after a watcher restart. Leave the listener alone; the liveness check repairs
            # it if qBittorrent is not actually listening.
            if ($script:Config.QbtDisableUpnp -and ($prefs.PSObject.Properties.Name -contains "upnp") -and $prefs.upnp) {
                Send-QbtPreferences -QbtUrl $script:Config.QbtUrl -Session $session -Preferences @{ upnp = $false }
            }
            $script:LastAppliedPort = $Port
            $script:PendingPort = $null
            Write-SyncLog -LogPath $script:Config.LogPath -Message "qBittorrent already uses listen_port=$Port."
            Request-LivenessCheck
            Update-WatcherStatus -State "running" -HeartbeatOnly
            return
        }

        $result = Invoke-BindPort -Session $session -Port ([int]$Port) -Reason "Proton forwarded port changed" -Preferences $prefs
        $script:LastAppliedPort = $Port
        $script:PendingPort = $null
        Write-SyncLog -LogPath $script:Config.LogPath -Message "Applied listen_port=$Port to qBittorrent."
        Update-WatcherStatus -State $(if ($result.Success) { "running" } else { "port-blocked" }) -HeartbeatOnly
    }
    catch {
        $script:PendingPort = $Port
        $script:QbtSession = $null
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Failed to apply listen_port=${Port}: $($_.Exception.Message)"
        Update-WatcherStatus -State "degraded" -HeartbeatOnly
    }
}

function Invoke-BindRepair {
    # qBittorrent has no listener on the port it was given. The usual cause is a Windows port reservation
    # that made its bind fail, at a port change or when qBittorrent restarted.
    $port = $script:LastAppliedPort
    $skip = $null
    if (-not $script:LastPortStatus -or $script:LastPortStatus.State -ne "active" -or $script:LastPortStatus.Port -ne $port) {
        $skip = "qBittorrent is disconnected, but Proton has no active forwarded port matching $port; waiting for Proton before rebinding."
    }
    elseif ($script:BindFailedPort -eq $port -and $script:BindFailedAt -and
        ((Get-Date) - $script:BindFailedAt).TotalSeconds -lt $script:Config.BindRetryCooldownSeconds) {
        $skip = "qBittorrent is still disconnected on port $port; retrying after the $($script:Config.BindRetryCooldownSeconds)s cooldown."
    }
    if ($skip) {
        Write-SyncLogOnce -Key "LastSkippedRepairMessage" -Message $skip
        return
    }
    $script:LastSkippedRepairMessage = $null

    $session = Get-QbtSession
    if (-not $session) {
        return
    }

    Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "qBittorrent is disconnected on listen_port=$port; checking for a Windows port reservation and rebinding."
    $script:BindRepairCount++
    $script:LastBindRepairAt = Get-Date
    try {
        $result = Invoke-BindPort -Session $session -Port ([int]$port) -Reason "qBittorrent disconnected"
        Update-WatcherStatus -State $(if ($result.Success) { "running" } else { "port-blocked" }) -HeartbeatOnly
    }
    catch {
        $script:QbtSession = $null
        $script:BindFailedPort = "$port"
        $script:BindFailedAt = Get-Date
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Rebinding listen_port=$port failed: $($_.Exception.Message)"
    }
}

function Update-ProtonPortStatus {
    $script:LastPortStatus = Get-ProtonForwardPortStatus `
        -LogPath $script:Config.ProtonVpnLogPath `
        -StaleSeconds $script:Config.ProtonPortStaleSeconds

    if ($script:LastPortStatus.State -eq "active") {
        $script:StalePortSinceAt = $null
        $port = $script:LastPortStatus.Port
        if ($script:PendingPort -ne $port -and $script:LastAppliedPort -ne $port) {
            # A new forwarded port means Proton reconnected. The adapter change usually started a capture
            # already; if it was missed, start one before qBittorrent rebinds.
            if ($script:LastAppliedPort -and -not $script:ReconnectDiag -and $script:Config.DiagEnabled -and $script:Config.DiagReconnectCapture) {
                Start-ReconnectDiag -Trigger "Proton's forwarded port changed from $($script:LastAppliedPort) to $port" -Ports @([int]$port)
            }
            Invoke-ApplyPort -Port $port
            if ($script:PendingPort) {
                $script:LastRetryAt = Get-Date
            }
        }
        return
    }

    # Only treat a stale port as a death signal once we've actually applied a port before;
    # missing-log / no-port at startup is the normal "waiting" state, not a failure.
    if ($script:LastPortStatus.State -eq "stale-port" -and $script:LastAppliedPort) {
        if (-not $script:StalePortSinceAt) {
            $script:StalePortSinceAt = Get-Date
        }
    }
    else {
        $script:StalePortSinceAt = $null
    }

    Write-SyncLogOnce -Key "LastLoggedPortMessage" -Message $script:LastPortStatus.Message
}

function Update-QbtLiveness {
    # Track qBittorrent's own view of inbound reachability. Only meaningful once we've pushed a port.
    if (-not $script:LastAppliedPort) {
        $script:FirewalledSinceAt = $null
        $script:DisconnectedSinceAt = $null
        return
    }

    $session = Get-QbtSession
    if (-not $session) {
        return
    }

    try {
        $info = Get-QbtTransferInfo -QbtUrl $script:Config.QbtUrl -Session $session
        $script:ConnectionStatus = $info.connection_status
        $script:DhtNodes = $(if ($info.PSObject.Properties.Name -contains "dht_nodes") { [int]$info.dht_nodes } else { $null })
        # The torrent count only matters for the firewalled check, so skip that request otherwise.
        $script:ActiveTorrents = $null
        if ($script:ConnectionStatus -eq "firewalled") {
            $script:ActiveTorrents = Get-QbtActiveTorrentCount -QbtUrl $script:Config.QbtUrl -Session $session
        }
        $script:LastLoggedQbtError = $null
    }
    catch {
        $script:QbtSession = $null
        if ($script:LastLoggedQbtError -ne $_.Exception.Message) {
            Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "qBittorrent liveness check failed: $($_.Exception.Message)"
            $script:LastLoggedQbtError = $_.Exception.Message
        }
        return
    }

    # Only count "firewalled" when qBittorrent is actually trying to use the port (active torrents
    # present); idle/pre-download firewalled readings are a known false positive.
    if ($script:ConnectionStatus -eq "firewalled" -and $script:ActiveTorrents -ge 1) {
        if (-not $script:FirewalledSinceAt) {
            $script:FirewalledSinceAt = Get-Date
        }
    }
    else {
        $script:FirewalledSinceAt = $null
    }

    # "disconnected" means qBittorrent has no listener at all, e.g. after its bind was refused.
    if ($script:ConnectionStatus -eq "disconnected") {
        # Confirm for a few seconds first: qBittorrent reports disconnected briefly while it starts or rebinds.
        $confirmSeconds = 5
        if (-not $script:DisconnectedSinceAt) {
            $script:DisconnectedSinceAt = Get-Date
        }
        $elapsed = ((Get-Date) - $script:DisconnectedSinceAt).TotalSeconds
        if ($elapsed -ge $confirmSeconds) {
            Invoke-BindRepair
        }
        else {
            Request-LivenessCheck -InSeconds ([int][math]::Ceiling($confirmSeconds - $elapsed))
        }
    }
    else {
        $script:DisconnectedSinceAt = $null
    }

    try {
        Update-QbtStall -Session $session
    }
    catch {
        $script:QbtSession = $null
        Write-SyncLogOnce -Key "LastStallMessage" -Level "WARN" -Message "qBittorrent stall check failed: $($_.Exception.Message)"
    }
}

function Update-QbtStall {
    # qBittorrent can wedge after Proton recreates the VPN adapter it is bound to: it still listens, but its DHT
    # stays at 0 nodes, it opens no peer connections and stays firewalled, and even its own shutdown hangs.
    # Changing the port or toggling DHT does not help; only restarting qBittorrent does. A healthy qBittorrent
    # finds DHT nodes within seconds, so a long run of 0 nodes while the tunnel can reach DHT marks the wedge.
    param(
        [Parameter(Mandatory = $true)]
        $Session
    )

    if ($null -eq $script:DhtNodes -or $script:DhtNodes -gt 0) {
        if ($script:DhtNodes -gt 0 -and $script:QbtRestartsWithoutRecovery -gt 0) {
            Write-SyncLog -LogPath $script:Config.LogPath -Message "qBittorrent's DHT is working again ($($script:DhtNodes) nodes)."
            $script:QbtRestartsWithoutRecovery = 0
        }
        $script:DhtStallSinceAt = $null
        $script:DhtProbeFailed = $false
        $script:LastStallMessage = $null
        return
    }

    # A missing listener is the bind repair's job, and without an active Proton port the tunnel is the problem.
    $portActive = $script:LastPortStatus -and $script:LastPortStatus.State -eq "active" -and
        "$($script:LastPortStatus.Port)" -eq "$($script:LastAppliedPort)"
    if ($script:ConnectionStatus -notin @("connected", "firewalled") -or -not $portActive) {
        $script:DhtStallSinceAt = $null
        $script:DhtProbeFailed = $false
        return
    }

    if (-not $script:DhtStallSinceAt) {
        $prefs = Get-QbtPreferences -QbtUrl $script:Config.QbtUrl -Session $Session
        if (($prefs.PSObject.Properties.Name -contains "dht") -and -not $prefs.dht) {
            # 0 nodes is expected with DHT turned off.
            return
        }
        $script:DhtStallSinceAt = Get-Date
        return
    }

    $stalledSeconds = [math]::Round(((Get-Date) - $script:DhtStallSinceAt).TotalSeconds)
    if ($stalledSeconds -lt $script:Config.QbtStallGraceSeconds) {
        return
    }

    $summary = "qBittorrent has had 0 DHT nodes for ${stalledSeconds}s while Proton's port $($script:LastAppliedPort) is active"
    # Logged once per stall, so it must not change from one check to the next.
    $stableSummary = "qBittorrent has had 0 DHT nodes since $($script:DhtStallSinceAt.ToString('HH:mm:ss')) while Proton's port $($script:LastAppliedPort) is active"
    if (-not $script:Config.QbtAutoRestart) {
        Write-SyncLogOnce -Key "LastStallMessage" -Level "WARN" -Message "$stableSummary. Restart qBittorrent to recover (QBT_AUTO_RESTART is off)."
        return
    }
    if ($script:QbtRestartsWithoutRecovery -ge 2) {
        Write-SyncLogOnce -Key "LastStallMessage" -Level "ERROR" -Message "$stableSummary, and $($script:QbtRestartsWithoutRecovery) restarts in a row did not bring DHT back; not restarting it again until DHT recovers. Check qBittorrent's firewall rules and Proton's split tunneling."
        return
    }
    if ($script:LastQbtRestartAt -and ((Get-Date) - $script:LastQbtRestartAt).TotalSeconds -lt $script:Config.QbtRestartCooldownSeconds) {
        Write-SyncLogOnce -Key "LastStallMessage" -Level "WARN" -Message "$stableSummary; waiting out the $($script:Config.QbtRestartCooldownSeconds)s restart cooldown."
        return
    }

    # Control: can the tunnel itself reach DHT? If not, qBittorrent is not the problem.
    $prefs = Get-QbtPreferences -QbtUrl $script:Config.QbtUrl -Session $Session
    $bindAddress = Resolve-QbtBindAddress -Config $script:Config -Preferences $prefs
    if (-not $bindAddress -or $bindAddress -eq "0.0.0.0") {
        $interfaceBound = ($prefs.PSObject.Properties.Name -contains "current_network_interface") -and
            "$($prefs.current_network_interface)".Trim()
        if ($interfaceBound) {
            # Never check from the default route: qBittorrent only uses its adapter, and the default route
            # bypasses the VPN.
            Write-SyncLogOnce -Key "LastStallMessage" -Level "WARN" -Message "$stableSummary, but the address of qBittorrent's network interface is unknown, so the tunnel cannot be checked and qBittorrent is not restarted."
            return
        }
        # qBittorrent uses any interface, so the default route is what it uses too.
        $bindAddress = $null
    }
    $bootstrap = $(if ($prefs.PSObject.Properties.Name -contains "dht_bootstrap_nodes") { [string]$prefs.dht_bootstrap_nodes } else { "" })
    $probe = Test-DhtReachable -BindAddress $bindAddress -Nodes (ConvertFrom-DhtBootstrapNodes -Value $bootstrap)
    if (-not $probe.Reachable) {
        $script:DhtProbeFailed = $true
        $detail = $(if ($probe.Error) { " ($($probe.Error))" } else { "" })
        Write-SyncLogOnce -Key "LastStallMessage" -Level "WARN" -Message "$stableSummary, but no DHT bootstrap node answered the watcher from $(if ($bindAddress) { $bindAddress } else { 'the default route' }) either$detail. Treating it as a network problem, so qBittorrent is not restarted."
        return
    }
    $script:DhtProbeFailed = $false
    $probeSource = $(if ($bindAddress) { $bindAddress } else { 'the default route' })

    $diagFolder = $null
    if ($script:Config.DiagEnabled) {
        # One packet capture at a time: finish a reconnect capture first and keep it, since qBittorrent did not recover.
        if ($script:ReconnectDiag) {
            Complete-ReconnectDiag -Keep
        }
        try {
            $diagFolder = Invoke-StallDiagnostics -Config $script:Config -Session $Session -ListenPort ([int]$prefs.listen_port) -AdapterAlias $script:AdapterAlias -Extra @{
                reason = $summary
                dhtStallSince = Format-StatusTime $script:DhtStallSinceAt
                lastAppliedPort = $script:LastAppliedPort
                protonPort = $(if ($script:LastPortStatus) { "$($script:LastPortStatus.State):$($script:LastPortStatus.Port)" } else { $null })
                dhtProbe = "bootstrap nodes answered from $probeSource"
                adapter = $(if ($script:AdapterState) { $script:AdapterState.Signature } else { $null })
            }
            Write-SyncLog -LogPath $script:Config.LogPath -Message "Saved diagnostics for the stalled qBittorrent to $diagFolder."
        }
        catch {
            Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Capturing diagnostics for the stalled qBittorrent failed: $($_.Exception.Message)"
        }

        # The capture restarted DHT. If that alone brought it back, a restart is not needed.
        try {
            $after = Get-QbtTransferInfo -QbtUrl $script:Config.QbtUrl -Session $Session
            if ([int]$after.dht_nodes -gt 0) {
                Write-SyncLog -LogPath $script:Config.LogPath -Message "qBittorrent's DHT came back after DHT was restarted ($($after.dht_nodes) nodes); not restarting qBittorrent."
                if ($diagFolder) {
                    Write-DiagNote -Folder $diagFolder -Message "DHT recovered after the DHT restart ($($after.dht_nodes) nodes); qBittorrent was not restarted."
                }
                $script:DhtStallSinceAt = $null
                $script:LastStallMessage = $null
                return
            }
        }
        catch {
            # Fall through to the restart.
        }
    }

    Invoke-QbtRestart -Session $Session -DiagFolder $diagFolder -Reason "$summary, yet DHT bootstrap nodes answer the watcher from $probeSource"
}

function Invoke-QbtRestart {
    param(
        $Session,
        [Parameter(Mandatory = $true)]
        [string]$Reason,
        # Where to save a dump if qBittorrent's shutdown hangs.
        [string]$DiagFolder
    )

    Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Restarting qBittorrent: $Reason."
    $script:QbtRestartCount++
    $script:QbtRestartsWithoutRecovery++
    $script:LastQbtRestartAt = Get-Date
    $script:DhtStallSinceAt = $null
    $script:FirewalledSinceAt = $null
    $script:LastStallMessage = $null
    Update-WatcherStatus -State "restarting-qbittorrent" -HeartbeatOnly

    $beforeForceClose = $null
    $script:HangDiagFolder = $DiagFolder
    if ($DiagFolder -and $script:Config.DiagDump) {
        $beforeForceClose = {
            param($Processes)
            Save-DiagSnapshot -Folder $script:HangDiagFolder -Name "3-shutdown-hung" -Config $script:Config -AdapterAlias $script:AdapterAlias
            $bytes = Save-ProcessDump -ProcessId (@($Processes)[0].Id) -Path (Join-Path $script:HangDiagFolder "qbittorrent-shutdown-hung.dmp")
            Write-DiagNote -Folder $script:HangDiagFolder -Message "qBittorrent's shutdown hung; dumped it ($([math]::Round($bytes / 1MB)) MB) before force-closing it."
        }
    }

    $result = Restart-Qbittorrent -Config $script:Config -Session $Session -BeforeForceClose $beforeForceClose
    $script:QbtSession = $result.Session
    if ($DiagFolder) {
        Write-DiagNote -Folder $DiagFolder -Message $(if ($result.Success) { "qBittorrent restarted via $($result.LaunchMethod); force-closed: $($result.Forced)." } else { "restart failed: $($result.Message)" })
    }
    if ($result.Success) {
        Write-SyncLog -LogPath $script:Config.LogPath -Message "qBittorrent restarted (started via $($result.LaunchMethod)$(if ($result.Forced) { ', after force-closing the hung process' }))."
    }
    else {
        Write-SyncLog -LogPath $script:Config.LogPath -Level "ERROR" -Message "Restarting qBittorrent failed: $($result.Message)"
    }
    Request-LivenessCheck -InSeconds 5
    Update-WatcherStatus -State $(if ($result.Success) { "running" } else { "degraded" }) -HeartbeatOnly
}

function Get-ReconnectReason {
    $grace = $script:Config.FirewallGraceSeconds

    # While qBittorrent's DHT is stalled and the tunnel has not been shown to be at fault, being firewalled is a
    # symptom of a wedged qBittorrent; Update-QbtStall restarts qBittorrent instead. A Proton reconnect would only
    # change the port and recreate the adapter, which is what wedges qBittorrent in the first place.
    $qbtStalled = $script:DhtStallSinceAt -and -not $script:DhtProbeFailed -and $script:Config.QbtAutoRestart -and
        $script:QbtRestartsWithoutRecovery -lt 2
    if (-not $qbtStalled -and $script:FirewalledSinceAt -and ((Get-Date) - $script:FirewalledSinceAt).TotalSeconds -ge $grace) {
        return "qBittorrent has been firewalled for $([math]::Round(((Get-Date) - $script:FirewalledSinceAt).TotalSeconds))s with $($script:ActiveTorrents) active torrent(s)"
    }

    if ($script:StalePortSinceAt -and ((Get-Date) - $script:StalePortSinceAt).TotalSeconds -ge $grace) {
        return "Proton forwarded port has been stale for $([math]::Round(((Get-Date) - $script:StalePortSinceAt).TotalSeconds))s"
    }

    return $null
}

function Invoke-Reconnect {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Reason
    )

    Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Triggering Proton reconnect ($Reason)."
    Restart-ProtonConnection `
        -ServiceNames $script:Config.ProtonServiceNames `
        -ProtonAppPath $script:Config.ProtonAppPath `
        -LogPath $script:Config.LogPath | Out-Null

    $script:ReconnectCount++
    $script:LastReconnectAt = Get-Date
    # Reset the failure timers; give Proton time to reconnect and the log watcher time to pick up
    # the fresh port. If it's still dead after the cooldown, we'll trigger again.
    $script:FirewalledSinceAt = $null
    $script:StalePortSinceAt = $null
    Update-WatcherStatus -State "reconnecting" -HeartbeatOnly
}

try {
    $script:Config = Get-SyncConfig -ScriptRoot $PSScriptRoot
    $script:WatcherStartedAt = Get-Date

    Write-SyncLog -LogPath $script:Config.LogPath -Message "Watcher starting. AutoReconnect=$($script:Config.AutoReconnect) WinnatAutoRestart=$($script:Config.WinnatAutoRestart) QbtAutoRestart=$($script:Config.QbtAutoRestart)."
    if (($script:Config.AutoReconnect -or $script:Config.WinnatAutoRestart) -and -not (Test-IsElevated)) {
        Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "This process is not elevated, so Proton service restarts and winnat restarts will be skipped. Re-run install-task.ps1 so the task runs with highest privileges."
    }
    Update-WatcherStatus -State "starting"
    Update-FirewallLockState

    if (Clear-StaleDiagCapture -Config $script:Config) {
        Write-SyncLog -LogPath $script:Config.LogPath -Message "Stopped a packet capture left running by an earlier watcher."
    }
    if ($script:Config.DiagEnabled) {
        if (-not (Test-IsElevated)) {
            Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Not elevated, so diagnostics are saved without packet captures."
        }
        else {
            try {
                $captureProblem = Test-DiagPacketCapture -Config $script:Config
                if ($captureProblem) {
                    Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Packet capture self-test failed ($captureProblem); diagnostics are saved without packet captures."
                }
                else {
                    Write-SyncLog -LogPath $script:Config.LogPath -Message "Diagnostics are on; packet capture self-test passed. Captures go to $($script:Config.DiagDir)."
                }
            }
            catch {
                Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Packet capture self-test failed: $($_.Exception.Message)"
            }
        }
        if ($script:Config.DiagQbtUrl) {
            try {
                $diagInfo = Get-DiagQbtTransferInfo -Url $script:Config.DiagQbtUrl
                Write-SyncLog -LogPath $script:Config.LogPath -Message "Diagnostic qBittorrent at $($script:Config.DiagQbtUrl) is $($diagInfo.connection_status) with $($diagInfo.dht_nodes) DHT nodes; it is recorded next to the main one and never restarted."
            }
            catch {
                Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Diagnostic qBittorrent at $($script:Config.DiagQbtUrl) is not answering: $($_.Exception.Message)"
            }
        }
    }
    Start-NetChangeWatcher
    $script:AdapterState = Get-ProtonAdapterState -Alias $script:AdapterAlias
    if ($script:AdapterState.IPv4) {
        $script:LastTunnelAddress = $script:AdapterState.IPv4
    }

    $script:LastRetryAt = (Get-Date).AddSeconds(-$QbtRetryDelaySeconds)
    $script:NextLivenessAt = Get-Date
    $nextLogReadAt = Get-Date
    $nextHeartbeatAt = Get-Date

    while ($true) {
        # A transient failure in one pass (Proton rotating its log mid-read, a locked status file,
        # etc.) must not end the watcher: Task Scheduler does not restart a task whose script exits
        # with an error, so it would stay down until the next logon. Log it and retry shortly.
        try {
            if (-not $script:ProtonLogWatcher) {
                Start-ProtonLogWatcher
            }

            # Sleep until the next scheduled job, waking early when Windows reports a Proton log write or a
            # network address change.
            $dueTimes = @($nextLogReadAt, $script:NextLivenessAt, $nextHeartbeatAt)
            if ($script:PendingPort) {
                $dueTimes += $script:LastRetryAt.AddSeconds($QbtRetryDelaySeconds)
            }
            if ($script:ReconnectDiag) {
                $dueTimes += @($script:ReconnectDiag.NextSampleAt, $script:ReconnectDiag.EndAt)
            }
            $nextDueAt = $dueTimes | Sort-Object | Select-Object -First 1
            $waitSeconds = ($nextDueAt - (Get-Date)).TotalSeconds

            $sources = @()
            if ($script:ProtonLogWatcher) {
                $sources += $script:LogEventSource
            }
            if ($script:NetChangeRegistered) {
                $sources += $script:NetChangeSource
            }
            $received = @()
            if ($sources.Count) {
                $received = @(Wait-SyncEvent -Sources $sources -TimeoutSeconds $waitSeconds)
            }
            elseif ($waitSeconds -gt 0) {
                Start-Sleep -Milliseconds ([int][math]::Ceiling($waitSeconds * 1000))
            }
            $logChanged = @($received | Where-Object { $_ -like "$($script:LogEventSource).*" }).Count -gt 0
            if ($received -contains $script:NetChangeSource) {
                Update-AdapterState
            }

            if ($logChanged -or (Get-Date) -ge $nextLogReadAt) {
                Update-ProtonPortStatus
                $nextLogReadAt = (Get-Date).AddSeconds($script:Config.PollIntervalSeconds)
            }

            if ($script:PendingPort -and ((Get-Date) - $script:LastRetryAt).TotalSeconds -ge $QbtRetryDelaySeconds) {
                Invoke-ApplyPort -Port $script:PendingPort
                $script:LastRetryAt = Get-Date
            }

            if ((Get-Date) -ge $script:NextLivenessAt) {
                $script:NextLivenessAt = (Get-Date).AddSeconds($script:Config.QbtPollIntervalSeconds)
                Update-QbtLiveness
            }

            if ($script:ReconnectDiag) {
                Update-ReconnectDiag
            }

            if ($script:Config.AutoReconnect) {
                $reason = Get-ReconnectReason
                if ($reason) {
                    $cooldownElapsed = (-not $script:LastReconnectAt) -or (((Get-Date) - $script:LastReconnectAt).TotalSeconds -ge $script:Config.ReconnectCooldownSeconds)
                    if ($cooldownElapsed) {
                        Invoke-Reconnect -Reason $reason
                    }
                }
            }

            if ((Get-Date) -ge $nextHeartbeatAt) {
                $heartbeatState = if ($script:PendingPort) { "degraded" } elseif ($script:BindFailedPort) { "port-blocked" } elseif ($script:LastPortStatus -and $script:LastPortStatus.State -eq "active") { "running" } else { "waiting-for-proton-port" }
                Update-WatcherStatus -State $heartbeatState -HeartbeatOnly
                $nextHeartbeatAt = (Get-Date).AddSeconds($script:Config.HeartbeatIntervalSeconds)
            }

            $script:LastLoggedLoopError = $null
        }
        catch {
            $loopError = $_.Exception.Message
            if ($script:LastLoggedLoopError -ne $loopError) {
                try {
                    Write-SyncLog -LogPath $script:Config.LogPath -Level "WARN" -Message "Watcher pass failed; retrying shortly: $loopError"
                }
                catch {
                    # Logging itself failed (for example, the log file is locked); keep going.
                }
                $script:LastLoggedLoopError = $loopError
            }
            # The failed pass may have skipped its sleep; back off so a persistent error cannot spin.
            Start-Sleep -Seconds 5
        }
    }
}
catch {
    $logPath = $null
    $statusPath = $null
    if ($script:Config -and $script:Config.PSObject.Properties.Name -contains "LogPath") {
        $logPath = $script:Config.LogPath
    }
    if ($script:Config -and $script:Config.PSObject.Properties.Name -contains "StatusPath") {
        $statusPath = $script:Config.StatusPath
    }

    Write-SyncLog -LogPath $logPath -Level "ERROR" -Message "Watcher terminated: $($_.Exception.Message)"
    if ($statusPath) {
        Write-SyncStatus -StatusPath $statusPath -Status @{
            state = "terminated"
            watcherPid = $PID
            watcherStartedAt = Format-StatusTime $script:WatcherStartedAt
            updatedAt = (Get-Date).ToString("o")
            lastHeartbeatAt = (Get-Date).ToString("o")
            lastAppliedPort = $script:LastAppliedPort
            pendingPort = $script:PendingPort
            protonPortState = $(if ($script:LastPortStatus) { $script:LastPortStatus.State } else { $null })
            connectionStatus = $script:ConnectionStatus
            reconnectCount = $script:ReconnectCount
            winnatRestartCount = $script:WinnatRestartCount
            protonVpnLogPath = $(if ($script:Config) { $script:Config.ProtonVpnLogPath } else { $null })
            logPath = $logPath
            error = $_.Exception.Message
        }
    }
    exit 1
}
finally {
    Stop-ProtonLogWatcher
    Stop-NetChangeWatcher
    if ($script:ReconnectDiag) {
        Complete-ReconnectDiag -Keep
    }
}
