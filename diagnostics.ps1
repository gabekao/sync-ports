# Diagnostics for the qBittorrent wedge after a Proton reconnect. Dot-sourced by watch-port.ps1 after
# sync-common.ps1. Each capture goes to its own folder under DIAG_DIR (default %LOCALAPPDATA%\sync-ports\diag),
# named yyyyMMdd-HHmmss-<kind>; only the newest DIAG_KEEP of those are kept.
#
# - Reconnect capture: when the ProtonVPN adapter changes, a packet capture of tunnel UDP and qBittorrent's port,
#   a timeline of qBittorrent's DHT nodes and connection status every 5 s, and the logs. The packet capture is
#   deleted if qBittorrent's DHT recovered.
# - Stall capture: before the watcher restarts a wedged qBittorrent, a packet capture on its port (all stack
#   components, so drops show where they happen) while DHT is restarted, before/after snapshots, a full dump
#   of the wedged process, another dump if its shutdown hangs, and the logs.
# Packet captures use pktmon and need administrator rights, which the scheduled task has.

$script:DiagCaptureStateName = "pktmon-active.json"
$script:WfpPacketDropAuditGuid = "{0CCE9225-69AE-11D9-BED3-505054503030}"

function New-DiagIncident {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[a-z][a-z-]*$')]
        [string]$Kind,
        [datetime]$Now = (Get-Date)
    )

    $root = $Config.DiagDir
    New-Item -ItemType Directory -Force -Path $root | Out-Null

    $baseName = "{0}-{1}" -f $Now.ToString("yyyyMMdd-HHmmss"), $Kind
    $path = Join-Path $root $baseName
    for ($i = 2; Test-Path -LiteralPath $path; $i++) {
        $path = Join-Path $root ("{0}-{1}" -f $baseName, $i)
    }
    New-Item -ItemType Directory -Path $path | Out-Null

    # Keep the newest DIAG_KEEP automatic folders; leave folders with any other name alone.
    $automatic = @(Get-ChildItem -LiteralPath $root -Directory |
        Where-Object { $_.Name -match '^\d{8}-\d{6}-[a-z][a-z-]*(-\d+)?$' } |
        Sort-Object Name -Descending)
    foreach ($old in @($automatic | Select-Object -Skip $Config.DiagKeep)) {
        if ($old.FullName -ne $path) {
            Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $path
}

function Get-DiagSetting {
    # A config value, or $null when the config object does not have it.
    param($Config, [string]$Name)

    if ($Config -and ($Config.PSObject.Properties.Name -contains $Name)) {
        return $Config.$Name
    }
    return $null
}

function Get-MainQbtProcess {
    # The qBittorrent the watcher manages, never a second instance started from another folder.
    param([Parameter(Mandatory = $true)] $Config)

    $path = Resolve-QbtAppPath -ConfiguredPath ([string](Get-DiagSetting -Config $Config -Name "QbtAppPath")) -QbtUrl ([string](Get-DiagSetting -Config $Config -Name "QbtUrl"))
    return @(Get-QbtProcess -AppPath $path)
}

function Get-DiagQbtTransferInfo {
    # transfer/info from the diagnostic qBittorrent (DIAG_QBT_URL), whose Web UI listens on localhost without a login.
    param([Parameter(Mandatory = $true)] [string]$Url)

    $webRequestParams = Get-QbtWebRequestParams
    $webRequestParams.TimeoutSec = 5
    $response = Invoke-WebRequest -Uri "$Url/api/v2/transfer/info" -Method GET -Headers @{ Referer = $Url } @webRequestParams
    return ("$($response.Content)" | ConvertFrom-Json)
}

function Write-DiagNote {
    # Appends a timestamped line to the capture's notes.txt.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    Add-Content -LiteralPath (Join-Path $Folder "notes.txt") -Value ("{0} {1}" -f (Get-Date).ToString("o"), $Message) -Encoding UTF8
}

function Get-ProtonAdapterState {
    # A one-line description of the VPN adapter, used to notice when Proton removes or recreates it.
    param([string]$Alias = "ProtonVPN")

    $adapter = Get-NetAdapter -Name $Alias -IncludeHidden -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $adapter) {
        return [pscustomobject]@{ Present = $false; IPv4 = $null; Signature = "missing" }
    }
    $addresses = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -ErrorAction SilentlyContinue |
        Sort-Object AddressFamily, IPAddress)
    $ipv4 = @($addresses | Where-Object { $_.AddressFamily -eq "IPv4" } | Select-Object -First 1)
    $signature = "{0}|if{1}|{2}|{3}|{4}" -f $adapter.Status, $adapter.ifIndex, $adapter.InterfaceGuid, $adapter.MediaConnectionState,
        (($addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ",")
    return [pscustomobject]@{
        Present = $true
        IPv4 = $(if ($ipv4.Count) { [string]$ipv4[0].IPAddress } else { $null })
        Signature = $signature
    }
}

