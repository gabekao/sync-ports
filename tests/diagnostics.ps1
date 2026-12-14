# Offline tests for diagnostics.ps1 and the event wait in sync-common.ps1. Mocks pktmon, elevation and the
# qBittorrent Web API; dumps a short-lived ping.exe; only writes to a temp folder.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $repoRoot 'sync-common.ps1')
. (Join-Path $repoRoot 'diagnostics.ps1')

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('sync-ports-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$global:SyncPortsTestFailures = 0
$global:SyncPortsTestCalls = New-Object System.Collections.Generic.List[string]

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

$diagDir = Join-Path $testRoot 'diag'
$config = [pscustomobject]@{
    QbtUrl = 'http://localhost:8080'; QbtUser = 'u'; QbtPass = 'p'
    LogPath = (Join-Path $testRoot 'watch.log'); ProtonVpnLogPath = (Join-Path $testRoot 'proton\client-logs.txt')
    DiagDir = $diagDir; DiagKeep = 3; DiagDump = $true; DiagWfpAudit = $false; DiagExtraLogDirs = @()
}

try {
    # --- Wait-SyncEvent ------------------------------------------------------------------------------
    Get-Event -ErrorAction SilentlyContinue | Remove-Event
    New-Event -SourceIdentifier 'SyncPortsTest.Log.Changed' | Out-Null
    New-Event -SourceIdentifier 'SyncPortsTest.Net' | Out-Null
    New-Event -SourceIdentifier 'SomethingElse' | Out-Null
    $received = @(Wait-SyncEvent -Sources @('SyncPortsTest.Log', 'SyncPortsTest.Net') -TimeoutSeconds 2 -SettleMilliseconds 0)
    Assert-True ($received.Count -eq 2 -and $received -contains 'SyncPortsTest.Log.Changed' -and $received -contains 'SyncPortsTest.Net') 'returns every source that fired'
    Assert-True (@(Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like 'SyncPortsTest*' }).Count -eq 0) 'removes the events it returns'
    Get-Event -ErrorAction SilentlyContinue | Remove-Event
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $received = @(Wait-SyncEvent -Sources @('SyncPortsTest.Net') -TimeoutSeconds 1 -SettleMilliseconds 0)
    Assert-True ($received.Count -eq 0 -and $sw.Elapsed.TotalSeconds -ge 0.9) 'returns nothing after the timeout'
    Assert-True (@(Wait-SyncEvent -Sources @('SyncPortsTest.Net') -TimeoutSeconds 0).Count -eq 0) 'does not wait when the timeout has passed'

    # --- New-DiagIncident ----------------------------------------------------------------------------
    New-Item -ItemType Directory -Path (Join-Path $diagDir 'manual-notes') -Force | Out-Null
    $folders = @()
    for ($i = 0; $i -lt 5; $i++) {
        $folders += New-DiagIncident -Config $config -Kind 'reconnect' -Now ([datetime]'2024-01-01T03:00:00').AddMinutes($i)
    }
    $remaining = @(Get-ChildItem -LiteralPath $diagDir -Directory | Select-Object -ExpandProperty Name | Sort-Object)
    Assert-True ($remaining.Count -eq 4 -and $remaining -contains 'manual-notes' -and $remaining -contains '20240101-030400-reconnect' -and
        $remaining -notcontains '20240101-030100-reconnect') 'keeps the newest DIAG_KEEP captures and leaves hand-named folders alone'
    $again = New-DiagIncident -Config $config -Kind 'reconnect' -Now ([datetime]'2024-01-01T03:04:00')
    Assert-True ((Split-Path $again -Leaf) -eq '20240101-030400-reconnect-2') 'adds a suffix when a capture starts in the same second'
    $threw = $false
    try { $null = New-DiagIncident -Config $config -Kind '..\evil' } catch { $threw = $true }
    Assert-True $threw 'rejects a kind that is not a plain name'

    # --- pktmon ---------------------------------------------------------------------------------------
    $filterList = @'
Packet Filters:
     # Name       EtherType Protocol IP Address Port
     - ----       --------- -------- ---------- ----
     1 SyncPorts1                UDP   10.2.0.2
     2 mine                      TCP              443
'@
    $names = @(Get-PktmonFilterNames -Output $filterList)
    Assert-True ($names.Count -eq 2 -and $names[0] -eq 'SyncPorts1' -and $names[1] -eq 'mine') 'reads filter names from pktmon filter list'
    Assert-True (@(Get-PktmonFilterNames -Output 'There are no packet filters.').Count -eq 0) 'no names when pktmon has no filters'

    $global:SyncPortsTestElevated = $true
    $global:SyncPortsTestFilterList = ''
    $global:SyncPortsTestPktmonFail = ''
    function Test-IsElevated { return $global:SyncPortsTestElevated }
    function Invoke-Pktmon {
        param([string[]]$Arguments, [string]$LogFile)
        $global:SyncPortsTestCalls.Add("pktmon $($Arguments -join ' ')")
        $output = $(if ($Arguments[0] -eq 'filter' -and $Arguments[1] -eq 'list') { $global:SyncPortsTestFilterList } else { 'ok' })
        $code = $(if ($global:SyncPortsTestPktmonFail -and ($Arguments -join ' ') -like "$($global:SyncPortsTestPktmonFail)*") { 1 } else { 0 })
        if ($code -eq 0 -and $Arguments[0] -eq 'start' -and $global:SyncPortsTestCreateEtl) {
            # Like pktmon, create the log file named after --file-name.
            Set-Content -LiteralPath $Arguments[[array]::IndexOf($Arguments, '--file-name') + 1] -Value 'etl'
        }
        return [pscustomobject]@{ ExitCode = $code; Output = $output }
    }
    $global:SyncPortsTestCreateEtl = $false
    $captureFolder = New-DiagIncident -Config $config -Kind 'stall'

    $global:SyncPortsTestCalls.Clear()
    $capture = Start-DiagPacketCapture -Config $config -Folder $captureFolder -Name 'stall' -Filters @(@{ Port = 45000 }, @{ Protocol = 'UDP'; IP = '10.2.0.2' }) -Components 'all' -FileSizeMB 64
    $etl = Join-Path $captureFolder 'stall.etl'
    Assert-True ($capture.Started -and $capture.EtlPath -eq $etl) 'starts a capture'
    Assert-Calls @('pktmon filter list', 'pktmon filter remove', 'pktmon filter add SyncPorts1 -p 45000', 'pktmon filter add SyncPorts2 -t UDP -i 10.2.0.2',
        "pktmon start --capture --comp all --pkt-size 128 --file-name $etl --file-size 64 --log-mode circular") 'adds its own filters and starts pktmon'
    Assert-True (Test-Path (Join-Path $diagDir 'pktmon-active.json')) 'records the running capture'
    $second = Start-DiagPacketCapture -Config $config -Folder $captureFolder -Name 'other' -Filters @(@{ Port = 1 })
    Assert-True (-not $second.Started -and $second.Message -like '*another Sync Ports*') 'runs one capture at a time'

    $global:SyncPortsTestCalls.Clear()
    $summary = Stop-DiagPacketCapture -Config $config -Capture $capture
    Assert-Calls @('pktmon counters --json', 'pktmon stop', 'pktmon filter remove', "pktmon etl2pcap $etl --out $(Join-Path $captureFolder 'stall.pcapng')",
        "pktmon etl2pcap $etl --drop-only --out $(Join-Path $captureFolder 'stall-drops.pcapng')") 'saves counters, stops, removes filters and converts the capture'
    Assert-True ((Test-Path (Join-Path $captureFolder 'stall-counters.json')) -and -not (Test-Path (Join-Path $diagDir 'pktmon-active.json')) -and $summary -like '*stopped*') 'keeps the counters and clears the running-capture record'

    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestFilterList = $filterList
    $capture = Start-DiagPacketCapture -Config $config -Folder $captureFolder -Name 'stall' -Filters @(@{ Port = 45000 })
    Assert-True (-not $capture.Started -and $capture.Message -like '*mine*') 'leaves pktmon alone when it has filters Sync Ports did not add'
    Assert-Calls @('pktmon filter list') 'does not remove filters it did not add'
    $global:SyncPortsTestFilterList = ''

    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestPktmonFail = 'start'
    $capture = Start-DiagPacketCapture -Config $config -Folder $captureFolder -Name 'stall' -Filters @(@{ Port = 45000 })
    Assert-True (-not $capture.Started -and -not (Test-Path (Join-Path $diagDir 'pktmon-active.json'))) 'a failed start leaves no running-capture record'
    Assert-True ($global:SyncPortsTestCalls[-1] -eq 'pktmon filter remove') 'a failed start removes its filters again'
    $global:SyncPortsTestPktmonFail = ''

    $global:SyncPortsTestElevated = $false
    $global:SyncPortsTestCalls.Clear()
    $capture = Start-DiagPacketCapture -Config $config -Folder $captureFolder -Name 'stall' -Filters @(@{ Port = 45000 })
    Assert-True (-not $capture.Started -and $capture.Message -like '*administrator*' -and $global:SyncPortsTestCalls.Count -eq 0) 'does not call pktmon without elevation'
    $global:SyncPortsTestElevated = $true

    Set-Content -LiteralPath (Join-Path $diagDir 'pktmon-active.json') -Value (@{ folder = $captureFolder } | ConvertTo-Json)
    $global:SyncPortsTestCalls.Clear()
    Assert-True (Clear-StaleDiagCapture -Config $config) 'finds a capture left running by an earlier watcher'
    Assert-Calls @('pktmon stop', 'pktmon filter remove') 'stops it and removes the filters'
    Assert-True (-not (Clear-StaleDiagCapture -Config $config)) 'nothing to clean up afterwards'

    function Start-Sleep { param($Seconds, $Milliseconds) }
    $global:SyncPortsTestCreateEtl = $true
    $global:SyncPortsTestCalls.Clear()
    $problem = Test-DiagPacketCapture -Config $config
    Assert-True ($null -eq $problem -and -not (Test-Path (Join-Path $diagDir 'selftest')) -and -not (Test-Path (Join-Path $diagDir 'pktmon-active.json'))) 'the startup self-test passes and cleans up after itself'
    Assert-True ($global:SyncPortsTestCalls -contains 'pktmon stop') 'the self-test stops its capture'
    $global:SyncPortsTestCreateEtl = $false
    Assert-True ((Test-DiagPacketCapture -Config $config) -like '*no capture file*') 'the self-test fails when pktmon writes nothing'
    $global:SyncPortsTestElevated = $false
    Assert-True ((Test-DiagPacketCapture -Config $config) -like '*administrator*') 'the self-test reports missing elevation'
    $global:SyncPortsTestElevated = $true
    Remove-Item Function:\Start-Sleep

    # --- Timeline -------------------------------------------------------------------------------------
    $global:SyncPortsTestDht = 0
    function Get-QbtTransferInfo { param($QbtUrl, $Session) return [pscustomobject]@{ connection_status = 'firewalled'; dht_nodes = $global:SyncPortsTestDht; last_external_address_v4 = '203.0.113.42' } }
    $timelineFolder = New-DiagIncident -Config $config -Kind 'reconnect'
    $row = Add-DiagTimelineSample -Folder $timelineFolder -Config $config -Session 'S' -AdapterState ([pscustomobject]@{ Signature = 'Up|if36' }) -ProtonPortStatus ([pscustomobject]@{ State = 'active'; Port = '45000' })
    $global:SyncPortsTestDht = 42
    $row = Add-DiagTimelineSample -Folder $timelineFolder -Config $config -Session 'S'
    $rows = @(Import-Csv -LiteralPath (Join-Path $timelineFolder 'timeline.csv'))
    Assert-True ($rows.Count -eq 2 -and $rows[0].dht_nodes -eq '0' -and $rows[0].proton_port -eq 'active:45000' -and $rows[1].dht_nodes -eq '42' -and $row.dht_nodes -eq 42) 'appends a timeline row per sample'
    Assert-True ($rows[0].diag_dht_nodes -eq '') 'leaves the diagnostic instance columns empty when it is not configured'

    $global:SyncPortsTestDiagUp = $true
    function Get-DiagQbtTransferInfo { param($Url) if (-not $global:SyncPortsTestDiagUp) { throw 'refused' } return [pscustomobject]@{ connection_status = 'firewalled'; dht_nodes = 230; last_external_address_v4 = '203.0.113.42' } }
    $diagConfig = [pscustomobject]@{ QbtUrl = $config.QbtUrl; DiagQbtUrl = 'http://127.0.0.1:8081' }
    $row = Add-DiagTimelineSample -Folder $timelineFolder -Config $diagConfig -Session 'S'
    $global:SyncPortsTestDiagUp = $false
    $row = Add-DiagTimelineSample -Folder $timelineFolder -Config $diagConfig -Session 'S'
    $rows = @(Import-Csv -LiteralPath (Join-Path $timelineFolder 'timeline.csv'))
    Assert-True ($rows[2].diag_dht_nodes -eq '230' -and $rows[2].diag_connection_status -eq 'firewalled' -and $rows[2].dht_nodes -eq '42') 'records the diagnostic instance next to the main one'
    Assert-True ($rows[3].diag_connection_status -eq 'unreachable' -and $rows[3].dht_nodes -eq '42') 'an unreachable diagnostic instance does not stop the sample'
    Remove-Item Function:\Get-DiagQbtTransferInfo

    # --- Snapshot -------------------------------------------------------------------------------------
    function Get-QbtPreferences { param($QbtUrl, $Session) return [pscustomobject]@{ listen_port = 45000; current_interface_name = 'ProtonVPN'; dht = $true } }
    Save-DiagSnapshot -Folder $timelineFolder -Name '1-start' -Config $config -Session 'S' -AdapterAlias 'SyncPortsTestNoSuchAdapter' -Extra @{ trigger = 'test' }
    $snapshot = Get-Content -LiteralPath (Join-Path $timelineFolder '1-start.txt') -Raw
    Assert-True ($snapshot -match '===== qBittorrent transfer/info' -and $snapshot -match 'dht_nodes\s+: 42' -and $snapshot -match 'trigger\s+: test' -and
        $snapshot -match '===== default routes') 'writes a snapshot with qBittorrent, watcher and network sections'
    Assert-True ($snapshot -match '===== VPN adapter addresses\r?\nfailed:') 'a failing section is recorded instead of stopping the snapshot'

    # --- Logs -----------------------------------------------------------------------------------------
    New-Item -ItemType Directory -Path (Split-Path $config.ProtonVpnLogPath -Parent) -Force | Out-Null
    Set-Content -LiteralPath $config.ProtonVpnLogPath -Value 'proton current'
    Set-Content -LiteralPath (Join-Path (Split-Path $config.ProtonVpnLogPath -Parent) 'client-logs.1.txt') -Value 'proton old'
    $qbtLogs = Join-Path $testRoot 'qbtlogs'
    New-Item -ItemType Directory -Path $qbtLogs | Out-Null
    Set-Content -LiteralPath (Join-Path $qbtLogs 'qbittorrent.log') -Value 'qbt current'
    Set-Content -LiteralPath (Join-Path $qbtLogs 'qbittorrent.log.bak9') -Value 'qbt old'
    (Get-Item -LiteralPath (Join-Path $qbtLogs 'qbittorrent.log.bak9')).LastWriteTime = (Get-Date).AddDays(-3)
    $extraLogs = Join-Path $testRoot 'extra'
    New-Item -ItemType Directory -Path $extraLogs | Out-Null
    Set-Content -LiteralPath (Join-Path $extraLogs 'libtorrent.log') -Value 'diag build'
    Set-Content -LiteralPath $config.LogPath -Value 'watcher'
    $config.DiagExtraLogDirs = @($extraLogs)
    $serviceLogs = Join-Path $testRoot 'servicelogs'
    New-Item -ItemType Directory -Path $serviceLogs | Out-Null
    Set-Content -LiteralPath (Join-Path $serviceLogs 'service-logs.txt') -Value 'proton service'
    function Get-ProtonServiceLogDir { return $serviceLogs }
    $held = [IO.File]::Open((Join-Path $qbtLogs 'qbittorrent.log'), 'Open', 'ReadWrite', 'ReadWrite')
    try {
        Copy-DiagLogs -Folder $timelineFolder -Config $config -QbtLogDir $qbtLogs
    }
    finally {
        $held.Dispose()
    }
    $copied = @(Get-ChildItem -LiteralPath (Join-Path $timelineFolder 'logs') -File | Select-Object -ExpandProperty Name | Sort-Object)
    $expectedLogs = 'extra1-libtorrent.log,proton-client-client-logs.1.txt,proton-client-client-logs.txt,proton-service-service-logs.txt,qbittorrent-qbittorrent.log,watch.log'
    if (($copied -join ',') -ne $expectedLogs) { Write-Host "  copied: $($copied -join ',')" }
    Assert-True (($copied -join ',') -eq $expectedLogs) 'copies Proton client and service logs, recent qBittorrent logs, extra logs and the watcher log'
    Assert-True ((Get-Content -LiteralPath (Join-Path $timelineFolder 'logs\qbittorrent-qbittorrent.log') -Raw).Trim() -eq 'qbt current') 'copies a log another program holds open'

    # --- Process dump ---------------------------------------------------------------------------------
    $ping = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\PING.EXE') -ArgumentList '-n 30 127.0.0.1' -WindowStyle Hidden -PassThru
    try {
        Start-Sleep -Milliseconds 300
        $dumpPath = Join-Path $timelineFolder 'ping.dmp'
        $bytes = Save-ProcessDump -ProcessId $ping.Id -Path $dumpPath
        $header = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($dumpPath)[0..3])
        Assert-True ($header -eq 'MDMP' -and $bytes -gt 0) 'writes a minidump of a running process'
    }
    finally {
        Stop-Process -Id $ping.Id -Force -ErrorAction SilentlyContinue
    }

    # --- Telling the main qBittorrent from a second instance -----------------------------------------
    $mainExe = 'C:\Program Files\qBittorrent\qbittorrent.exe'
    $diagExe = 'D:\Tools\qBittorrent-diag\qbittorrent.exe'
    $global:SyncPortsTestProcs = @(
        [pscustomobject]@{ Name = 'qbittorrent'; Id = 101; Path = $mainExe }
        [pscustomobject]@{ Name = 'qbittorrent'; Id = 202; Path = $diagExe }
    )
    $global:SyncPortsTestWebUiOwner = 101
    function Get-Process {
        param($Name, $Id, $ErrorAction)
        if ($Id) { return @($global:SyncPortsTestProcs | Where-Object { $_.Id -eq $Id }) }
        return $global:SyncPortsTestProcs
    }
    function Get-NetTCPConnection { param($State, $LocalPort, $ErrorAction) if ($LocalPort -eq 8080) { return [pscustomobject]@{ OwningProcess = $global:SyncPortsTestWebUiOwner } } }
    Assert-True ((@(Get-QbtProcess -AppPath $mainExe) | ForEach-Object { $_.Id }) -join ',' -eq '101') 'finds only the instance started from the given executable'
    Assert-True ((@(Get-QbtProcess -AppPath $mainExe.ToUpper()) | ForEach-Object { $_.Id }) -join ',' -eq '101') 'compares executable paths case-insensitively'
    Assert-True (@(Get-QbtProcess).Count -eq 2) 'without a path every qBittorrent is listed'
    Assert-True ((Resolve-QbtAppPath -QbtUrl 'http://localhost:8080') -eq $mainExe) 'the qBittorrent serving the Web UI is the one the watcher manages'
    $global:SyncPortsTestWebUiOwner = 999
    Assert-True ((Resolve-QbtAppPath -QbtUrl 'http://localhost:8080') -ne $diagExe) 'never picks the second instance when the Web UI is down'
    Assert-True ((Resolve-QbtAppPath -ConfiguredPath 'D:\qbt\qbittorrent.exe' -QbtUrl 'http://localhost:8080') -eq 'D:\qbt\qbittorrent.exe') 'QBT_APP_PATH wins'
    Assert-True ((@(Get-MainQbtProcess -Config ([pscustomobject]@{ QbtUrl = 'http://localhost:8080'; QbtAppPath = $mainExe })) | ForEach-Object { $_.Id }) -join ',' -eq '101') 'diagnostics look only at the main qBittorrent'
    Remove-Item Function:\Get-Process, Function:\Get-NetTCPConnection

    # --- Restart-Qbittorrent hook ---------------------------------------------------------------------
    $fakeQbt = Join-Path $testRoot 'qbittorrent.exe'
    Set-Content -LiteralPath $fakeQbt -Value ''
    $restartConfig = [pscustomobject]@{ QbtUrl = 'x'; QbtUser = 'u'; QbtPass = 'p'; LogPath = $config.LogPath; QbtAppPath = $fakeQbt }
    $global:SyncPortsTestRunning = $true
    $global:SyncPortsTestExits = $false
    function Get-QbtProcess { if ($global:SyncPortsTestRunning) { return @([pscustomobject]@{ Id = 4242; Name = 'qbittorrent' }) } return @() }
    function Invoke-QbtShutdown { param($QbtUrl, $Session) $global:SyncPortsTestCalls.Add('shutdown'); if ($global:SyncPortsTestExits) { $global:SyncPortsTestRunning = $false } }
    function Stop-QbtProcess { param($Process) $global:SyncPortsTestCalls.Add('force-close'); $global:SyncPortsTestRunning = $false }
    function Start-QbtAsUser { param($AppPath, $TaskName, [switch]$SkipTask) $global:SyncPortsTestCalls.Add('launch'); $global:SyncPortsTestRunning = $true; return 'task' }
    function Connect-Qbt { param($QbtUrl, $QbtUser, $QbtPass) return 'S2' }
    function Start-Sleep { param($Seconds, $Milliseconds) }
    $hook = { param($Processes) $global:SyncPortsTestCalls.Add("hook $(@($Processes)[0].Id)") }

    $global:SyncPortsTestCalls.Clear()
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S' -BeforeForceClose $hook
    Assert-Calls @('shutdown', 'hook 4242', 'force-close', 'launch') 'runs the hook on the hung process just before force-closing it'

    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestExits = $true
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S' -BeforeForceClose $hook
    Assert-Calls @('shutdown', 'launch') 'does not run the hook when qBittorrent exits normally'

    $global:SyncPortsTestCalls.Clear()
    $global:SyncPortsTestExits = $false
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S' -BeforeForceClose { throw 'dump failed' }
    Assert-True ($r.Success -and $r.Forced) 'a failing hook does not stop the restart'

    # With a second qBittorrent running from another folder, a hung restart force-closes only the main one.
    $global:SyncPortsTestProcs = @(
        [pscustomobject]@{ Name = 'qbittorrent'; Id = 101; Path = $fakeQbt }
        [pscustomobject]@{ Name = 'qbittorrent'; Id = 202; Path = $diagExe }
    )
    $global:SyncPortsTestRunningIds = @(101, 202)
    function Get-QbtProcess {
        param([string]$AppPath)
        return @($global:SyncPortsTestProcs | Where-Object { $global:SyncPortsTestRunningIds -contains $_.Id -and (-not $AppPath -or $_.Path -eq $AppPath) })
    }
    function Stop-QbtProcess {
        param($Process)
        $ids = @(@($Process) | ForEach-Object { $_.Id })
        $global:SyncPortsTestCalls.Add("force-close $($ids -join ',')")
        $global:SyncPortsTestRunningIds = @($global:SyncPortsTestRunningIds | Where-Object { $ids -notcontains $_ })
    }
    function Invoke-QbtShutdown { param($QbtUrl, $Session) $global:SyncPortsTestCalls.Add('shutdown') }
    function Start-QbtAsUser { param($AppPath, $TaskName, [switch]$SkipTask) $global:SyncPortsTestCalls.Add('launch'); $global:SyncPortsTestRunningIds += 101; return 'task' }
    $global:SyncPortsTestCalls.Clear()
    $r = Restart-Qbittorrent -Config $restartConfig -Session 'S'
    Assert-Calls @('shutdown', 'force-close 101', 'launch') 'a hung restart force-closes only the main qBittorrent'
    Assert-True ($r.Success -and $global:SyncPortsTestRunningIds -contains 202) 'the second qBittorrent keeps running'
    Remove-Item Function:\Start-Sleep
}
finally {
    Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like 'SyncPortsTest*' } | Remove-Event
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
Write-Host 'All diagnostics tests passed.'
exit 0
