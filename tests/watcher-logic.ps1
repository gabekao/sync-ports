# Offline tests for config parsing, port-reservation detection, the winnat bind/verify cycle and Proton
# log change events. Mocks netsh, sockets, winnat and the qBittorrent Web API; only writes to a temp folder.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $repoRoot 'sync-common.ps1')
. (Join-Path $repoRoot 'diagnostics.ps1')

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('sync-ports-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$global:SyncPortsTestFailures = 0

function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        Write-Host "PASS: $Name"
    }
    else {
        Write-Host "FAIL: $Name" -ForegroundColor Red
        $global:SyncPortsTestFailures++
    }
}

function Assert-Calls {
    param([string[]]$Expected, [string]$Name)
    $actual = @($global:SyncPortsTestCalls)
    $match = ($actual -join ' | ') -eq ($Expected -join ' | ')
    if (-not $match) {
        Write-Host "  expected: $($Expected -join ' | ')"
        Write-Host "  actual:   $($actual -join ' | ')"
    }
    Assert-True $match $Name
}

$configNames = @('QBT_URL', 'QBT_USER', 'QBT_PASS', 'SYNC_POLL_SECONDS', 'QBT_POLL_SECONDS', 'WINNAT_AUTO_RESTART',
    'BIND_RETRY_COOLDOWN_SECONDS', 'QBT_BIND_ADDRESS', 'SYNC_LOG_PATH', 'SYNC_STATUS_PATH', 'QBT_AUTO_RESTART',
    'QBT_STALL_GRACE_SECONDS', 'QBT_RESTART_COOLDOWN_SECONDS', 'QBT_APP_PATH')