function Save-DiagSnapshot {
    # Writes <Name>.txt: qBittorrent's view, its process, threads and sockets, the VPN adapter, routes and Proton.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        $Config,
        $Session,
        [string]$AdapterAlias = "ProtonVPN",
        $Extra
    )

    $text = New-Object System.Text.StringBuilder
    $addSection = {
        param([string]$Title, [scriptblock]$Block)
        [void]$text.AppendLine("===== $Title")
        try {
            [void]$text.AppendLine(((& $Block) | Out-String -Width 300).TrimEnd())
        }
        catch {
            [void]$text.AppendLine("failed: $($_.Exception.Message)")
        }
        [void]$text.AppendLine()
    }

    & $addSection "time" { (Get-Date).ToString("o") }
    if ($Extra) {
        & $addSection "watcher" { [pscustomobject]$Extra | Format-List }
    }
    if ($Session) {
        & $addSection "qBittorrent transfer/info" { Get-QbtTransferInfo -QbtUrl $Config.QbtUrl -Session $Session | Format-List }
        & $addSection "qBittorrent network preferences" {
            Get-QbtPreferences -QbtUrl $Config.QbtUrl -Session $Session | Select-Object listen_port, current_network_interface,
                current_interface_name, current_interface_address, dht, pex, lsd, upnp, random_port, bittorrent_protocol,
                dht_bootstrap_nodes, outgoing_ports_min, outgoing_ports_max, announce_ip, reannounce_when_address_changed,
                max_connec, max_connec_per_torrent, enable_multi_connections_from_same_ip | Format-List
        }
    }
    $diagQbtUrl = [string](Get-DiagSetting -Config $Config -Name "DiagQbtUrl")
    if ($diagQbtUrl) {
        & $addSection "diagnostic qBittorrent transfer/info ($diagQbtUrl)" { Get-DiagQbtTransferInfo -Url $diagQbtUrl | Format-List }
    }
    $qbt = @(Get-MainQbtProcess -Config $Config)
    & $addSection "qBittorrent process" { $qbt | Select-Object Id, StartTime, Responding, TotalProcessorTime, HandleCount, WorkingSet64, @{ n = "Threads"; e = { $_.Threads.Count } }, Path | Format-List }
    & $addSection "qBittorrent threads" { $qbt | ForEach-Object { $_.Threads } | Select-Object Id, ThreadState, WaitReason, PriorityLevel, TotalProcessorTime, StartTime | Format-Table -AutoSize }
    & $addSection "qBittorrent UDP endpoints" { $qbt | ForEach-Object { Get-NetUDPEndpoint -OwningProcess $_.Id -ErrorAction SilentlyContinue } | Select-Object LocalAddress, LocalPort, CreationTime | Format-Table -AutoSize }
    & $addSection "qBittorrent TCP connections" { $qbt | ForEach-Object { Get-NetTCPConnection -OwningProcess $_.Id -ErrorAction SilentlyContinue } | Select-Object LocalAddress, LocalPort, RemoteAddress, RemotePort, State, CreationTime | Sort-Object State, RemotePort | Format-Table -AutoSize }
    & $addSection "VPN adapters" { Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $AdapterAlias -or $_.InterfaceDescription -match 'WireGuard|Wintun|TAP|Proton' } | Select-Object Name, InterfaceDescription, ifIndex, Status, MediaConnectionState, InterfaceGuid, NetLuid, MtuSize | Format-List }
    & $addSection "VPN adapter addresses" { Get-NetIPAddress -InterfaceAlias $AdapterAlias -ErrorAction Stop | Select-Object AddressFamily, IPAddress, PrefixLength, AddressState, PrefixOrigin, SkipAsSource | Format-Table -AutoSize }
    & $addSection "VPN adapter IP interfaces" { Get-NetIPInterface -InterfaceAlias $AdapterAlias -ErrorAction Stop | Select-Object AddressFamily, ConnectionState, InterfaceMetric, NlMtu, Dhcp, Forwarding, WeakHostSend, WeakHostReceive | Format-Table -AutoSize }
    & $addSection "default routes" { Get-NetRoute -DestinationPrefix "0.0.0.0/0", "0.0.0.0/1", "128.0.0.0/1", "::/0", "::/1", "8000::/1" -ErrorAction SilentlyContinue | Select-Object DestinationPrefix, InterfaceAlias, ifIndex, NextHop, RouteMetric, Store | Format-Table -AutoSize }
    & $addSection "connection profiles" { Get-NetConnectionProfile -ErrorAction SilentlyContinue | Select-Object InterfaceAlias, NetworkCategory, IPv4Connectivity, IPv6Connectivity | Format-Table -AutoSize }
    & $addSection "excluded port ranges" { & netsh.exe interface ipv4 show excludedportrange protocol=udp; & netsh.exe interface ipv4 show excludedportrange protocol=tcp }
    & $addSection "Proton services and client" {
        Get-Service -Name "ProtonVPN*" -ErrorAction SilentlyContinue | Select-Object Name, Status, StartType | Format-Table -AutoSize
        Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "ProtonVPN*" } | Select-Object Name, Id, StartTime | Format-Table -AutoSize
    }

    Set-Content -LiteralPath (Join-Path $Folder "$Name.txt") -Value $text.ToString() -Encoding UTF8
}

function Get-ProtonServiceLogDir {
    $service = Get-CimInstance Win32_Service -Filter "Name='ProtonVPN Service'" -ErrorAction SilentlyContinue
    if (-not $service -or -not $service.PathName) {
        return $null
    }
    $exe = ([string]$service.PathName).Trim().Trim('"')
    $quote = $exe.IndexOf('"')
    if ($quote -gt 0) {
        $exe = $exe.Substring(0, $quote)
    }
    $dir = Join-Path (Split-Path -Path $exe -Parent) "ServiceData\Logs"
    if (Test-Path -LiteralPath $dir) {
        return $dir
    }
    return $null
}

function Copy-DiagLogs {
    # Proton's client and service logs (both rotate within hours), recent qBittorrent logs, recent files from
    # DIAG_EXTRA_LOG_DIRS (the diagnostic qBittorrent build), and the end of the watcher log.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        [Parameter(Mandatory = $true)]
        $Config,
        [string]$QbtLogDir = (Join-Path $env:LOCALAPPDATA "qBittorrent\logs"),
        [int]$RecentHours = 6
    )

    $target = Join-Path $Folder "logs"
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    $since = (Get-Date).AddHours(-$RecentHours)
    $copies = New-Object System.Collections.Generic.List[object]

    $protonClientDir = Split-Path -Path $Config.ProtonVpnLogPath -Parent
    foreach ($file in @(Get-ChildItem -LiteralPath $protonClientDir -Filter "client-logs*.txt" -File -ErrorAction SilentlyContinue)) {
        $copies.Add(@{ Source = $file.FullName; Name = "proton-client-$($file.Name)" })
    }
    $serviceDir = Get-ProtonServiceLogDir
    if ($serviceDir) {
        foreach ($file in @(Get-ChildItem -LiteralPath $serviceDir -Filter "service-logs*.txt" -File -ErrorAction SilentlyContinue)) {
            $copies.Add(@{ Source = $file.FullName; Name = "proton-service-$($file.Name)" })
        }
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $QbtLogDir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since })) {
        $copies.Add(@{ Source = $file.FullName; Name = "qbittorrent-$($file.Name)" })
    }
    $extraIndex = 0
    foreach ($dir in @($Config.DiagExtraLogDirs)) {
        $extraIndex++
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since })) {
            $copies.Add(@{ Source = $file.FullName; Name = "extra$extraIndex-$($file.Name)" })
        }
    }

    foreach ($copy in $copies) {
        try {
            # Proton and qBittorrent keep their current log open; read it shared instead of Copy-Item.
            $in = [System.IO.File]::Open($copy.Source, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
            try {
                $out = [System.IO.File]::Create((Join-Path $target $copy.Name))
                try {
                    $in.CopyTo($out)
                }
                finally {
                    $out.Dispose()
                }
            }
            finally {
                $in.Dispose()
            }
        }
        catch {
            Write-DiagNote -Folder $Folder -Message "could not copy $($copy.Source): $($_.Exception.Message)"
        }
    }

    if ($Config.LogPath -and (Test-Path -LiteralPath $Config.LogPath)) {
        Get-Content -LiteralPath $Config.LogPath -Tail 1000 | Set-Content -LiteralPath (Join-Path $target "watch.log") -Encoding UTF8
    }
}