$savedEnv = @{}
try {
    # --- Config ---------------------------------------------------------------------------------------
    foreach ($name in $configNames) {
        $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    Set-Content -LiteralPath (Join-Path $testRoot '.env') -Value @('QBT_USER=u', 'QBT_PASS=p')
    $config = Get-SyncConfig -ScriptRoot $testRoot
    Assert-True ($config.PollIntervalSeconds -eq 30 -and $config.QbtPollIntervalSeconds -eq 15) 'default fallback log poll is 30s and qBittorrent poll is 15s'
    Assert-True ($config.WinnatAutoRestart -and $config.BindRetryCooldownSeconds -eq 600 -and $config.QbtBindAddress -eq '') 'winnat restart is on by default with a 600s retry cooldown'
    $env:WINNAT_AUTO_RESTART = 'off'
    $env:QBT_BIND_ADDRESS = '10.2.0.2'
    $config = Get-SyncConfig -ScriptRoot $testRoot
    Assert-True (-not $config.WinnatAutoRestart -and $config.QbtBindAddress -eq '10.2.0.2') 'WINNAT_AUTO_RESTART and QBT_BIND_ADDRESS overrides apply'
    $env:QBT_BIND_ADDRESS = 'not-an-ip'
    $threw = $false
    try { $null = Get-SyncConfig -ScriptRoot $testRoot } catch { $threw = $_.Exception.Message -like '*QBT_BIND_ADDRESS*' }
    Assert-True $threw 'rejects an invalid QBT_BIND_ADDRESS'
    $env:QBT_BIND_ADDRESS = $null
    $env:WINNAT_AUTO_RESTART = 'maybe'
    $threw = $false
    try { $null = Get-SyncConfig -ScriptRoot $testRoot } catch { $threw = $_.Exception.Message -like '*WINNAT_AUTO_RESTART*' }
    Assert-True $threw 'rejects a non-boolean WINNAT_AUTO_RESTART'
    $env:WINNAT_AUTO_RESTART = $null
    Assert-True ($config.QbtAutoRestart -and $config.QbtStallGraceSeconds -eq 180 -and $config.QbtRestartCooldownSeconds -eq 1800 -and
        $config.QbtAppPath -eq '') 'qBittorrent auto-restart is on by default with a 180s stall grace and 1800s cooldown'
    $env:QBT_AUTO_RESTART = 'false'
    $env:QBT_APP_PATH = 'D:\Apps\qBittorrent\qbittorrent.exe'
    $config = Get-SyncConfig -ScriptRoot $testRoot
    Assert-True (-not $config.QbtAutoRestart -and $config.QbtAppPath -eq 'D:\Apps\qBittorrent\qbittorrent.exe') 'QBT_AUTO_RESTART and QBT_APP_PATH overrides apply'
    $env:QBT_STALL_GRACE_SECONDS = '10'
    $threw = $false
    try { $null = Get-SyncConfig -ScriptRoot $testRoot } catch { $threw = $_.Exception.Message -like '*QBT_STALL_GRACE_SECONDS*' }
    Assert-True $threw 'rejects a stall grace under 60s'
    $env:QBT_AUTO_RESTART = $null
    $env:QBT_APP_PATH = $null
    $env:QBT_STALL_GRACE_SECONDS = $null

    # --- netsh parsing --------------------------------------------------------------------------------
    $sample = @'
Protocol udp Port Exclusion Ranges

Start Port    End Port
----------    --------
     49665       49764
     50000       50059     *
     58982       59081
     64348       64447

* - Administered port exclusions.
'@ -split "`r?`n"
    $ranges = @(ConvertFrom-ExcludedPortRangeText -Lines $sample)
    Assert-True ($ranges.Count -eq 4) 'parses every excluded range row and ignores headers'
    Assert-True ($ranges[1].Start -eq 50000 -and $ranges[1].End -eq 50059 -and $ranges[1].Administered) 'flags administered exclusions'
    Assert-True ($ranges[2].Start -eq 58982 -and $ranges[2].End -eq 59081 -and -not $ranges[2].Administered) 'winnat ranges are not administered'
    Assert-True (@(ConvertFrom-ExcludedPortRangeText -Lines @('')).Count -eq 0) 'empty output has no ranges'

    # --- Collision detection --------------------------------------------------------------------------
    $global:SyncPortsTestRanges = @{ udp = $ranges; tcp = @() }
    $global:SyncPortsTestBind = @{}
    function Get-ExcludedPortRanges { param($Protocol) return $global:SyncPortsTestRanges[$Protocol] }
    function Test-PortBind {
        param($Address, $Port, $Protocol)
        $key = "$Protocol/$Port"
        if ($global:SyncPortsTestBind.ContainsKey($key)) { return $global:SyncPortsTestBind[$key] }
        return 'Ok'
    }

    $c = Get-PortCollision -Port 59076 -BindAddress '10.2.0.2'
    Assert-True ($c.Blocked -and $c.Fixable) 'a port in a winnat UDP block is blocked and fixable'
    $c = Get-PortCollision -Port 50010 -BindAddress '10.2.0.2'
    Assert-True ($c.Blocked -and -not $c.Fixable) 'an administered exclusion is blocked but not fixable'
    $c = Get-PortCollision -Port 42824 -BindAddress '10.2.0.2'
    Assert-True (-not $c.Blocked) 'a port outside every range is free'
    $global:SyncPortsTestBind['udp/42824'] = 'AccessDenied'
    $c = Get-PortCollision -Port 42824 -BindAddress '10.2.0.2'
    Assert-True ($c.Blocked -and $c.Fixable) 'a refused test bind alone counts as a collision'
    $global:SyncPortsTestBind['udp/42824'] = 'AddressAlreadyInUse'
    $c = Get-PortCollision -Port 42824 -BindAddress '10.2.0.2'
    Assert-True (-not $c.Blocked) 'a port in use is not a reservation'
    $global:SyncPortsTestBind.Clear()
    $c = Get-PortCollision -Port 59076 -BindAddress ''
    Assert-True ($c.Blocked -and $null -eq $c.UdpBind) 'skips the test bind when the address is unknown'

    # --- Restart-Winnat ordering ----------------------------------------------------------------------
    $global:SyncPortsTestCalls = New-Object System.Collections.Generic.List[string]
    $global:SyncPortsTestElevated = $true
    $global:SyncPortsTestWinnat = 'Running'
    $global:SyncPortsTestStopExit = 0
    function Test-IsElevated { return $global:SyncPortsTestElevated }
    function Get-WinnatState { return $global:SyncPortsTestWinnat }
    function Invoke-NetServiceCommand {
        param($Verb, $Name)
        $global:SyncPortsTestCalls.Add("net $Verb $Name")
        $code = if ($Verb -eq 'stop') { $global:SyncPortsTestStopExit } else { 0 }
        return [pscustomobject]@{ ExitCode = $code; Output = '' }
    }
    function Start-Sleep { param($Seconds, $Milliseconds) }
    $log = Join-Path $testRoot 'watch.log'

    $ok = Restart-Winnat -LogPath $log
    Assert-True $ok 'Restart-Winnat reports success'
    Assert-Calls @('net stop winnat', 'net start winnat') 'Restart-Winnat stops then starts winnat'
    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestStopExit = 2
    $ok = Restart-Winnat -LogPath $log
    Assert-True (-not $ok) 'a failed stop is reported'
    Assert-Calls @('net stop winnat', 'net start winnat') 'winnat is started again even when stopping failed'
    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestElevated = $false
    Assert-True (-not (Restart-Winnat -LogPath $log)) 'Restart-Winnat refuses without elevation'
    $global:SyncPortsTestElevated = $true
    $global:SyncPortsTestWinnat = $null
    Assert-True (-not (Restart-Winnat -LogPath $log)) 'Restart-Winnat skips a missing winnat driver'
    Assert-Calls @() 'no net commands run when winnat cannot be restarted'

    # --- Invoke-QbtPortBind ---------------------------------------------------------------------------
    $global:SyncPortsTestQbtPort = 0
    $global:SyncPortsTestStatus = New-Object System.Collections.Generic.Queue[string]
    function Get-QbtPreferences {
        param($QbtUrl, $Session)
        return [pscustomobject]@{ listen_port = $global:SyncPortsTestQbtPort; upnp = $false }
    }
    function Send-QbtPreferences {
        param($QbtUrl, $Session, $Preferences)
        $global:SyncPortsTestCalls.Add("set $($Preferences.listen_port)")
        $global:SyncPortsTestQbtPort = $Preferences.listen_port
    }
    function Get-QbtConnectionStatus {
        param($QbtUrl, $Session)
        $status = if ($global:SyncPortsTestStatus.Count) { $global:SyncPortsTestStatus.Dequeue() } else { 'disconnected' }
        $global:SyncPortsTestCalls.Add("status $status")
        return $status
    }
    function Restart-Winnat { param($LogPath) $global:SyncPortsTestCalls.Add('restart winnat'); return $true }

    $bindConfig = [pscustomobject]@{
        QbtUrl = 'http://localhost:8080'; LogPath = $log; QbtDisableUpnp = $true; WinnatAutoRestart = $true; QbtBindAddress = '10.2.0.2'
    }
    function Reset-QbtMock {
        param([int]$QbtPort, [string[]]$Statuses)
        $global:SyncPortsTestCalls.Clear()
        $global:SyncPortsTestStatus.Clear()
        foreach ($s in $Statuses) { $global:SyncPortsTestStatus.Enqueue($s) }
        $global:SyncPortsTestQbtPort = $QbtPort
    }

    Reset-QbtMock -QbtPort 59076 -Statuses @('firewalled')
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 59076 -VerifyTimeoutSeconds 0
    Assert-True ($r.Success -and $r.WinnatRestarts -eq 1 -and $r.Attempts -eq 1) 'blocked port already in qBittorrent: repaired in one attempt'
    Assert-Calls @('set 59077', 'restart winnat', 'set 59076', 'status firewalled') 'moves off the port, restarts winnat, then binds immediately'

    Reset-QbtMock -QbtPort 59076 -Statuses @('connected')
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 42824 -VerifyTimeoutSeconds 0
    Assert-True ($r.Success -and $r.WinnatRestarts -eq 0) 'a free new port is applied without restarting winnat'
    Assert-Calls @('set 42824', 'status connected') 'a free new port needs one request'

    Reset-QbtMock -QbtPort 1000 -Statuses @()
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 64400 -VerifyTimeoutSeconds 0
    Assert-True (-not $r.Success -and $r.Attempts -eq 2 -and $r.WinnatRestarts -eq 2) 'gives up after repeating the cycle once'
    Assert-Calls @('restart winnat', 'set 64400', 'status disconnected', 'set 64401', 'restart winnat', 'set 64400', 'status disconnected') 'the retry forces a rebind of the same port'

    $bindConfig.WinnatAutoRestart = $false
    Reset-QbtMock -QbtPort 59076 -Statuses @('disconnected', 'disconnected')
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 59076 -VerifyTimeoutSeconds 0 -MaxAttempts 1
    Assert-Calls @('set 59077', 'set 59076', 'status disconnected') 'WINNAT_AUTO_RESTART=false still rebinds but never restarts winnat'
    $bindConfig.WinnatAutoRestart = $true

    Reset-QbtMock -QbtPort 1000 -Statuses @('firewalled')
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 50010 -VerifyTimeoutSeconds 0
    Assert-Calls @('set 50010', 'status firewalled') 'an administered exclusion does not restart winnat'

    Reset-QbtMock -QbtPort 42824 -Statuses @('connected')
    $r = Invoke-QbtPortBind -Config $bindConfig -Session 'S' -Port 42824 -SkipIfListening -VerifyTimeoutSeconds 0
    Assert-True $r.Success '-SkipIfListening succeeds when qBittorrent already listens'
    Assert-Calls @('status connected') '-SkipIfListening leaves a working listener alone'

    # --- Set-QbtListenPort -ForceRebind ---------------------------------------------------------------
    Reset-QbtMock -QbtPort 65535 -Statuses @()
    Set-QbtListenPort -QbtUrl 'http://localhost:8080' -Port 65535 -Session 'S' -ForceRebind
    Assert-Calls @('set 65534', 'set 65535') 'ForceRebind reads the current port and bounces below 65535'
    Reset-QbtMock -QbtPort 0 -Statuses @()
    Set-QbtListenPort -QbtUrl 'http://localhost:8080' -Port 40000 -Session 'S' -ForceRebind -CurrentPort 39999
    Assert-Calls @('set 40000') 'ForceRebind sends one request when the port changes'

    # --- Start-QbtAsUser ------------------------------------------------------------------------------
    $fakeQbt = Join-Path $testRoot 'qbittorrent.exe'
    Set-Content -LiteralPath $fakeQbt -Value ''
    $global:SyncPortsTestLaunchTask = $null
    function Get-ScheduledTask { param($TaskName) return $global:SyncPortsTestLaunchTask }
    function Start-ScheduledTask { param($TaskName) $global:SyncPortsTestCalls.Add("start task $TaskName") }
    function Start-Process { param($FilePath, $ArgumentList) $global:SyncPortsTestCalls.Add("start $(Split-Path $FilePath -Leaf) $ArgumentList") }

    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestLaunchTask = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = $fakeQbt }) }
    $how = Start-QbtAsUser -AppPath $fakeQbt
    Assert-True ($how -eq 'task') 'starts qBittorrent through the launch task when it starts this executable'
    Assert-Calls @('start task SyncPorts-Launch-qBittorrent') 'the launch task is the only launcher used'
    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestLaunchTask = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = 'C:\Old\qbittorrent.exe' }) }
    $how = Start-QbtAsUser -AppPath $fakeQbt
    Assert-True ($how -eq 'explorer') 'falls back to Explorer when the launch task starts another executable'
    Assert-Calls @("start explorer.exe `"$fakeQbt`"") 'Explorer is given the quoted executable path'
    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestLaunchTask = $null
    Assert-True ((Start-QbtAsUser -AppPath $fakeQbt) -eq 'explorer') 'falls back to Explorer when the launch task is missing'
    Remove-Item Function:\Get-ScheduledTask, Function:\Start-ScheduledTask, Function:\Start-Process

    # --- Restart-Qbittorrent --------------------------------------------------------------------------
    $global:SyncPortsTestQbtRunning = $false
    $global:SyncPortsTestQbtUp = $false
    $global:SyncPortsTestQbtExitsOnShutdown = $true
    $global:SyncPortsTestTaskLaunchWorks = $true
    function Get-QbtProcess { if ($global:SyncPortsTestQbtRunning) { return @([pscustomobject]@{ Name = 'qbittorrent'; Path = $fakeQbt }) } return @() }
    function Invoke-QbtShutdown {
        param($QbtUrl, $Session)
        $global:SyncPortsTestCalls.Add('shutdown')
        $global:SyncPortsTestQbtUp = $false
        if ($global:SyncPortsTestQbtExitsOnShutdown) { $global:SyncPortsTestQbtRunning = $false }
    }
    function Stop-QbtProcess { param($Process) $global:SyncPortsTestCalls.Add('force-close'); $global:SyncPortsTestQbtRunning = $false }
    function Start-QbtAsUser {
        param($AppPath, $TaskName, [switch]$SkipTask)
        if ($SkipTask -or -not $global:SyncPortsTestTaskLaunchWorks) {
            $global:SyncPortsTestCalls.Add($(if ($SkipTask) { 'launch explorer' } else { 'launch task' }))
            if ($SkipTask) { $global:SyncPortsTestQbtRunning = $true; $global:SyncPortsTestQbtUp = $true }
            return $(if ($SkipTask) { 'explorer' } else { 'task' })
        }
        $global:SyncPortsTestCalls.Add('launch task')
        $global:SyncPortsTestQbtRunning = $true
        $global:SyncPortsTestQbtUp = $true
        return 'task'
    }
    function Connect-Qbt { param($QbtUrl, $QbtUser, $QbtPass) if ($global:SyncPortsTestQbtUp) { return 'S2' } throw 'refused' }
    $restartConfig = [pscustomobject]@{ QbtUrl = 'http://localhost:8080'; QbtUser = 'u'; QbtPass = 'p'; LogPath = $log; QbtAppPath = $fakeQbt }
    function Reset-QbtProcessMock {
        param([bool]$ExitsOnShutdown = $true, [bool]$TaskWorks = $true, [bool]$Running = $true)
        $global:SyncPortsTestCalls.Clear()
        $global:SyncPortsTestQbtRunning = $Running
        $global:SyncPortsTestQbtUp = $Running
        $global:SyncPortsTestQbtExitsOnShutdown = $ExitsOnShutdown
        $global:SyncPortsTestTaskLaunchWorks = $TaskWorks
    }

    Reset-QbtProcessMock
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S'
    Assert-True ($r.Success -and -not $r.Forced -and $r.Session -eq 'S2' -and $r.LaunchMethod -eq 'task') 'a qBittorrent that quits on request is started again with a new session'
    Assert-Calls @('shutdown', 'launch task') 'asks qBittorrent to quit before starting it again'

    Reset-QbtProcessMock -ExitsOnShutdown $false
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S'
    Assert-True ($r.Success -and $r.Forced) 'a qBittorrent that hangs in its shutdown is force-closed'
    Assert-Calls @('shutdown', 'force-close', 'launch task') 'force-closes only after the shutdown request, then starts it again'

    Reset-QbtProcessMock -TaskWorks $false
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S'
    Assert-True ($r.Success -and $r.LaunchMethod -eq 'explorer') 'falls back to Explorer when the launch task does not start qBittorrent'
    Assert-Calls @('shutdown', 'launch task', 'launch explorer') 'tries Explorer once the launch task has failed'

    Reset-QbtProcessMock -Running $false
    $r = Restart-Qbittorrent -Config $restartConfig -Session $null
    Assert-True $r.Success 'starts qBittorrent when it is not running'
    Assert-Calls @('launch task') 'nothing to close when qBittorrent is not running'

    Reset-QbtProcessMock
    $r = Restart-Qbittorrent -Config ([pscustomobject]@{ QbtUrl = 'x'; QbtUser = 'u'; QbtPass = 'p'; LogPath = $log; QbtAppPath = (Join-Path $testRoot 'missing.exe') }) -Session 'S'
    Assert-True (-not $r.Success -and $r.Message -like '*QBT_APP_PATH*') 'refuses to close qBittorrent when it could not start it again'
    Assert-Calls @() 'leaves qBittorrent alone when its executable is missing'

    # --- Watcher stall detection (functions loaded from watch-port.ps1) ------------------------------
    $watcherAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'watch-port.ps1'), [ref]$null, [ref]$null)
    $wanted = @('Format-StatusTime', 'Write-SyncLogOnce', 'Request-LivenessCheck', 'Update-QbtStall', 'Invoke-QbtRestart', 'Get-ReconnectReason',
        'Update-AdapterState', 'Start-ReconnectDiag', 'Update-ReconnectDiag', 'Complete-ReconnectDiag', 'Update-FirewallLockState')
    $watcherFunctions = $watcherAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $wanted }, $true)
    Assert-True (@($watcherFunctions).Count -eq $wanted.Count) 'finds the stall functions in watch-port.ps1'
    $watcherFunctionsPath = Join-Path $testRoot 'watcher-functions.ps1'
    Set-Content -LiteralPath $watcherFunctionsPath -Value (($watcherFunctions | ForEach-Object { $_.Extent.Text }) -join "`n`n")
    . $watcherFunctionsPath

    function Update-WatcherStatus { param($State, [switch]$HeartbeatOnly) }
    $global:SyncPortsTestDhtEnabled = $true
    $global:SyncPortsTestProbe = $true
    $global:SyncPortsTestPrefsExtra = @{}
    function Get-QbtPreferences {
        param($QbtUrl, $Session)
        $prefs = [ordered]@{ listen_port = 45000; dht = $global:SyncPortsTestDhtEnabled; dht_bootstrap_nodes = 'dht.libtorrent.org:25401' }
        foreach ($key in $global:SyncPortsTestPrefsExtra.Keys) { $prefs[$key] = $global:SyncPortsTestPrefsExtra[$key] }
        return [pscustomobject]$prefs
    }
    function Test-DhtReachable {
        param($BindAddress, $Nodes, $TimeoutMilliseconds)
        $global:SyncPortsTestCalls.Add("probe $BindAddress $(@($Nodes)[0].Host)")
        return [pscustomobject]@{ Reachable = $global:SyncPortsTestProbe; Sent = 1; Error = $null }
    }
    $global:SyncPortsTestHangHook = $null
    function Restart-Qbittorrent { param($Config, $Session, $BeforeForceClose) $global:SyncPortsTestHangHook = $BeforeForceClose; $global:SyncPortsTestCalls.Add('restart qbittorrent'); return [pscustomobject]@{ Success = $true; Forced = $true; LaunchMethod = 'task'; Session = 'S2'; Message = $null } }
    $global:SyncPortsTestDhtAfterDiag = 0
    function Get-QbtTransferInfo { param($QbtUrl, $Session) return [pscustomobject]@{ connection_status = 'firewalled'; dht_nodes = $global:SyncPortsTestDhtAfterDiag } }

    $script:Config = [pscustomobject]@{
        QbtUrl = 'http://localhost:8080'; LogPath = $log; QbtBindAddress = '10.2.0.2'; QbtAutoRestart = $true
        QbtStallGraceSeconds = 180; QbtRestartCooldownSeconds = 1800; FirewallGraceSeconds = 180
        DiagEnabled = $false; DiagReconnectCapture = $true; DiagDump = $true; DiagDir = (Join-Path $testRoot 'diag'); DiagKeep = 5
    }
    function Reset-StallState {
        param($DhtNodes = 0, [string]$Status = 'firewalled', [string]$ProtonState = 'active', $StallAgeSeconds = $null)
        $global:SyncPortsTestCalls.Clear()
        $global:SyncPortsTestDhtEnabled = $true
        $global:SyncPortsTestProbe = $true
        $script:DhtNodes = $DhtNodes
        $script:ConnectionStatus = $Status
        $script:LastAppliedPort = '45000'
        $script:LastPortStatus = [pscustomobject]@{ State = $ProtonState; Port = '45000' }
        $script:DhtStallSinceAt = $(if ($null -ne $StallAgeSeconds) { (Get-Date).AddSeconds(-$StallAgeSeconds) } else { $null })
        $script:DhtProbeFailed = $false
        $script:QbtRestartCount = 0
        $script:LastQbtRestartAt = $null
        $script:QbtRestartsWithoutRecovery = 0
        $script:LastStallMessage = $null
        $script:FirewalledSinceAt = $null
        $script:StalePortSinceAt = $null
        $script:NextLivenessAt = $null
        $script:QbtSession = 'S'
        $script:ActiveTorrents = 1
    }

    Reset-StallState
    Update-QbtStall -Session 'S'
    Assert-True ($null -ne $script:DhtStallSinceAt) 'starts timing a stall at the first reading of 0 DHT nodes'
    Assert-Calls @() 'does nothing else on the first reading'

    Reset-StallState
    $global:SyncPortsTestDhtEnabled = $false
    Update-QbtStall -Session 'S'
    Assert-True ($null -eq $script:DhtStallSinceAt) 'ignores 0 DHT nodes when DHT is turned off in qBittorrent'

    Reset-StallState -StallAgeSeconds 60
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'waits out the stall grace period'

    Reset-StallState -DhtNodes 25 -StallAgeSeconds 300
    Update-QbtStall -Session 'S'
    Assert-True ($null -eq $script:DhtStallSinceAt) 'any DHT node ends the stall'

    Reset-StallState -ProtonState 'stale-port' -StallAgeSeconds 300
    Update-QbtStall -Session 'S'
    Assert-True ($null -eq $script:DhtStallSinceAt -and $global:SyncPortsTestCalls.Count -eq 0) 'leaves qBittorrent alone while Proton has no active port'

    Reset-StallState -Status 'disconnected' -StallAgeSeconds 300
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'leaves a missing listener to the bind repair'

    Reset-StallState -StallAgeSeconds 300
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe 10.2.0.2 dht.libtorrent.org', 'restart qbittorrent') 'restarts a stalled qBittorrent after confirming the tunnel reaches DHT'
    Assert-True ($script:QbtRestartCount -eq 1 -and $script:QbtSession -eq 'S2' -and $null -eq $script:DhtStallSinceAt -and
        $null -ne $script:NextLivenessAt) 'records the restart, keeps the new session and checks qBittorrent again soon'

    Reset-StallState -StallAgeSeconds 300
    $global:SyncPortsTestProbe = $false
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe 10.2.0.2 dht.libtorrent.org') 'does not restart qBittorrent when the tunnel cannot reach DHT either'
    Assert-True $script:DhtProbeFailed 'marks the stall as a network problem'
    $script:FirewalledSinceAt = (Get-Date).AddSeconds(-300)
    Assert-True ([bool](Get-ReconnectReason)) 'a network problem still lets a firewalled qBittorrent trigger a Proton reconnect'

    Reset-StallState -StallAgeSeconds 100
    $script:FirewalledSinceAt = (Get-Date).AddSeconds(-300)
    Assert-True (-not (Get-ReconnectReason)) 'does not reconnect Proton for a firewalled qBittorrent whose DHT is stalled'
    $script:DhtStallSinceAt = $null
    Assert-True ([bool](Get-ReconnectReason)) 'still reconnects Proton for a firewalled qBittorrent with working DHT'

    Reset-StallState -StallAgeSeconds 300
    $script:LastQbtRestartAt = (Get-Date).AddSeconds(-600)
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'waits out the restart cooldown'

    Reset-StallState -StallAgeSeconds 300
    $script:QbtRestartsWithoutRecovery = 2
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'stops restarting after two restarts did not bring DHT back'
    $script:FirewalledSinceAt = (Get-Date).AddSeconds(-300)
    Assert-True ([bool](Get-ReconnectReason)) 'lets Proton recovery act once qBittorrent restarts have given up'
    $script:DhtNodes = 40
    Update-QbtStall -Session 'S'
    Assert-True ($script:QbtRestartsWithoutRecovery -eq 0) 'working DHT re-enables restarts'

    Reset-StallState -StallAgeSeconds 300
    $script:Config.QbtAutoRestart = $false
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'QBT_AUTO_RESTART=false only logs the stall'
    $script:Config.QbtAutoRestart = $true

    # Diagnostics before the restart.
    $script:ReconnectDiag = $null
    $script:AdapterAlias = 'ProtonVPN'
    $script:AdapterState = $null
    $script:HangDiagFolder = $null
    $stallFolder = Join-Path $testRoot 'stall-capture'
    New-Item -ItemType Directory -Path $stallFolder -Force | Out-Null
    function Invoke-StallDiagnostics {
        param($Config, $Session, $ListenPort, $AdapterAlias, $Extra, $CaptureSeconds)
        $global:SyncPortsTestCalls.Add("diagnostics $ListenPort")
        return $stallFolder
    }
    $script:Config.DiagEnabled = $true
    Reset-StallState -StallAgeSeconds 300
    $global:SyncPortsTestDhtAfterDiag = 0
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe 10.2.0.2 dht.libtorrent.org', 'diagnostics 45000', 'restart qbittorrent') 'captures diagnostics before restarting a stalled qBittorrent'
    Assert-True ($null -ne $global:SyncPortsTestHangHook -and $script:HangDiagFolder -eq $stallFolder) 'gives the restart a hook that dumps a hung shutdown into the capture folder'
    Assert-True ((Get-Content -LiteralPath (Join-Path $stallFolder 'notes.txt') -Raw) -match 'restarted via task') 'notes the restart in the capture folder'

    Reset-StallState -StallAgeSeconds 300
    $global:SyncPortsTestDhtAfterDiag = 12
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe 10.2.0.2 dht.libtorrent.org', 'diagnostics 45000') 'does not restart qBittorrent when restarting DHT during the capture brought it back'
    Assert-True ($null -eq $script:DhtStallSinceAt -and $script:QbtRestartCount -eq 0) 'clears the stall when DHT came back'
    $global:SyncPortsTestDhtAfterDiag = 0

    Reset-StallState -StallAgeSeconds 300
    function Invoke-StallDiagnostics { param($Config, $Session, $ListenPort, $AdapterAlias, $Extra, $CaptureSeconds) throw 'pktmon exploded' }
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe 10.2.0.2 dht.libtorrent.org', 'restart qbittorrent') 'still restarts qBittorrent when capturing diagnostics fails'
    Assert-True ($null -eq $global:SyncPortsTestHangHook) 'no hang hook without a capture folder'
    $script:Config.DiagEnabled = $false

    # --- Reconnect capture ----------------------------------------------------------------------------
    $script:Config.DiagEnabled = $true
    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $true; IPv4 = '10.2.0.2'; Signature = 'Up|if36|fe80::1' }
    function Get-ProtonAdapterState { param($Alias) return $global:SyncPortsTestAdapter }
    $global:SyncPortsTestLock = $null
    function Get-QbtFirewallLockState { return $global:SyncPortsTestLock }
    $script:LastFirewallLockMessage = $null
    function Start-DiagPacketCapture {
        param($Config, $Folder, $Name, $Filters, $Components, $FileSizeMB)
        $described = @($Filters | ForEach-Object { (@($_.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" })) -join '+' }) -join ','
        $global:SyncPortsTestCalls.Add("capture $Name $Components $described")
        Set-Content -LiteralPath (Join-Path $Folder "$Name.etl") -Value 'etl'
        return [pscustomobject]@{ Started = $true; Folder = $Folder; Name = $Name; EtlPath = (Join-Path $Folder "$Name.etl"); Message = $null }
    }
    function Stop-DiagPacketCapture { param($Config, $Capture) $global:SyncPortsTestCalls.Add("stop $($Capture.Name)"); return 'stopped' }
    function Save-DiagSnapshot { param($Folder, $Name, $Config, $Session, $AdapterAlias, $Extra) $global:SyncPortsTestCalls.Add("snapshot $Name") }
    function Copy-DiagLogs { param($Folder, $Config) $global:SyncPortsTestCalls.Add('copy logs') }
    $global:SyncPortsTestSampleDht = 0
    function Add-DiagTimelineSample { param($Folder, $Config, $Session, $AdapterState, $ProtonPortStatus) $global:SyncPortsTestCalls.Add('sample'); return [pscustomobject]@{ dht_nodes = $global:SyncPortsTestSampleDht } }
    function Get-QbtSession { return 'S' }

    Reset-StallState
    $script:AdapterState = $null
    Update-AdapterState
    Assert-True ($null -eq $script:ReconnectDiag -and $global:SyncPortsTestCalls.Count -eq 0) 'the first adapter reading only records it'
    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $false; IPv4 = $null; Signature = 'missing' }
    Update-AdapterState
    Assert-True ($null -ne $script:ReconnectDiag) 'an adapter change starts a reconnect capture'
    Assert-Calls @('capture reconnect nics IP=10.2.0.2+Protocol=UDP,Port=45000', 'snapshot 1-start') 'captures tunnel UDP and qBittorrent''s port at the adapters'
    $script:ReconnectDiag.EndAt = (Get-Date).AddSeconds(5)
    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $true; IPv4 = '10.2.0.2'; Signature = 'Up|if37|fe80::2' }
    $global:SyncPortsTestCalls.Clear()
    Update-AdapterState
    Assert-True ($script:ReconnectDiag.EndAt -gt (Get-Date).AddSeconds(170) -and $global:SyncPortsTestCalls.Count -eq 0) 'a further change extends the running capture instead of starting another'
    $reconnectFolder = $script:ReconnectDiag.Folder
    Update-ReconnectDiag
    Assert-Calls @('sample') 'samples the timeline while capturing'
    $global:SyncPortsTestCalls.Clear()
    $script:ReconnectDiag.EndAt = (Get-Date).AddSeconds(-1)
    $script:ReconnectDiag.NextSampleAt = (Get-Date).AddSeconds(-1)
    $global:SyncPortsTestSampleDht = 30
    Update-ReconnectDiag
    Assert-Calls @('sample', 'stop reconnect', 'snapshot 2-end', 'copy logs') 'finishes the capture when the window ends'
    Assert-True ($null -eq $script:ReconnectDiag -and -not (Test-Path (Join-Path $reconnectFolder 'reconnect.etl'))) 'deletes the packet capture when qBittorrent recovered'

    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $true; IPv4 = '10.2.0.2'; Signature = 'Up|if38|fe80::3' }
    Update-AdapterState
    $reconnectFolder = $script:ReconnectDiag.Folder
    $global:SyncPortsTestSampleDht = 0
    $script:ReconnectDiag.EndAt = (Get-Date).AddSeconds(-1)
    $script:ReconnectDiag.NextSampleAt = (Get-Date).AddSeconds(-1)
    Update-ReconnectDiag
    Assert-True ((Test-Path (Join-Path $reconnectFolder 'reconnect.etl')) -and (Get-Content -LiteralPath (Join-Path $reconnectFolder 'notes.txt') -Raw) -match 'did not recover') 'keeps the packet capture when qBittorrent did not recover'

    $script:ReconnectDiag = $null
    $global:SyncPortsTestCalls.Clear()
    $script:Config.DiagReconnectCapture = $false
    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $true; IPv4 = '10.2.0.2'; Signature = 'Up|if39|fe80::4' }
    Update-AdapterState
    Assert-True ($null -eq $script:ReconnectDiag -and $global:SyncPortsTestCalls.Count -eq 0) 'DIAG_RECONNECT_CAPTURE=false only logs adapter changes'
    $script:Config.DiagReconnectCapture = $true
    $script:Config.DiagEnabled = $false

    # Bound to an adapter whose address is unknown: never check DHT from the default route, which bypasses the VPN.
    Reset-StallState -StallAgeSeconds 300
    $script:Config.QbtBindAddress = ''
    $global:SyncPortsTestPrefsExtra = @{ current_network_interface = 'iftype53_99999'; current_interface_name = 'SyncPortsTestNoSuchAdapter'; current_interface_address = '0.0.0.0' }
    Update-QbtStall -Session 'S'
    Assert-Calls @() 'does not check DHT outside the tunnel when the bound adapter has no known address'
    # Any interface: qBittorrent itself uses the default route, so that is the right place to check from.
    Reset-StallState -StallAgeSeconds 300
    $global:SyncPortsTestPrefsExtra = @{ current_network_interface = ''; current_interface_name = ''; current_interface_address = '' }
    Update-QbtStall -Session 'S'
    Assert-Calls @('probe  dht.libtorrent.org', 'restart qbittorrent') 'checks DHT from the default route when qBittorrent uses any interface'
    $global:SyncPortsTestPrefsExtra = @{}
    $script:Config.QbtBindAddress = '10.2.0.2'

    # --- Firewall lock state --------------------------------------------------------------------------
    function Get-LogTail { return [string](@(Get-Content -LiteralPath $log) | Select-Object -Last 1) }
    $script:LastFirewallLockMessage = $null
    $global:SyncPortsTestLock = $null
    Update-FirewallLockState
    Assert-True ((Get-LogTail) -like '*No qBittorrent firewall lock rules*') 'notes when there is no firewall lock'
    $global:SyncPortsTestLock = [pscustomobject]@{ Rules = 6; Disabled = 0; InterfaceAlias = 'ProtonVPN'; AllowedAddresses = @('10.2.0.2'); CurrentAddresses = @('10.2.0.2'); UnallowedAddresses = @() }
    Update-FirewallLockState
    Assert-True ((Get-LogTail) -like '*INFO*6 rules limit qBittorrent to 10.2.0.2 on ProtonVPN*') 'logs the lock and what it allows'
    $lines = @(Get-Content -LiteralPath $log).Count
    Update-FirewallLockState
    Assert-True (@(Get-Content -LiteralPath $log).Count -eq $lines) 'does not repeat an unchanged lock message'
    $global:SyncPortsTestLock = [pscustomobject]@{ Rules = 6; Disabled = 0; InterfaceAlias = 'ProtonVPN'; AllowedAddresses = @('10.2.0.2'); CurrentAddresses = @('10.2.0.3'); UnallowedAddresses = @('10.2.0.3') }
    Update-FirewallLockState
    Assert-True ((Get-LogTail) -like '*WARN*now has 10.2.0.3*does not allow (it allows 10.2.0.2)*firewall-lock.ps1 again*') 'warns when Proton''s address is outside the lock'
    $global:SyncPortsTestLock = [pscustomobject]@{ Rules = 6; Disabled = 2; InterfaceAlias = 'ProtonVPN'; AllowedAddresses = @('10.2.0.2'); CurrentAddresses = @('10.2.0.2'); UnallowedAddresses = @() }
    Update-FirewallLockState
    Assert-True ((Get-LogTail) -like '*WARN*2 of the 6*disabled*') 'warns when lock rules are disabled'
    function Get-QbtFirewallLockState { throw 'access denied' }
    Update-FirewallLockState
    Assert-True ((Get-LogTail) -like '*WARN*Cannot read*access denied*') 'a failed rule read is a warning, not a crash'
    function Get-QbtFirewallLockState { $global:SyncPortsTestCalls.Add('lock state'); return $global:SyncPortsTestLock }
    $global:SyncPortsTestCalls.Clear()
    $script:ReconnectDiag = $null
    $script:Config.DiagEnabled = $false
    $global:SyncPortsTestAdapter = [pscustomobject]@{ Present = $true; IPv4 = '10.2.0.2'; Signature = 'Up|if36|10.2.0.2/32' }
    $script:AdapterState = [pscustomobject]@{ Present = $false; IPv4 = $null; Signature = 'missing' }
    Update-AdapterState
    Assert-True ($global:SyncPortsTestCalls -contains 'lock state') 'an adapter change re-checks the firewall lock'

    # --- Resolve-QbtBindAddress -----------------------------------------------------------------------
    $noOverride = [pscustomobject]@{ QbtBindAddress = '' }
    $loopbackAlias = (Get-NetIPAddress -IPAddress 127.0.0.1 -AddressFamily IPv4 | Select-Object -First 1).InterfaceAlias
    $resolved = Resolve-QbtBindAddress -Config $noOverride -Preferences ([pscustomobject]@{ current_network_interface = 'x'; current_interface_name = $loopbackAlias; current_interface_address = '0.0.0.0' })
    Assert-True ($resolved -eq '127.0.0.1') '"All IPv4 addresses" on a bound adapter resolves to that adapter''s address'
    $resolved = Resolve-QbtBindAddress -Config $noOverride -Preferences ([pscustomobject]@{ current_network_interface = 'x'; current_interface_name = $loopbackAlias; current_interface_address = '10.2.0.9' })
    Assert-True ($resolved -eq '10.2.0.9') 'a specific bind address wins over the adapter'
    $resolved = Resolve-QbtBindAddress -Config $noOverride -Preferences ([pscustomobject]@{ current_network_interface = ''; current_interface_name = ''; current_interface_address = '0.0.0.0' })
    Assert-True ($resolved -eq '0.0.0.0') '"All IPv4 addresses" on any interface stays 0.0.0.0'

    # --- Proton log change events (real FileSystemWatcher) --------------------------------------------
    Remove-Item Function:\Start-Sleep
    $watchedLog = Join-Path $testRoot 'client-logs.txt'
    Set-Content -LiteralPath $watchedLog -Value 'start'
    $source = 'SyncPortsTest.Log'
    $watcher = Start-FileChangeWatcher -Path $watchedLog -SourceIdentifier $source
    try {
        Assert-True ($null -ne $watcher) 'starts a watcher on the log folder'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $changed = Wait-FileChange -SourceIdentifier $source -TimeoutSeconds 1
        Assert-True (-not $changed -and $sw.Elapsed.TotalSeconds -ge 0.9) 'returns false after the timeout when nothing is written'

        $job = Start-Job -ScriptBlock { param($Path) Start-Sleep -Seconds 2; Add-Content -LiteralPath $Path -Value 'Port pair 1->1' } -ArgumentList $watchedLog
        $sw.Restart()
        $changed = Wait-FileChange -SourceIdentifier $source -TimeoutSeconds 20
        $elapsed = $sw.Elapsed.TotalSeconds
        $job | Wait-Job | Remove-Job
        Assert-True ($changed -and $elapsed -lt 15) "wakes as soon as the log is written (after $([math]::Round($elapsed, 1))s, including job startup)"
        Assert-True (@(Get-Event | Where-Object { $_.SourceIdentifier -like "$source.*" }).Count -eq 0) 'drains the queued change events'
    }
    finally {
        Stop-FileChangeWatcher -Watcher $watcher -SourceIdentifier $source
    }
    Assert-True (@(Get-EventSubscriber | Where-Object { $_.SourceIdentifier -like "$source.*" }).Count -eq 0) 'stopping the watcher removes its event subscriptions'
    Assert-True ($null -eq (Start-FileChangeWatcher -Path (Join-Path $testRoot 'missing\client-logs.txt') -SourceIdentifier 'SyncPortsTest.Missing')) 'returns no watcher when the log folder is missing'

    # --- DHT bootstrap nodes and the DHT control probe (real loopback sockets) ------------------------
    . (Join-Path $repoRoot 'sync-common.ps1')
    . (Join-Path $repoRoot 'diagnostics.ps1')
    $nodes = @(ConvertFrom-DhtBootstrapNodes -Value 'dht.libtorrent.org:25401, dht.transmissionbt.com:6881,, bad, x:99999, [2001:db8::1]:6881')
    Assert-True ($nodes.Count -eq 3 -and $nodes[0].Host -eq 'dht.libtorrent.org' -and $nodes[0].Port -eq 25401 -and $nodes[2].Host -eq '2001:db8::1') 'parses qBittorrent bootstrap nodes and skips malformed entries'
    Assert-True (@(ConvertFrom-DhtBootstrapNodes -Value '').Count -eq 4) 'falls back to the default bootstrap nodes'

    $closed = New-Object System.Net.Sockets.UdpClient -ArgumentList (New-Object System.Net.IPEndPoint -ArgumentList ([System.Net.IPAddress]::Loopback), 0)
    $closedPort = $closed.Client.LocalEndPoint.Port
    $closed.Dispose()
    $responder = New-Object System.Net.Sockets.UdpClient -ArgumentList (New-Object System.Net.IPEndPoint -ArgumentList ([System.Net.IPAddress]::Loopback), 0)
    $responderPort = $responder.Client.LocalEndPoint.Port
    $answer = [powershell]::Create().AddScript({
        param($Socket)
        $Socket.Client.ReceiveTimeout = 10000
        $from = New-Object System.Net.IPEndPoint -ArgumentList ([System.Net.IPAddress]::Any), 0
        $query = [System.Text.Encoding]::ASCII.GetString($Socket.Receive([ref]$from))
        # Answer late, so the closed port's ICMP error reaches the probe first.
        Start-Sleep -Milliseconds 300
        if ($query.Contains('4:ping')) {
            $reply = [System.Text.Encoding]::ASCII.GetBytes('d1:rd2:id20:abcdefghij0123456789e1:t2:sp1:y1:re')
            [void]$Socket.Send($reply, $reply.Length, $from)
        }
    }).AddArgument($responder)
    try {
        $handle = $answer.BeginInvoke()
        Start-Sleep -Milliseconds 200
        # The closed port is listed first: its ICMP "port unreachable" must not end the wait for the real answer.
        $probe = Test-DhtReachable -BindAddress '127.0.0.1' -TimeoutMilliseconds 3000 -Nodes @(
            [pscustomobject]@{ Host = '127.0.0.1'; Port = $closedPort }
            [pscustomobject]@{ Host = '127.0.0.1'; Port = $responderPort }
        )
        [void]$answer.EndInvoke($handle)
        Assert-True ($probe.Reachable -and $probe.Sent -eq 2) 'the DHT probe sees an answer despite an unreachable node'
    }
    finally {
        $answer.Dispose()
        $responder.Dispose()
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $probe = Test-DhtReachable -BindAddress '127.0.0.1' -TimeoutMilliseconds 700 -Nodes @([pscustomobject]@{ Host = '127.0.0.1'; Port = $closedPort })
    Assert-True (-not $probe.Reachable -and $sw.Elapsed.TotalSeconds -lt 3) 'the DHT probe reports no answer once its timeout passes'
}
finally {
    foreach ($name in $configNames) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process') }
    # Delete only this test's verified, uniquely named temporary directory.
    $resolvedRoot = [IO.Path]::GetFullPath($testRoot)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedRoot.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path $resolvedRoot -Leaf) -match '^sync-ports-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
    }
}

if ($global:SyncPortsTestFailures) {
    Write-Host "$($global:SyncPortsTestFailures) test(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host 'All watcher logic tests passed.'
exit 0