function Invoke-Pktmon {
    # Runs pktmon and records the command and its output in the capture's pktmon.log.
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [string]$LogFile
    )

    $output = (& pktmon.exe @Arguments 2>&1 | Out-String)
    $exitCode = $LASTEXITCODE
    if ($LogFile) {
        Add-Content -LiteralPath $LogFile -Value ("> pktmon {0}  (exit {1})`r`n{2}" -f ($Arguments -join " "), $exitCode, $output.TrimEnd()) -Encoding UTF8
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function Get-PktmonFilterNames {
    # Filter names from `pktmon filter list` rows ("<n> <name> ..."); ignores headers and "no filters" text.
    param([string]$Output)

    $names = @()
    foreach ($line in ("$Output" -split "`r?`n")) {
        if ($line -match '^\s*\d+\s+(\S+)') {
            $names += $Matches[1]
        }
    }
    return $names
}

function Get-DiagCaptureStatePath {
    param([Parameter(Mandatory = $true)] $Config)
    return (Join-Path $Config.DiagDir $script:DiagCaptureStateName)
}

function Start-DiagPacketCapture {
    # Starts a pktmon capture into <Folder>\<Name>.etl. Filters are hashtables with any of Port, IP and Protocol;
    # a packet is captured when it matches every condition of at least one filter. Never touches a capture or
    # filters that Sync Ports did not create.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [hashtable[]]$Filters,
        [ValidateSet("all", "nics")]
        [string]$Components = "all",
        [int]$FileSizeMB = 256
    )

    $result = [pscustomobject]@{ Started = $false; Folder = $Folder; Name = $Name; EtlPath = $null; Message = $null; StartedAt = $null }
    if (-not (Test-IsElevated)) {
        $result.Message = "packet capture needs administrator rights"
        return $result
    }
    $statePath = Get-DiagCaptureStatePath -Config $Config
    if (Test-Path -LiteralPath $statePath) {
        $result.Message = "another Sync Ports packet capture is running"
        return $result
    }

    $log = Join-Path $Folder "pktmon.log"
    $list = Invoke-Pktmon -Arguments @("filter", "list") -LogFile $log
    $foreign = @(Get-PktmonFilterNames -Output $list.Output | Where-Object { $_ -notlike "SyncPorts*" })
    if ($foreign.Count) {
        $result.Message = "pktmon has filters Sync Ports did not add ($($foreign -join ', ')), so it was left alone"
        return $result
    }
    [void](Invoke-Pktmon -Arguments @("filter", "remove") -LogFile $log)

    $index = 0
    foreach ($filter in $Filters) {
        $index++
        $arguments = @("filter", "add", "SyncPorts$index")
        # Index access: under strict mode a missing key read with a dot is an error.
        if ($filter["Protocol"]) { $arguments += @("-t", [string]$filter["Protocol"]) }
        if ($filter["IP"]) { $arguments += @("-i", [string]$filter["IP"]) }
        if ($filter["Port"]) { $arguments += @("-p", [string]$filter["Port"]) }
        $added = Invoke-Pktmon -Arguments $arguments -LogFile $log
        if ($added.ExitCode -ne 0) {
            [void](Invoke-Pktmon -Arguments @("filter", "remove") -LogFile $log)
            $result.Message = "pktmon filter add failed (exit $($added.ExitCode))"
            return $result
        }
    }

    $etl = Join-Path $Folder "$Name.etl"
    $started = Invoke-Pktmon -Arguments @("start", "--capture", "--comp", $Components, "--pkt-size", "128",
        "--file-name", $etl, "--file-size", "$FileSizeMB", "--log-mode", "circular") -LogFile $log
    if ($started.ExitCode -ne 0) {
        [void](Invoke-Pktmon -Arguments @("filter", "remove") -LogFile $log)
        $result.Message = "pktmon start failed (exit $($started.ExitCode)); see pktmon.log"
        return $result
    }

    $result.Started = $true
    $result.EtlPath = $etl
    $result.StartedAt = Get-Date
    @{ folder = $Folder; name = $Name; etl = $etl; startedAt = $result.StartedAt.ToString("o") } |
        ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
    return $result
}

function Stop-DiagPacketCapture {
    # Saves pktmon's counters (with drop reasons), stops the capture, removes the filters, and converts the log
    # to <Name>.pcapng and <Name>-drops.pcapng for Wireshark. Returns a one-line summary.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        $Capture
    )

    if (-not $Capture -or -not $Capture.Started) {
        return $null
    }
    $log = Join-Path $Capture.Folder "pktmon.log"
    $counters = Invoke-Pktmon -Arguments @("counters", "--json")
    Set-Content -LiteralPath (Join-Path $Capture.Folder "$($Capture.Name)-counters.json") -Value $counters.Output -Encoding UTF8
    [void](Invoke-Pktmon -Arguments @("stop") -LogFile $log)
    [void](Invoke-Pktmon -Arguments @("filter", "remove") -LogFile $log)
    Remove-Item -LiteralPath (Get-DiagCaptureStatePath -Config $Config) -Force -ErrorAction SilentlyContinue

    $pcap = Join-Path $Capture.Folder "$($Capture.Name).pcapng"
    [void](Invoke-Pktmon -Arguments @("etl2pcap", $Capture.EtlPath, "--out", $pcap) -LogFile $log)
    [void](Invoke-Pktmon -Arguments @("etl2pcap", $Capture.EtlPath, "--drop-only", "--out", (Join-Path $Capture.Folder "$($Capture.Name)-drops.pcapng")) -LogFile $log)

    $size = $(if (Test-Path -LiteralPath $Capture.EtlPath) { [math]::Round((Get-Item -LiteralPath $Capture.EtlPath).Length / 1MB, 1) } else { 0 })
    return "packet capture '$($Capture.Name)' stopped ($size MB)"
}

function Test-DiagPacketCapture {
    # A 2-second capture at watcher start, so a pktmon problem shows up in the log then rather than when a
    # capture is needed. Returns $null when it works, otherwise the reason.
    param([Parameter(Mandatory = $true)] $Config)

    $folder = Join-Path $Config.DiagDir "selftest"
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    try {
        $capture = Start-DiagPacketCapture -Config $Config -Folder $folder -Name "selftest" -Filters @(@{ Port = 9 }) -Components "nics" -FileSizeMB 8
        if (-not $capture.Started) {
            return $capture.Message
        }
        Start-Sleep -Seconds 2
        [void](Stop-DiagPacketCapture -Config $Config -Capture $capture)
        if (-not (Test-Path -LiteralPath $capture.EtlPath)) {
            return "pktmon wrote no capture file; see pktmon.log"
        }
        return $null
    }
    finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Clear-StaleDiagCapture {
    # A watcher that stopped mid-capture leaves pktmon running; stop it and remove Sync Ports' filters.
    param([Parameter(Mandatory = $true)] $Config)

    $statePath = Get-DiagCaptureStatePath -Config $Config
    if (-not (Test-Path -LiteralPath $statePath)) {
        return $false
    }
    $folder = $null
    try {
        $folder = (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json).folder
    }
    catch {
        $folder = $null
    }
    $log = $(if ($folder -and (Test-Path -LiteralPath $folder)) { Join-Path $folder "pktmon.log" } else { $null })
    if (Test-IsElevated) {
        [void](Invoke-Pktmon -Arguments @("stop") -LogFile $log)
        [void](Invoke-Pktmon -Arguments @("filter", "remove") -LogFile $log)
    }
    Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
    return $true
}

function Add-NativeDumpType {
    if ("SyncPorts.NativeDump" -as [type]) {
        return
    }
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace SyncPorts
{
    public static class NativeDump
    {
        [DllImport("dbghelp.dll", SetLastError = true)]
        static extern bool MiniDumpWriteDump(IntPtr hProcess, uint processId, SafeFileHandle hFile, uint dumpType,
            IntPtr exceptionParam, IntPtr userStreamParam, IntPtr callbackParam);

        public static void Write(System.Diagnostics.Process process, string path, uint dumpType)
        {
            using (var stream = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            {
                if (!MiniDumpWriteDump(process.Handle, (uint)process.Id, stream.SafeFileHandle, dumpType,
                    IntPtr.Zero, IntPtr.Zero, IntPtr.Zero))
                {
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                }
            }
        }
    }
}
"@
}

function Save-ProcessDump {
    # Writes a dump with every thread's stack, the heaps and other private memory, handles and the memory map:
    # enough to see what each thread waits on. It leaves out memory-mapped files, because libtorrent 2 maps the
    # torrent data it reads and a full-memory dump could reach many gigabytes. The dump still holds the Web UI
    # login and other private data, so keep it private.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId,
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    Add-NativeDumpType
    $process = Get-Process -Id $ProcessId -ErrorAction Stop
    # WithDataSegs | WithHandleData | WithUnloadedModules | WithIndirectlyReferencedMemory | WithProcessThreadData
    # | WithPrivateReadWriteMemory | WithFullMemoryInfo | WithThreadInfo | IgnoreInaccessibleMemory
    [SyncPorts.NativeDump]::Write($process, $Path, 0x21B65)
    return (Get-Item -LiteralPath $Path).Length
}

function Enable-WfpDropAudit {
    # Turns on auditing of packets dropped by Windows Filtering Platform (Security log events 5152/5157) and
    # returns the previous setting so it can be restored. Only used when DIAG_WFP_AUDIT=true.
    $previous = (& auditpol.exe /get "/subcategory:$($script:WfpPacketDropAuditGuid)" /r 2>&1 | ConvertFrom-Csv | Select-Object -First 1)
    $setting = ""
    if ($previous -and ($previous.PSObject.Properties.Name -contains "Inclusion Setting")) {
        $setting = [string]$previous.'Inclusion Setting'
    }
    & auditpol.exe /set "/subcategory:$($script:WfpPacketDropAuditGuid)" /success:enable /failure:enable | Out-Null
    return $setting
}

function Restore-WfpDropAudit {
    param([string]$Previous)

    $success = $(if ($Previous -match "Success") { "enable" } else { "disable" })
    $failure = $(if ($Previous -match "Failure") { "enable" } else { "disable" })
    & auditpol.exe /set "/subcategory:$($script:WfpPacketDropAuditGuid)" "/success:$success" "/failure:$failure" | Out-Null
}

function Save-WfpDropEvents {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        [Parameter(Mandatory = $true)]
        [datetime]$Since
    )

    $events = @(Get-WinEvent -FilterHashtable @{ LogName = "Security"; Id = 5152, 5157; StartTime = $Since } -MaxEvents 20000 -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match "qbittorrent" })
    $events | Select-Object TimeCreated, Id, Message | Format-List | Out-String -Width 300 |
        Set-Content -LiteralPath (Join-Path $Folder "wfp-drops.txt") -Encoding UTF8
    return $events.Count
}

function Add-DiagTimelineSample {
    # Appends one row to timeline.csv: qBittorrent's DHT nodes, connection status and external IP, the adapter
    # state and Proton's forwarded port.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Folder,
        $Config,
        $Session,
        $AdapterState,
        $ProtonPortStatus
    )

    $row = [ordered]@{
        time = (Get-Date).ToString("o")
        connection_status = $null
        dht_nodes = $null
        external_ipv4 = $null
        diag_connection_status = $null
        diag_dht_nodes = $null
        diag_external_ipv4 = $null
        adapter = $(if ($AdapterState) { $AdapterState.Signature } else { $null })
        proton_port = $(if ($ProtonPortStatus) { "$($ProtonPortStatus.State):$($ProtonPortStatus.Port)" } else { $null })
        error = $null
    }
    if ($Session) {
        try {
            $info = Get-QbtTransferInfo -QbtUrl $Config.QbtUrl -Session $Session
            $row.connection_status = $info.connection_status
            $row.dht_nodes = $info.dht_nodes
            $row.external_ipv4 = $(if ($info.PSObject.Properties.Name -contains "last_external_address_v4") { $info.last_external_address_v4 } else { $null })
        }
        catch {
            $row.error = $_.Exception.Message
        }
    }
    # The diagnostic qBittorrent, side by side: does it get stuck at the same reconnect?
    $diagQbtUrl = [string](Get-DiagSetting -Config $Config -Name "DiagQbtUrl")
    if ($diagQbtUrl) {
        try {
            $diagInfo = Get-DiagQbtTransferInfo -Url $diagQbtUrl
            $row.diag_connection_status = $diagInfo.connection_status
            $row.diag_dht_nodes = $diagInfo.dht_nodes
            $row.diag_external_ipv4 = $(if ($diagInfo.PSObject.Properties.Name -contains "last_external_address_v4") { $diagInfo.last_external_address_v4 } else { $null })
        }
        catch {
            $row.diag_connection_status = "unreachable"
        }
    }
    $path = Join-Path $Folder "timeline.csv"
    # Windows PowerShell 5.1 adds a type line unless told not to; PowerShell 7 warns that the switch is obsolete.
    $csvParams = @{}
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $csvParams.NoTypeInformation = $true
    }
    $line = [pscustomobject]$row | ConvertTo-Csv @csvParams
    if (Test-Path -LiteralPath $path) {
        Add-Content -LiteralPath $path -Value $line[1] -Encoding UTF8
    }
    else {
        Set-Content -LiteralPath $path -Value $line -Encoding UTF8
    }
    return [pscustomobject]$row
}

function Invoke-StallDiagnostics {
    # Run before restarting a wedged qBittorrent. Returns the capture folder.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        [Parameter(Mandatory = $true)]
        $Session,
        [Parameter(Mandatory = $true)]
        [int]$ListenPort,
        [string]$AdapterAlias = "ProtonVPN",
        $Extra,
        [int]$CaptureSeconds = 30
    )

    $folder = New-DiagIncident -Config $Config -Kind "qbt-stall"
    Write-DiagNote -Folder $folder -Message "qBittorrent stalled; capturing before restarting it."
    Save-DiagSnapshot -Folder $folder -Name "1-stalled" -Config $Config -Session $Session -AdapterAlias $AdapterAlias -Extra $Extra

    # All components, so pktmon records where along the stack a packet is dropped.
    $capture = Start-DiagPacketCapture -Config $Config -Folder $folder -Name "stall" -Filters @(@{ Port = $ListenPort }) -Components "all" -FileSizeMB 256
    if (-not $capture.Started) {
        Write-DiagNote -Folder $folder -Message "no packet capture: $($capture.Message)"
    }
    $wfpPrevious = $null
    $wfpSince = Get-Date
    if ($Config.DiagWfpAudit -and (Test-IsElevated)) {
        $wfpPrevious = Enable-WfpDropAudit
    }

    try {
        # Restart DHT so the capture shows bootstrap queries leaving and whether any answer comes back.
        Send-QbtPreferences -QbtUrl $Config.QbtUrl -Session $Session -Preferences @{ dht = $false }
        Start-Sleep -Seconds 2
        Send-QbtPreferences -QbtUrl $Config.QbtUrl -Session $Session -Preferences @{ dht = $true }
        Write-DiagNote -Folder $folder -Message "DHT turned off and on."
    }
    catch {
        Write-DiagNote -Folder $folder -Message "could not restart DHT: $($_.Exception.Message)"
    }
    for ($elapsed = 0; $elapsed -lt $CaptureSeconds; $elapsed += 5) {
        [void](Add-DiagTimelineSample -Folder $folder -Config $Config -Session $Session)
        Start-Sleep -Seconds 5
    }
    [void](Add-DiagTimelineSample -Folder $folder -Config $Config -Session $Session)

    $stopped = Stop-DiagPacketCapture -Config $Config -Capture $capture
    if ($stopped) {
        Write-DiagNote -Folder $folder -Message $stopped
    }
    if ($null -ne $wfpPrevious) {
        Restore-WfpDropAudit -Previous $wfpPrevious
        Write-DiagNote -Folder $folder -Message "$(Save-WfpDropEvents -Folder $folder -Since $wfpSince) WFP drop events for qBittorrent."
    }

    Save-DiagSnapshot -Folder $folder -Name "2-after-dht-restart" -Config $Config -Session $Session -AdapterAlias $AdapterAlias
    if ($Config.DiagDump) {
        $qbt = @(Get-MainQbtProcess -Config $Config) | Select-Object -First 1
        if ($qbt) {
            try {
                $bytes = Save-ProcessDump -ProcessId $qbt.Id -Path (Join-Path $folder "qbittorrent-stalled.dmp")
                Write-DiagNote -Folder $folder -Message "dumped qBittorrent ($([math]::Round($bytes / 1MB)) MB)."
            }
            catch {
                Write-DiagNote -Folder $folder -Message "could not dump qBittorrent: $($_.Exception.Message)"
            }
        }
    }
    Copy-DiagLogs -Folder $folder -Config $Config
    return $folder
}
