Set-StrictMode -Version Latest

function Get-SyncConfig {
    [CmdletBinding()]
    param(
        [string]$ScriptRoot = $PSScriptRoot
    )

    $envPath = Join-Path $ScriptRoot ".env"
    $envFromFile = @{}

    if (Test-Path -LiteralPath $envPath) {
        foreach ($rawLine in Get-Content -LiteralPath $envPath) {
            $line = "$rawLine".Trim()
            if (-not $line -or $line.StartsWith("#")) {
                continue
            }

            $idx = $line.IndexOf("=")
            if ($idx -lt 1) {
                continue
            }

            $key = $line.Substring(0, $idx).Trim()
            $value = $line.Substring($idx + 1).Trim()

            if (($value.StartsWith("'") -and $value.EndsWith("'")) -or ($value.StartsWith('"') -and $value.EndsWith('"'))) {
                $value = $value.Substring(1, $value.Length - 2)
            }

            $envFromFile[$key] = $value
        }
    }

    function Resolve-ConfigValue {
        param(
            [string]$Name,
            [string]$Default
        )

        $processValue = [Environment]::GetEnvironmentVariable($Name, "Process")
        if (-not [string]::IsNullOrWhiteSpace($processValue)) {
            return $processValue
        }

        if ($envFromFile.ContainsKey($Name) -and -not [string]::IsNullOrWhiteSpace($envFromFile[$Name])) {
            return $envFromFile[$Name]
        }

        return $Default
    }

    function Resolve-IntValue {
        param(
            [string]$Name,
            [int]$Default,
            [int]$Minimum
        )

        $raw = Resolve-ConfigValue -Name $Name -Default "$Default"
        $parsed = 0
        if (-not [int]::TryParse($raw, [ref]$parsed) -or $parsed -lt $Minimum) {
            throw "$Name must be an integer greater than or equal to $Minimum."
        }
        return $parsed
    }

    $qbtUrl = Resolve-ConfigValue -Name "QBT_URL" -Default "http://localhost:8080"
    $qbtUser = Resolve-ConfigValue -Name "QBT_USER" -Default ""
    $qbtPass = Resolve-ConfigValue -Name "QBT_PASS" -Default ""
    $defaultProtonVpnLogPath = Join-Path $env:LocalAppData "Proton\Proton VPN\Logs\client-logs.txt"
    $protonVpnLogPath = Resolve-ConfigValue -Name "PROTONVPN_LOG_PATH" -Default $defaultProtonVpnLogPath
    $protonAppPath = Resolve-ConfigValue -Name "PROTON_APP_PATH" -Default ""
    $protonServiceNamesRaw = Resolve-ConfigValue -Name "PROTON_SERVICE_NAMES" -Default "ProtonVPN Service"
    $defaultLogPath = Join-Path $env:LocalAppData "sync-ports\watch.log"
    $logPath = Resolve-ConfigValue -Name "SYNC_LOG_PATH" -Default $defaultLogPath
    $defaultStatusPath = Join-Path $env:LocalAppData "sync-ports\watch-status.json"
    $statusPath = Resolve-ConfigValue -Name "SYNC_STATUS_PATH" -Default $defaultStatusPath

    function Resolve-BoolValue {
        param(
            [string]$Name,
            [bool]$Default
        )

        $raw = Resolve-ConfigValue -Name $Name -Default $(if ($Default) { "true" } else { "false" })
        switch -Regex ($raw.Trim()) {
            "^(1|true|yes|on)$" { return $true }
            "^(0|false|no|off)$" { return $false }
        }
        throw "$Name must be true or false."
    }

    $heartbeatIntervalSeconds = Resolve-IntValue -Name "SYNC_HEARTBEAT_SECONDS" -Default 300 -Minimum 5
    # Fallback re-read of the Proton log, which also re-evaluates port staleness. File-change events
    # trigger a read whenever Proton writes.
    $pollIntervalSeconds = Resolve-IntValue -Name "SYNC_POLL_SECONDS" -Default 30 -Minimum 1
    $qbtPollIntervalSeconds = Resolve-IntValue -Name "QBT_POLL_SECONDS" -Default 15 -Minimum 5
    $protonPortStaleSeconds = Resolve-IntValue -Name "PROTON_PORT_STALE_SECONDS" -Default 180 -Minimum 1
    $firewallGraceSeconds = Resolve-IntValue -Name "QBT_FIREWALL_GRACE_SECONDS" -Default 180 -Minimum 10
    $reconnectCooldownSeconds = Resolve-IntValue -Name "RECONNECT_COOLDOWN_SECONDS" -Default 300 -Minimum 30
    $bindRetryCooldownSeconds = Resolve-IntValue -Name "BIND_RETRY_COOLDOWN_SECONDS" -Default 600 -Minimum 60
    # A healthy qBittorrent finds DHT nodes within seconds, even right after a port change.
    $qbtStallGraceSeconds = Resolve-IntValue -Name "QBT_STALL_GRACE_SECONDS" -Default 180 -Minimum 60
    $qbtRestartCooldownSeconds = Resolve-IntValue -Name "QBT_RESTART_COOLDOWN_SECONDS" -Default 1800 -Minimum 300

    $qbtDisableUpnp = Resolve-BoolValue -Name "QBT_DISABLE_UPNP" -Default $true
    $autoReconnect = Resolve-BoolValue -Name "PROTON_AUTO_RECONNECT" -Default $true
    $winnatAutoRestart = Resolve-BoolValue -Name "WINNAT_AUTO_RESTART" -Default $true
    $qbtAutoRestart = Resolve-BoolValue -Name "QBT_AUTO_RESTART" -Default $true
    $qbtAppPath = ([string](Resolve-ConfigValue -Name "QBT_APP_PATH" -Default "")).Trim()

    # Diagnostics captured when the Proton adapter changes and before a stalled qBittorrent is restarted.
    $diagEnabled = Resolve-BoolValue -Name "DIAG_ENABLED" -Default $true
    $diagReconnectCapture = Resolve-BoolValue -Name "DIAG_RECONNECT_CAPTURE" -Default $true
    $diagDump = Resolve-BoolValue -Name "DIAG_DUMP" -Default $true
    $diagWfpAudit = Resolve-BoolValue -Name "DIAG_WFP_AUDIT" -Default $false
    $diagKeep = Resolve-IntValue -Name "DIAG_KEEP" -Default 10 -Minimum 1
    $diagDir = Resolve-ConfigValue -Name "DIAG_DIR" -Default (Join-Path $env:LocalAppData "sync-ports\diag")
    $diagExtraLogDirs = @(([string](Resolve-ConfigValue -Name "DIAG_EXTRA_LOG_DIRS" -Default "")) -split ";" |
        ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # Web UI of a second, diagnostic qBittorrent (localhost, no login), recorded next to the main one.
    $diagQbtUrl = ([string](Resolve-ConfigValue -Name "DIAG_QBT_URL" -Default "")).Trim().TrimEnd("/")

    $qbtBindAddress = ([string](Resolve-ConfigValue -Name "QBT_BIND_ADDRESS" -Default "")).Trim()
    if ($qbtBindAddress) {
        $parsedAddress = $null
        if (-not [System.Net.IPAddress]::TryParse($qbtBindAddress, [ref]$parsedAddress) -or
            $parsedAddress.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
            throw "QBT_BIND_ADDRESS must be an IPv4 address."
        }
    }

    $protonServiceNames = @($protonServiceNamesRaw -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($protonServiceNames.Count -eq 0) {
        throw "PROTON_SERVICE_NAMES must list at least one Windows service name (comma-separated)."
    }

    if ([string]::IsNullOrWhiteSpace($qbtUser) -or [string]::IsNullOrWhiteSpace($qbtPass)) {
        throw "Missing qBittorrent credentials. Set QBT_USER and QBT_PASS in process env or .env."
    }

    return [pscustomobject]@{
        QbtUrl = $qbtUrl.TrimEnd("/")
        QbtUser = $qbtUser
        QbtPass = $qbtPass
        ProtonVpnLogPath = $protonVpnLogPath
        ProtonAppPath = $protonAppPath
        ProtonServiceNames = $protonServiceNames
        LogPath = $logPath
        StatusPath = $statusPath
        HeartbeatIntervalSeconds = $heartbeatIntervalSeconds
        PollIntervalSeconds = $pollIntervalSeconds
        QbtPollIntervalSeconds = $qbtPollIntervalSeconds
        ProtonPortStaleSeconds = $protonPortStaleSeconds
        FirewallGraceSeconds = $firewallGraceSeconds
        ReconnectCooldownSeconds = $reconnectCooldownSeconds
        BindRetryCooldownSeconds = $bindRetryCooldownSeconds
        QbtDisableUpnp = $qbtDisableUpnp
        AutoReconnect = $autoReconnect
        WinnatAutoRestart = $winnatAutoRestart
        QbtBindAddress = $qbtBindAddress
        QbtAutoRestart = $qbtAutoRestart
        QbtStallGraceSeconds = $qbtStallGraceSeconds
        QbtRestartCooldownSeconds = $qbtRestartCooldownSeconds
        QbtAppPath = $qbtAppPath
        DiagEnabled = $diagEnabled
        DiagReconnectCapture = $diagReconnectCapture
        DiagDump = $diagDump
        DiagWfpAudit = $diagWfpAudit
        DiagKeep = $diagKeep
        DiagDir = $diagDir
        DiagExtraLogDirs = $diagExtraLogDirs
        DiagQbtUrl = $diagQbtUrl
    }
}

function Ensure-DirectoryForFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $directory = Split-Path -Path $FilePath -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -Path $directory -ItemType Directory -Force | Out-Null
    }
}

function Write-SyncLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [string]$Level = "INFO",
        [string]$LogPath
    )

    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "$timestamp [$Level] $Message"

    Write-Host $line

    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        Ensure-DirectoryForFile -FilePath $LogPath
        Add-Content -LiteralPath $LogPath -Value $line
    }
}

function Write-SyncStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StatusPath,
        [Parameter(Mandatory = $true)]
        [hashtable]$Status
    )

    Ensure-DirectoryForFile -FilePath $StatusPath
    $Status | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StatusPath
}

function ConvertTo-SyncTimestamp {
    # PowerShell 7's ConvertFrom-Json turns ISO 8601 strings into [datetime]; passing that to
    # [datetimeoffset]::Parse() round-trips through a culture string and drops sub-second precision.
    param(
        [AllowNull()]
        $Value
    )

    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [datetimeoffset]) {
        return $Value
    }
    if ($Value -is [datetime]) {
        return [datetimeoffset]$Value
    }
    return [datetimeoffset]::Parse("$Value", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-IsNumericPort {
    param(
        [AllowNull()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }

    return $Value.Trim() -match "^\d+$"
}

function Get-ProtonPortHint {
    return "Waiting for a Proton VPN forwarded port. Enable Proton VPN port forwarding on a paid plan, connect to a P2P server, and turn on port forwarding in the Proton VPN app."
}

function Get-ProtonForwardPortStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LogPath,
        [int]$StaleSeconds = 180,
        [int]$TailLines = 500
    )

    if (-not (Test-Path -LiteralPath $LogPath)) {
        return [pscustomobject]@{
            Port = $null
            State = "missing-log"
            Message = "$(Get-ProtonPortHint) Proton VPN log was not found at '$LogPath'."
            LineTimestamp = $null
            AgeSeconds = $null
        }
    }

    $linePattern = "^(?<timestamp>\d{4}-\d{2}-\d{2}T[^\s|]+)\s+\|\s+.*?\bPort pair\s+(?<publicPort>\d+)->(?<localPort>\d+)\b"
    $now = [datetimeoffset]::UtcNow
    $latest = $null

    foreach ($line in Get-Content -LiteralPath $LogPath -Tail $TailLines -ErrorAction Stop) {
        $match = [regex]::Match("$line", $linePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) {
            continue
        }

        $publicPort = $match.Groups["publicPort"].Value
        $localPort = $match.Groups["localPort"].Value
        if ($publicPort -ne $localPort) {
            continue
        }

        try {
            $lineTimestamp = [datetimeoffset]::Parse($match.Groups["timestamp"].Value, [System.Globalization.CultureInfo]::InvariantCulture)
        }
        catch {
            continue
        }

        if (-not $latest -or $lineTimestamp -gt $latest.LineTimestamp) {
            $latest = [pscustomobject]@{
                Port = $publicPort
                LineTimestamp = $lineTimestamp
            }
        }
    }

    if (-not $latest) {
        return [pscustomobject]@{
            Port = $null
            State = "no-port"
            Message = "$(Get-ProtonPortHint) No Proton port-forward log entry was found in the last $TailLines lines."
            LineTimestamp = $null
            AgeSeconds = $null
        }
    }

    $ageSeconds = [math]::Round(($now - $latest.LineTimestamp.ToUniversalTime()).TotalSeconds, 1)
    if ($ageSeconds -gt $StaleSeconds) {
        return [pscustomobject]@{
            Port = $null
            State = "stale-port"
            Message = "$(Get-ProtonPortHint) Latest Proton forwarded port $($latest.Port) is stale ($ageSeconds seconds old)."
            LineTimestamp = $latest.LineTimestamp.ToString("o")
            AgeSeconds = $ageSeconds
        }
    }

    return [pscustomobject]@{
        Port = $latest.Port
        State = "active"
        Message = "Active Proton forwarded port $($latest.Port)."
        LineTimestamp = $latest.LineTimestamp.ToString("o")
        AgeSeconds = $ageSeconds
    }
}

function Get-ProtonForwardPort {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LogPath,
        [int]$StaleSeconds = 180,
        [int]$RetryCount = 1,
        [int]$RetryDelaySeconds = 3
    )

    for ($attempt = 0; $attempt -le $RetryCount; $attempt++) {
        $status = Get-ProtonForwardPortStatus -LogPath $LogPath -StaleSeconds $StaleSeconds

        if (Test-IsNumericPort -Value $status.Port) {
            return $status.Port
        }

        if ($attempt -lt $RetryCount) {
            Start-Sleep -Seconds $RetryDelaySeconds
        }
    }

    return $null
}

function Test-IsElevated {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ProtonClientRunning {
    # The Proton VPN UI client (front-end), as opposed to the tunnel/connection services.
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "ProtonVPN*" -and $_.Name -notlike "*Service*" -and $_.Name -notlike "*WireGuard*"
    })
    return ($procs.Count -gt 0)
}

function Restart-ProtonConnection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ServiceNames,
        [string]$ProtonAppPath,
        [string]$LogPath
    )

    if (-not (Test-IsElevated)) {
        Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Cannot restart Proton services without elevation; skipping reconnect. Re-run install-task.ps1 so the scheduled task runs with highest privileges."
        return $false
    }

    $restarted = 0
    foreach ($name in $ServiceNames) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) {
            Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Proton service '$name' not found; skipping. Check PROTON_SERVICE_NAMES against 'Get-Service *Proton*'."
            continue
        }

        try {
            Restart-Service -Name $name -Force -ErrorAction Stop
            $restarted++
            Write-SyncLog -LogPath $LogPath -Message "Restarted Proton service '$name' to force a reconnect and fresh forwarded port."
        }
        catch {
            Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Failed to restart Proton service '$name': $($_.Exception.Message)"
        }
    }

    # The client's auto-connect is what re-establishes the tunnel after the service restarts, so make
    # sure it's running (we never kill it; this only relaunches it if it had already exited).
    if (-not (Test-ProtonClientRunning)) {
        if (-not [string]::IsNullOrWhiteSpace($ProtonAppPath) -and (Test-Path -LiteralPath $ProtonAppPath)) {
            Start-Process -FilePath $ProtonAppPath
            Write-SyncLog -LogPath $LogPath -Message "Proton client was not running; relaunched '$ProtonAppPath'."
        }
        else {
            Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Proton client is not running and PROTON_APP_PATH is unset/invalid, so auto-connect may not re-establish the tunnel. Set PROTON_APP_PATH to the Proton VPN client .exe."
        }
    }

    return ($restarted -gt 0)
}

function ConvertFrom-ExcludedPortRangeText {
    # Parses `netsh interface ipv4 show excludedportrange` output. Rows are "<start> <end>", with a
    # trailing "*" on administered (persistent) exclusions; headers are localized, so match rows only.
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string[]]$Lines
    )

    $ranges = @()
    foreach ($line in @($Lines)) {
        $match = [regex]::Match("$line", "^\s*(\d+)\s+(\d+)\s*(\*)?\s*$")
        if ($match.Success) {
            $ranges += [pscustomobject]@{
                Start = [int]$match.Groups[1].Value
                End = [int]$match.Groups[2].Value
                Administered = $match.Groups[3].Success
            }
        }
    }
    return $ranges
}

function Get-ExcludedPortRanges {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("udp", "tcp")]
        [string]$Protocol
    )

    # Keep native stderr from becoming a terminating error under Windows PowerShell 5.1.
    $ErrorActionPreference = "Continue"
    $output = @(& netsh.exe interface ipv4 show excludedportrange "protocol=$Protocol" 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
        throw "netsh could not list excluded $Protocol port ranges (exit $LASTEXITCODE): $($output -join ' ')"
    }
    return @(ConvertFrom-ExcludedPortRangeText -Lines $output)
}

function Test-PortBind {
    # Tries a throwaway bind. Returns "Ok", or the socket error name: AccessDenied (WSAEACCES, the port is
    # reserved), AddressAlreadyInUse (something holds it), AddressNotAvailable (the adapter has no such IP).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Address,
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [Parameter(Mandatory = $true)]
        [ValidateSet("udp", "tcp")]
        [string]$Protocol
    )

    $socketType = if ($Protocol -eq "udp") { [System.Net.Sockets.SocketType]::Dgram } else { [System.Net.Sockets.SocketType]::Stream }
    $protocolType = if ($Protocol -eq "udp") { [System.Net.Sockets.ProtocolType]::Udp } else { [System.Net.Sockets.ProtocolType]::Tcp }
    $socket = New-Object System.Net.Sockets.Socket -ArgumentList ([System.Net.Sockets.AddressFamily]::InterNetwork), $socketType, $protocolType
    try {
        $socket.Bind((New-Object System.Net.IPEndPoint -ArgumentList ([System.Net.IPAddress]::Parse($Address)), $Port))
        return "Ok"
    }
    catch {
        $exception = $_.Exception
        while ($exception -and -not ($exception -is [System.Net.Sockets.SocketException])) {
            $exception = $exception.InnerException
        }
        if ($exception) {
            return [string]$exception.SocketErrorCode
        }
        return "Error: $($_.Exception.Message)"
    }
    finally {
        $socket.Dispose()
    }
}

function Get-PortCollision {
    # Checks whether Windows will refuse to bind the port, as happens when Hyper-V/WSL's NAT driver (winnat)
    # reserves a block of the dynamic range that contains it. qBittorrent then drops its whole listener.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port,
        # Address qBittorrent binds to; when empty, the independent test bind is skipped.
        [string]$BindAddress
    )

    $reasons = @()
    $winnatRange = $false
    $administeredRange = $false

    foreach ($protocol in @("udp", "tcp")) {
        try {
            $ranges = @(Get-ExcludedPortRanges -Protocol $protocol)
        }
        catch {
            $reasons += "could not list excluded $protocol ranges: $($_.Exception.Message)"
            continue
        }
        foreach ($range in $ranges) {
            if ($Port -ge $range.Start -and $Port -le $range.End) {
                $label = "$($protocol.ToUpper()) $($range.Start)-$($range.End)"
                if ($range.Administered) {
                    $administeredRange = $true
                    $reasons += "$label (administered exclusion)"
                }
                else {
                    $winnatRange = $true
                    $reasons += "$label reserved"
                }
            }
        }
    }

    $bindResults = @{ udp = $null; tcp = $null }
    $bindRefused = $false
    if (-not [string]::IsNullOrWhiteSpace($BindAddress)) {
        foreach ($protocol in @("udp", "tcp")) {
            $bindResults[$protocol] = Test-PortBind -Address $BindAddress -Port $Port -Protocol $protocol
            if ($bindResults[$protocol] -eq "AccessDenied") {
                $bindRefused = $true
                $reasons += "test $($protocol.ToUpper()) bind on ${BindAddress}:$Port refused (WSAEACCES)"
            }
        }
    }

    $blocked = $winnatRange -or $administeredRange -or $bindRefused
    return [pscustomobject]@{
        Port = $Port
        Blocked = $blocked
        # Restarting winnat releases its own reservations, not administered exclusions.
        Fixable = $winnatRange -or ($bindRefused -and -not $administeredRange)
        Reasons = $reasons
        UdpBind = $bindResults.udp
        TcpBind = $bindResults.tcp
    }
}

function Get-WinnatState {
    $driver = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name='winnat'" -ErrorAction SilentlyContinue
    if (-not $driver) {
        return $null
    }
    return [string]$driver.State
}

function Invoke-NetServiceCommand {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("start", "stop")]
        [string]$Verb,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $ErrorActionPreference = "Continue"
    $output = @(& net.exe $Verb $Name 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output = ($output -join " ")
    }
}

function Restart-Winnat {
    # Stops and starts the Windows NAT driver, which releases the port blocks it reserved for Hyper-V/WSL/Docker.
    # Returns $true once the reservations were released. WSL/Docker NAT networking drops while it restarts.
    [CmdletBinding()]
    param(
        [string]$LogPath
    )

    if (-not (Test-IsElevated)) {
        Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Cannot restart winnat without elevation, so the reserved port stays blocked. Re-run install-task.ps1 so the scheduled task runs with highest privileges."
        return $false
    }

    $state = Get-WinnatState
    if (-not $state) {
        Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "The winnat driver is not installed, so restarting it cannot release this reservation."
        return $false
    }
    if ($state -ne "Running") {
        Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "winnat is '$state', so the reservation is not from winnat; it was not restarted."
        return $false
    }

    Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "Restarting winnat to release its port reservations; WSL/Docker NAT networking drops briefly."
    $stop = Invoke-NetServiceCommand -Verb stop -Name "winnat"
    # Start it again even if stopping failed: leaving winnat stopped breaks WSL/Docker networking.
    $start = Invoke-NetServiceCommand -Verb start -Name "winnat"
    if ($start.ExitCode -ne 0 -and (Get-WinnatState) -ne "Running") {
        Start-Sleep -Seconds 1
        $start = Invoke-NetServiceCommand -Verb start -Name "winnat"
    }

    if ($start.ExitCode -ne 0 -and (Get-WinnatState) -ne "Running") {
        Write-SyncLog -LogPath $LogPath -Level "ERROR" -Message "winnat did not start again (net start exit $($start.ExitCode): $($start.Output)). WSL/Docker networking stays down until 'net start winnat' is run as administrator."
    }
    if ($stop.ExitCode -ne 0) {
        Write-SyncLog -LogPath $LogPath -Level "WARN" -Message "net stop winnat failed (exit $($stop.ExitCode): $($stop.Output))."
        return $false
    }
    return $true
}

function Start-FileChangeWatcher {
    # Raises PowerShell events "<SourceIdentifier>.<event>" when the file is written, created or renamed.
    # Returns $null when the folder does not exist yet. Windows sends these notifications once the write
    # cache reaches disk, which was measured at 5-8 s after each Proton log write.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [string]$SourceIdentifier
    )

    $directory = Split-Path -Path $Path -Parent
    $fileName = Split-Path -Path $Path -Leaf
    if (-not $directory -or -not (Test-Path -LiteralPath $directory -PathType Container)) {
        return $null
    }

    $watcher = New-Object System.IO.FileSystemWatcher -ArgumentList $directory, $fileName
    try {
        $watcher.NotifyFilter = [System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::Size -bor [System.IO.NotifyFilters]::FileName
        foreach ($eventName in @("Changed", "Created", "Renamed", "Error")) {
            Register-ObjectEvent -InputObject $watcher -EventName $eventName -SourceIdentifier "$SourceIdentifier.$eventName" | Out-Null
        }
        $watcher.EnableRaisingEvents = $true
        return $watcher
    }
    catch {
        Stop-FileChangeWatcher -Watcher $watcher -SourceIdentifier $SourceIdentifier
        throw
    }
}

function Stop-FileChangeWatcher {
    param(
        $Watcher,
        [Parameter(Mandatory = $true)]
        [string]$SourceIdentifier
    )

    Get-EventSubscriber -ErrorAction SilentlyContinue |
        Where-Object { $_.SourceIdentifier -like "$SourceIdentifier.*" } |
        ForEach-Object { Unregister-Event -SubscriptionId $_.SubscriptionId -ErrorAction SilentlyContinue }
    Get-Event -ErrorAction SilentlyContinue |
        Where-Object { $_.SourceIdentifier -like "$SourceIdentifier.*" } |
        Remove-Event -ErrorAction SilentlyContinue
    if ($Watcher) {
        $Watcher.EnableRaisingEvents = $false
        $Watcher.Dispose()
    }
}

function Test-SyncEventSource {
    # Whether an event belongs to one of the sources: the source itself or "<source>.<event>".
    param(
        $SyncEvent,
        [string[]]$Sources
    )

    foreach ($source in $Sources) {
        if ($SyncEvent.SourceIdentifier -eq $source -or $SyncEvent.SourceIdentifier -like "$source.*") {
            return $true
        }
    }
    return $false
}

function Wait-SyncEvent {
    # Blocks until an event from one of the sources arrives or the timeout passes. Returns the distinct
    # SourceIdentifiers received (none on a timeout) and removes those events. Other events are dropped.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Sources,
        [double]$TimeoutSeconds = 0,
        # Pause after the first event so a burst (log writes, address changes) is handled once.
        [int]$SettleMilliseconds = 200
    )

    $deadline = (Get-Date).AddSeconds([math]::Max(0, $TimeoutSeconds))
    while (-not @(Get-Event -ErrorAction SilentlyContinue | Where-Object { Test-SyncEventSource -SyncEvent $_ -Sources $Sources }).Count) {
        $remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -le 0) {
            return @()
        }
        $nextEvent = Wait-Event -Timeout ([int][math]::Ceiling($remaining))
        if (-not $nextEvent) {
            return @()
        }
        if (-not (Test-SyncEventSource -SyncEvent $nextEvent -Sources $Sources)) {
            # Not ours; drop it so it cannot wake this loop again.
            $nextEvent | Remove-Event -ErrorAction SilentlyContinue
        }
    }

    if ($SettleMilliseconds -gt 0) {
        Start-Sleep -Milliseconds $SettleMilliseconds
    }
    $received = @(Get-Event -ErrorAction SilentlyContinue | Where-Object { Test-SyncEventSource -SyncEvent $_ -Sources $Sources })
    $received | Remove-Event -ErrorAction SilentlyContinue
    return @($received | ForEach-Object { $_.SourceIdentifier } | Select-Object -Unique)
}

function Wait-FileChange {
    # Blocks until a Start-FileChangeWatcher event arrives or the timeout passes. Returns $true on a change.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceIdentifier,
        [double]$TimeoutSeconds = 0,
        [int]$SettleMilliseconds = 200
    )

    return (@(Wait-SyncEvent -Sources @($SourceIdentifier) -TimeoutSeconds $TimeoutSeconds -SettleMilliseconds $SettleMilliseconds).Count -gt 0)
}

function Get-QbtWebRequestParams {
    # Every request has a timeout: a wedged qBittorrent can stop answering, and the watcher must not hang on it.
    $webRequestParams = @{ TimeoutSec = 15 }
    if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey("UseBasicParsing")) {
        $webRequestParams.UseBasicParsing = $true
    }
    return $webRequestParams
}

function Connect-Qbt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        [string]$QbtUser,
        [Parameter(Mandatory = $true)]
        [string]$QbtPass
    )

    $session = $null
    $webRequestParams = Get-QbtWebRequestParams

    $loginResponse = Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/auth/login" `
        -Method POST `
        -Headers @{ Referer = $QbtUrl } `
        -Body @{ username = $QbtUser; password = $QbtPass } `
        -SessionVariable session `
        @webRequestParams

    if ("$($loginResponse.Content)".Trim() -ne "Ok.") {
        $loginContent = "$($loginResponse.Content)".Trim()
        $sessionCookieCount = @($session.Cookies.GetCookies($QbtUrl)).Count
        $loginSucceeded = ([int]$loginResponse.StatusCode -eq 204 -and $sessionCookieCount -gt 0)

        if (-not $loginSucceeded) {
            throw "qBittorrent authentication failed. Login returned HTTP $([int]$loginResponse.StatusCode) with body '$loginContent'."
        }
    }

    return $session
}

function Get-QbtPreferences {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session
    )

    $webRequestParams = Get-QbtWebRequestParams

    $response = Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/app/preferences" `
        -Method GET `
        -Headers @{ Referer = $QbtUrl } `
        -WebSession $Session `
        @webRequestParams

    return ("$($response.Content)" | ConvertFrom-Json)
}

function Send-QbtPreferences {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session,
        [Parameter(Mandatory = $true)]
        [hashtable]$Preferences
    )

    $webRequestParams = Get-QbtWebRequestParams
    $prefsJson = $Preferences | ConvertTo-Json -Compress

    Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/app/setPreferences" `
        -Method POST `
        -Headers @{ Referer = $QbtUrl } `
        -WebSession $Session `
        -Body @{ json = $prefsJson } `
        @webRequestParams | Out-Null
}

function Get-TemporaryListenPort {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port
    )

    if ($Port -lt 65535) {
        return $Port + 1
    }
    return $Port - 1
}

function Set-QbtListenPort {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [bool]$DisableUpnp = $true,
        [string]$QbtUser,
        [string]$QbtPass,
        $Session,
        # qBittorrent ignores a listen_port equal to its current one, so it never retries a listener that
        # failed to open. -ForceRebind switches to a neighbouring port first so the real port is a change.
        [switch]$ForceRebind,
        # qBittorrent's current listen_port, if already known; otherwise -ForceRebind reads it.
        [int]$CurrentPort = -1
    )

    if (-not $Session) {
        $Session = Connect-Qbt -QbtUrl $QbtUrl -QbtUser $QbtUser -QbtPass $QbtPass
    }

    if ($ForceRebind) {
        if ($CurrentPort -lt 0) {
            $CurrentPort = [int](Get-QbtPreferences -QbtUrl $QbtUrl -Session $Session).listen_port
        }
        if ($CurrentPort -eq $Port) {
            Send-QbtPreferences -QbtUrl $QbtUrl -Session $Session -Preferences @{ listen_port = (Get-TemporaryListenPort -Port $Port) }
            # Let qBittorrent apply the temporary port first, or it can merge both changes into no change.
            Start-Sleep -Milliseconds 500
        }
    }

    $prefs = @{ listen_port = $Port }
    if ($DisableUpnp) {
        $prefs.upnp = $false
    }

    Send-QbtPreferences -QbtUrl $QbtUrl -Session $Session -Preferences $prefs
}

function Get-QbtTransferInfo {
    # connection_status, dht_nodes, last_external_address_v4 and transfer totals.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session
    )

    $webRequestParams = Get-QbtWebRequestParams

    $response = Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/transfer/info" `
        -Method GET `
        -Headers @{ Referer = $QbtUrl } `
        -WebSession $Session `
        @webRequestParams

    return ("$($response.Content)" | ConvertFrom-Json)
}

function Get-QbtConnectionStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session
    )

    return (Get-QbtTransferInfo -QbtUrl $QbtUrl -Session $Session).connection_status
}

function Get-QbtActiveTorrentCount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session
    )

    $webRequestParams = Get-QbtWebRequestParams

    $response = Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/torrents/info?filter=active" `
        -Method GET `
        -Headers @{ Referer = $QbtUrl } `
        -WebSession $Session `
        @webRequestParams

    # Guard against Windows PowerShell 5.1 where an empty JSON array parses to $null and
    # @($null).Count would wrongly report 1; Where-Object drops the null.
    $torrents = @("$($response.Content)" | ConvertFrom-Json | Where-Object { $_ })
    return $torrents.Count
}

function Wait-QbtListening {
    # Polls until qBittorrent reports a listener (connected or firewalled) or the timeout passes.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session,
        [int]$TimeoutSeconds = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    # Give qBittorrent a moment to drop the old listener so a stale "firewalled" isn't read as success.
    Start-Sleep -Milliseconds 1500
    while ($true) {
        $status = Get-QbtConnectionStatus -QbtUrl $QbtUrl -Session $Session
        if ($status -in @("connected", "firewalled") -or (Get-Date) -ge $deadline) {
            return $status
        }
        Start-Sleep -Seconds 1
    }
}

function Resolve-QbtBindAddress {
    # The IPv4 address qBittorrent listens on: QBT_BIND_ADDRESS, else qBittorrent's bound address, else the
    # address of its bound adapter (e.g. ProtonVPN), else 0.0.0.0 when it listens on every interface.
    # "All IPv4 addresses" (0.0.0.0) on a bound adapter resolves to that adapter's address.
    # Returns $null when it is bound to an adapter without an IPv4 address (VPN down).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        $Preferences
    )

    if ($Config.QbtBindAddress) {
        return $Config.QbtBindAddress
    }
    if (-not $Preferences) {
        return $null
    }

    $names = @($Preferences.PSObject.Properties.Name)
    if ($names -contains "current_interface_address") {
        $address = "$($Preferences.current_interface_address)".Trim()
        $parsed = $null
        if ($address -and [System.Net.IPAddress]::TryParse($address, [ref]$parsed) -and
            $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
            -not $parsed.Equals([System.Net.IPAddress]::Any)) {
            return $address
        }
    }

    if ($names -contains "current_interface_name") {
        $alias = "$($Preferences.current_interface_name)".Trim()
        if ($alias) {
            $ip = $null
            try {
                $ip = Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction Stop | Select-Object -First 1
            }
            catch {
                $ip = $null
            }
            if ($ip) {
                return [string]$ip.IPAddress
            }
            return $null
        }
    }

    if (($names -contains "current_network_interface") -and "$($Preferences.current_network_interface)".Trim()) {
        return $null
    }
    return "0.0.0.0"
}

function Invoke-QbtPortBind {
    # Gives qBittorrent the port and makes sure it can actually listen on it:
    #   1. detect a Windows port reservation (netsh excluded ranges, plus a test bind),
    #   2. release it by restarting winnat (only on a real collision),
    #   3. push the port right away, forcing a rebind even if it is unchanged,
    #   4. verify qBittorrent is connected/firewalled; otherwise repeat once.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        [Parameter(Mandatory = $true)]
        $Session,
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [string]$Reason = "port update",
        # qBittorrent preferences, if already fetched.
        $Preferences,
        # Do nothing if qBittorrent already listens on this port.
        [switch]$SkipIfListening,
        [int]$MaxAttempts = 2,
        [int]$VerifyTimeoutSeconds = 15
    )

    $logPath = $Config.LogPath
    if (-not $Preferences) {
        $Preferences = Get-QbtPreferences -QbtUrl $Config.QbtUrl -Session $Session
    }
    $qbtPort = [int]$Preferences.listen_port

    $result = [pscustomobject]@{
        Port = $Port
        Success = $false
        ConnectionStatus = $null
        Attempts = 0
        WinnatRestarts = 0
        Collision = $null
        BindAddress = (Resolve-QbtBindAddress -Config $Config -Preferences $Preferences)
    }

    if ($SkipIfListening -and $qbtPort -eq $Port) {
        $status = Get-QbtConnectionStatus -QbtUrl $Config.QbtUrl -Session $Session
        if ($status -in @("connected", "firewalled")) {
            $result.Success = $true
            $result.ConnectionStatus = $status
            return $result
        }
    }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $result.Attempts = $attempt

        # 1. Detect.
        $collision = Get-PortCollision -Port $Port -BindAddress $result.BindAddress
        $result.Collision = $collision

        # 2. Release. Restarting winnat briefly drops WSL/Docker NAT networking, so only on a real collision.
        if ($collision.Blocked) {
            Write-SyncLog -LogPath $logPath -Level "WARN" -Message "listen_port=$Port is reserved by Windows: $($collision.Reasons -join '; ')."
            if (-not $collision.Fixable) {
                Write-SyncLog -LogPath $logPath -Level "ERROR" -Message "Port $Port is in an administered port exclusion, which restarting winnat does not release. Remove it with 'netsh interface ipv4 delete excludedportrange' or reconnect Proton VPN for a new port."
            }
            elseif (-not $Config.WinnatAutoRestart) {
                Write-SyncLog -LogPath $logPath -Level "WARN" -Message "WINNAT_AUTO_RESTART is off, so winnat was not restarted to release port $Port."
            }
            else {
                if ($qbtPort -eq $Port) {
                    # Move off the port first, so the push right after winnat restarts is a change and takes one request.
                    $temporaryPort = Get-TemporaryListenPort -Port $Port
                    Set-QbtListenPort -QbtUrl $Config.QbtUrl -Port $temporaryPort -DisableUpnp $Config.QbtDisableUpnp -Session $Session
                    $qbtPort = $temporaryPort
                    Start-Sleep -Milliseconds 500
                }
                if (Restart-Winnat -LogPath $logPath) {
                    $result.WinnatRestarts++
                }
            }
        }

        # 3. Bind immediately. WSL/Docker re-reserve port blocks soon after winnat starts; an open socket survives that.
        Set-QbtListenPort -QbtUrl $Config.QbtUrl -Port $Port -DisableUpnp $Config.QbtDisableUpnp -Session $Session -ForceRebind -CurrentPort $qbtPort
        $qbtPort = $Port

        # 4. Verify.
        $result.ConnectionStatus = Wait-QbtListening -QbtUrl $Config.QbtUrl -Session $Session -TimeoutSeconds $VerifyTimeoutSeconds
        if ($result.ConnectionStatus -in @("connected", "firewalled")) {
            $result.Success = $true
            Write-SyncLog -LogPath $logPath -Message "qBittorrent is listening on port $Port (connection_status=$($result.ConnectionStatus))."
            return $result
        }
        Write-SyncLog -LogPath $logPath -Level "WARN" -Message "qBittorrent is still '$($result.ConnectionStatus)' on port $Port after attempt $attempt of $MaxAttempts."
    }

    Write-SyncLog -LogPath $logPath -Level "ERROR" -Message "qBittorrent could not listen on port $Port after $MaxAttempts attempts ($Reason). Look for 'Failed to listen' in qBittorrent's log."
    return $result
}

function ConvertFrom-DhtBootstrapNodes {
    # Parses qBittorrent's dht_bootstrap_nodes ("host:port, host:port"). Empty means libtorrent's defaults.
    param([string]$Value)

    $nodes = @()
    foreach ($entry in ("$Value" -split ",")) {
        $text = $entry.Trim()
        $colon = $text.LastIndexOf(":")
        if ($colon -lt 1) {
            continue
        }
        $port = 0
        if (-not [int]::TryParse($text.Substring($colon + 1), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            continue
        }
        $nodes += [pscustomobject]@{ Host = $text.Substring(0, $colon).Trim().Trim("[", "]"); Port = $port }
    }
    if ($nodes.Count -eq 0) {
        $nodes = @(
            [pscustomobject]@{ Host = "dht.libtorrent.org"; Port = 25401 }
            [pscustomobject]@{ Host = "router.bittorrent.com"; Port = 6881 }
            [pscustomobject]@{ Host = "dht.transmissionbt.com"; Port = 6881 }
            [pscustomobject]@{ Host = "router.utorrent.com"; Port = 6881 }
        )
    }
    return $nodes
}

function Test-DhtReachable {
    # Sends a DHT ping to the bootstrap nodes from the address qBittorrent listens on and reports whether any
    # answers. This is the control for qBittorrent's own DHT: when it works and qBittorrent still has no DHT
    # nodes, the network is fine and qBittorrent is the problem.
    [CmdletBinding()]
    param(
        [string]$BindAddress,
        [Parameter(Mandatory = $true)]
        $Nodes,
        [int]$TimeoutMilliseconds = 4000
    )

    $result = [pscustomobject]@{ Reachable = $false; Sent = 0; Error = $null }
    $address = [System.Net.IPAddress]::Any
    if ($BindAddress) {
        $address = [System.Net.IPAddress]::Parse($BindAddress)
    }

    $client = New-Object System.Net.Sockets.UdpClient -ArgumentList (New-Object System.Net.IPEndPoint -ArgumentList $address, 0)
    try {
        # Without this, an ICMP "port unreachable" from one node makes the next Receive throw (WSAECONNRESET).
        $sioUdpConnReset = -1744830452
        [void]$client.Client.IOControl($sioUdpConnReset, [byte[]](0, 0, 0, 0), $null)

        $nodeId = -join (1..20 | ForEach-Object { [char](Get-Random -Minimum 97 -Maximum 123) })
        $ping = [System.Text.Encoding]::ASCII.GetBytes("d1:ad2:id20:${nodeId}e1:q4:ping1:t2:sp1:y1:qe")
        foreach ($node in @($Nodes)) {
            try {
                $ip = $null
                if (-not [System.Net.IPAddress]::TryParse($node.Host, [ref]$ip)) {
                    $ip = [System.Net.Dns]::GetHostAddresses($node.Host) |
                        Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
                        Select-Object -First 1
                }
                if ($ip) {
                    [void]$client.Send($ping, $ping.Length, (New-Object System.Net.IPEndPoint -ArgumentList $ip, ([int]$node.Port)))
                    $result.Sent++
                }
            }
            catch {
                $result.Error = "$($node.Host): $($_.Exception.Message)"
            }
        }
        if ($result.Sent -eq 0) {
            return $result
        }

        $deadline = (Get-Date).AddMilliseconds($TimeoutMilliseconds)
        while ($true) {
            $remaining = [int][math]::Floor(($deadline - (Get-Date)).TotalMilliseconds)
            if ($remaining -le 0) {
                break
            }
            $client.Client.ReceiveTimeout = $remaining
            try {
                $from = New-Object System.Net.IPEndPoint -ArgumentList ([System.Net.IPAddress]::Any), 0
                $reply = $client.Receive([ref]$from)
                # A bencoded DHT response carries y=r.
                if ([System.Text.Encoding]::ASCII.GetString($reply).Contains("1:y1:r")) {
                    $result.Reachable = $true
                    break
                }
            }
            catch {
                break
            }
        }
    }
    finally {
        $client.Dispose()
    }
    return $result
}

function Get-QbtProcess {
    # qBittorrent processes. With -AppPath, only those started from that executable, so a second instance (such
    # as a diagnostic build in its own folder) is never mistaken for the one the watcher manages.
    param([string]$AppPath)

    $processes = @(Get-Process -Name "qbittorrent" -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "qbittorrent" })
    if ($AppPath) {
        $processes = @($processes | Where-Object { $_.Path -and [string]::Equals([string]$_.Path, $AppPath, [System.StringComparison]::OrdinalIgnoreCase) })
    }
    return $processes
}

function Get-QbtWebUiProcess {
    # The qBittorrent listening on the Web UI port in QBT_URL: the one the watcher manages.
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl
    )

    $port = 0
    try {
        $port = ([uri]$QbtUrl).Port
    }
    catch {
        return $null
    }
    $owners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue | ForEach-Object { $_.OwningProcess } | Select-Object -Unique)
    foreach ($owner in $owners) {
        $process = Get-Process -Id $owner -ErrorAction SilentlyContinue
        if ($process -and $process.Name -eq "qbittorrent") {
            return $process
        }
    }
    return $null
}

function Stop-QbtProcess {
    param($Process)
    $Process | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Resolve-QbtAppPath {
    # The executable of the qBittorrent the watcher manages: QBT_APP_PATH, else the process serving the Web UI,
    # else the default install location, else any running qBittorrent.
    param(
        [string]$ConfiguredPath,
        [string]$QbtUrl
    )

    if ($ConfiguredPath) {
        return $ConfiguredPath
    }
    if ($QbtUrl) {
        $webUi = Get-QbtWebUiProcess -QbtUrl $QbtUrl
        if ($webUi -and $webUi.Path) {
            return [string]$webUi.Path
        }
    }
    foreach ($candidate in @("$env:ProgramFiles\qBittorrent\qbittorrent.exe", "${env:ProgramFiles(x86)}\qBittorrent\qbittorrent.exe")) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    $running = @(Get-QbtProcess | Where-Object { $_.Path }) | Select-Object -First 1
    if ($running) {
        return [string]$running.Path
    }
    return $null
}

function Register-QbtLaunchTask {
    # A task without triggers that starts qBittorrent as the signed-in user, unelevated. The watcher runs elevated
    # inside its own task, so a qBittorrent it started directly would run as administrator and be closed whenever
    # the watcher's task stops. Left unchanged when it already starts this executable.
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppPath,
        [string]$TaskName = "SyncPorts-Launch-qBittorrent",
        [string]$UserId = "$env:USERDOMAIN\$env:USERNAME"
    )

    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing -and @($existing.Actions | Where-Object { "$($_.Execute)".Trim('"') -eq $AppPath }).Count) {
        return $false
    }

    $action = New-ScheduledTaskAction -Execute $AppPath -WorkingDirectory (Split-Path -Path $AppPath -Parent)
    # No time limit: Task Scheduler would close qBittorrent when it ran out. Priority 5 is the normal class;
    # the task default (7) would run qBittorrent below normal.
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -DontStopOnIdleEnd `
        -MultipleInstances Parallel `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -Priority 5
    $principal = New-ScheduledTaskPrincipal -UserId $UserId -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Settings $settings `
        -Principal $principal `
        -Description "Started by the Sync Ports watcher to relaunch qBittorrent as the signed-in user after restarting it. Has no triggers of its own." `
        -Force | Out-Null
    return $true
}

function Start-QbtAsUser {
    # Starts qBittorrent in the user's desktop session, unelevated and outside the watcher's task. Returns how:
    # "task" (the launch task) or "explorer" (the desktop shell, when the task is missing or -SkipTask).
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppPath,
        [string]$TaskName = "SyncPorts-Launch-qBittorrent",
        [switch]$SkipTask
    )

    if (-not $SkipTask) {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task -and @($task.Actions | Where-Object { "$($_.Execute)".Trim('"') -eq $AppPath }).Count) {
            try {
                Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
                return "task"
            }
            catch {
                # Fall through to Explorer.
            }
        }
    }

    # Explorer hands the launch to the running desktop shell, which starts it as the unelevated user.
    Start-Process -FilePath (Join-Path $env:WINDIR "explorer.exe") -ArgumentList "`"$AppPath`""
    return "explorer"
}

function Invoke-QbtShutdown {
    param(
        [Parameter(Mandatory = $true)]
        [string]$QbtUrl,
        [Parameter(Mandatory = $true)]
        $Session
    )

    $webRequestParams = Get-QbtWebRequestParams
    Invoke-WebRequest `
        -Uri "$QbtUrl/api/v2/app/shutdown" `
        -Method POST `
        -Headers @{ Referer = $QbtUrl } `
        -WebSession $Session `
        @webRequestParams | Out-Null
}

function Wait-QbtWebUi {
    # Returns a Web API session once qBittorrent answers, or $null after the timeout.
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        [int]$TimeoutSeconds = 90
    )

    for ($i = 0; $i -lt [math]::Ceiling($TimeoutSeconds / 3); $i++) {
        Start-Sleep -Seconds 3
        try {
            return (Connect-Qbt -QbtUrl $Config.QbtUrl -QbtUser $Config.QbtUser -QbtPass $Config.QbtPass)
        }
        catch {
            # Still starting.
        }
    }
    return $null
}

function Restart-Qbittorrent {
    # Restarts a wedged qBittorrent: asks it to quit, force-closes it if it has not exited (a wedged qBittorrent
    # can hang in its own shutdown), then starts it again as the signed-in user. Returns a new Web API session in
    # .Session once qBittorrent answers again.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,
        $Session,
        [int]$ShutdownTimeoutSeconds = 45,
        [int]$StartTimeoutSeconds = 90,
        # Run with the hung processes just before they are force-closed, e.g. to dump them.
        [scriptblock]$BeforeForceClose
    )

    $logPath = $Config.LogPath
    $result = [pscustomobject]@{ Success = $false; Forced = $false; LaunchMethod = $null; Session = $null; Message = $null }

    # Only the qBittorrent the watcher manages; a second instance from another folder is left alone.
    $appPath = Resolve-QbtAppPath -ConfiguredPath $Config.QbtAppPath -QbtUrl $Config.QbtUrl
    if (-not $appPath -or -not (Test-Path -LiteralPath $appPath)) {
        $result.Message = "qBittorrent's executable was not found ('$appPath'); set QBT_APP_PATH."
        return $result
    }

    if (@(Get-QbtProcess -AppPath $appPath).Count) {
        if ($Session) {
            try {
                Invoke-QbtShutdown -QbtUrl $Config.QbtUrl -Session $Session
            }
            catch {
                Write-SyncLog -LogPath $logPath -Level "WARN" -Message "qBittorrent did not accept the shutdown request: $($_.Exception.Message)"
            }
        }
        for ($i = 0; $i -lt $ShutdownTimeoutSeconds -and @(Get-QbtProcess -AppPath $appPath).Count; $i++) {
            Start-Sleep -Seconds 1
        }

        $remaining = @(Get-QbtProcess -AppPath $appPath)
        if ($remaining.Count) {
            $result.Forced = $true
            Write-SyncLog -LogPath $logPath -Level "WARN" -Message "qBittorrent did not exit within ${ShutdownTimeoutSeconds}s of the shutdown request; force-closing it."
            if ($BeforeForceClose) {
                try {
                    & $BeforeForceClose $remaining
                }
                catch {
                    Write-SyncLog -LogPath $logPath -Level "WARN" -Message "Capturing the hung qBittorrent failed: $($_.Exception.Message)"
                }
            }
            Stop-QbtProcess -Process $remaining
            for ($i = 0; $i -lt 15 -and @(Get-QbtProcess -AppPath $appPath).Count; $i++) {
                Start-Sleep -Seconds 1
            }
            if (@(Get-QbtProcess -AppPath $appPath).Count) {
                $result.Message = "qBittorrent could not be closed, so it was not restarted."
                return $result
            }
        }
    }

    $result.LaunchMethod = Start-QbtAsUser -AppPath $appPath
    $newSession = Wait-QbtWebUi -Config $Config -TimeoutSeconds $StartTimeoutSeconds
    if (-not $newSession -and $result.LaunchMethod -eq "task" -and -not @(Get-QbtProcess -AppPath $appPath).Count) {
        # The launch task did not start it; let the desktop shell try.
        $result.LaunchMethod = Start-QbtAsUser -AppPath $appPath -SkipTask
        $newSession = Wait-QbtWebUi -Config $Config -TimeoutSeconds $StartTimeoutSeconds
    }

    $result.Session = $newSession
    $result.Success = [bool]$newSession
    if (-not $newSession) {
        $result.Message = "qBittorrent did not answer on $($Config.QbtUrl) within ${StartTimeoutSeconds}s of being started ($($result.LaunchMethod))."
    }
    return $result
}

# --- Firewall lock (firewall-lock.ps1) -----------------------------------------------------------------------------
# Windows Firewall block rules that leave qBittorrent only the VPN adapter's own addresses (plus loopback). A block
# rule beats any allow rule, so if qBittorrent ever sends from another address (its binding reset, a fallback to
# "any interface", RSS over the default route), Windows drops it. If Proton gives the adapter a new address the
# rules fail closed: qBittorrent is cut off until firewall-lock.ps1 is run again.

function Get-QbtFirewallLockGroup {
    return "sync-ports qBittorrent tunnel lock"
}

function ConvertTo-IpBigInteger {
    param([byte[]]$Bytes)

    $value = [System.Numerics.BigInteger]::Zero
    foreach ($byte in $Bytes) {
        $value = ($value * 256) + $byte
    }
    return $value
}

function ConvertFrom-IpBigInteger {
    # Dotted IPv4, or all eight IPv6 groups without "::" compression so no embedded-IPv4 form can appear.
    param(
        [System.Numerics.BigInteger]$Value,
        [int]$Bits
    )

    $count = [int]($Bits / 8)
    $bytes = New-Object byte[] $count
    for ($i = $count - 1; $i -ge 0; $i--) {
        $bytes[$i] = [byte][int]($Value % 256)
        $Value = [System.Numerics.BigInteger]::Divide($Value, 256)
    }
    if ($Bits -eq 32) {
        return ($bytes -join ".")
    }
    $groups = for ($i = 0; $i -lt 16; $i += 2) {
        "{0:x}" -f (([int]$bytes[$i] -shl 8) -bor [int]$bytes[$i + 1])
    }
    return ($groups -join ":")
}

function Format-IpSpan {
    param(
        [System.Numerics.BigInteger]$Start,
        [System.Numerics.BigInteger]$End,
        [int]$Bits
    )

    $first = ConvertFrom-IpBigInteger -Value $Start -Bits $Bits
    if ($Start -eq $End) {
        return $first
    }
    return "$first-$(ConvertFrom-IpBigInteger -Value $End -Bits $Bits)"
}

function ConvertTo-IpRangeComplement {
    # Firewall address ranges covering every IPv4 and IPv6 address except the -Allowed ones (addresses or CIDR
    # prefixes such as 10.2.0.2, 127.0.0.0/8 or ::1). A family with nothing allowed is covered whole.
    param([Parameter(Mandatory = $true)][string[]]$Allowed)

    $spans = foreach ($entry in $Allowed) {
        $parts = ([string]$entry).Trim() -split "/", 2
        $addressText = $parts[0] -replace "%.*$", ""
        $address = $null
        # IPv4 must be four dotted numbers: TryParse alone would also take shorthand such as "10.2.0".
        $shapeOk = ($addressText -match ":") -or ($addressText -match "^\d{1,3}(\.\d{1,3}){3}$")
        if (-not $shapeOk -or -not [System.Net.IPAddress]::TryParse($addressText, [ref]$address)) {
            throw "'$entry' is not an IP address."
        }
        $bits = if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { 32 } else { 128 }
        $prefix = $bits
        if ($parts.Count -gt 1 -and -not [int]::TryParse($parts[1], [ref]$prefix)) {
            throw "'$entry' has a bad prefix length."
        }
        if ($prefix -lt 0 -or $prefix -gt $bits) {
            throw "'$entry' has a bad prefix length."
        }
        $size = [System.Numerics.BigInteger]::Pow(2, $bits - $prefix)
        $value = ConvertTo-IpBigInteger -Bytes $address.GetAddressBytes()
        $start = $value - ($value % $size)
        [pscustomobject]@{ Bits = $bits; Start = $start; End = $start + $size - 1 }
    }

    $ranges = New-Object System.Collections.Generic.List[string]
    foreach ($bits in @(32, 128)) {
        $cursor = [System.Numerics.BigInteger]::Zero
        $max = [System.Numerics.BigInteger]::Pow(2, $bits) - 1
        $familySpans = @($spans | Where-Object { $_.Bits -eq $bits } | Sort-Object -Property Start)
        foreach ($span in $familySpans) {
            if ($span.Start -gt $cursor) {
                $ranges.Add((Format-IpSpan -Start $cursor -End ($span.Start - 1) -Bits $bits))
            }
            if (($span.End + 1) -gt $cursor) {
                $cursor = $span.End + 1
            }
        }
        if ($cursor -le $max) {
            $ranges.Add((Format-IpSpan -Start $cursor -End $max -Bits $bits))
        }
    }
    return $ranges.ToArray()
}

function ConvertTo-PortRangeComplement {
    # Port ranges covering 1-65535 except the -Excluded ports.
    param([int[]]$Excluded = @())

    $ranges = New-Object System.Collections.Generic.List[string]
    $next = 1
    foreach ($port in @($Excluded | Where-Object { $_ -ge 1 -and $_ -le 65535 } | Sort-Object -Unique)) {
        if ($port -gt $next) {
            $ranges.Add($(if ($port - 1 -eq $next) { "$next" } else { "$next-$($port - 1)" }))
        }
        $next = $port + 1
    }
    if ($next -le 65535) {
        $ranges.Add($(if ($next -eq 65535) { "65535" } else { "$next-65535" }))
    }
    return $ranges.ToArray()
}

function Get-InterfaceTunnelAddresses {
    # The usable addresses on an adapter: preferred, and not IPv6 link-local.
    param([string]$InterfaceAlias)

    return @(Get-NetIPAddress -InterfaceAlias $InterfaceAlias -ErrorAction SilentlyContinue |
        Where-Object { [string]$_.AddressState -eq "Preferred" -and -not ([string]$_.IPAddress).StartsWith("fe80", [StringComparison]::OrdinalIgnoreCase) } |
        ForEach-Object { [string]$_.IPAddress } | Sort-Object -Unique)
}

function Get-QbtFirewallLockState {
    # The rules firewall-lock.ps1 created, the adapter and addresses they allow, and any address that adapter has now
    # that they would block (Proton changed it, so qBittorrent is cut off until firewall-lock.ps1 runs again).
    # Returns $null when there are no lock rules.
    $rules = @(Get-NetFirewallRule -Group (Get-QbtFirewallLockGroup) -ErrorAction SilentlyContinue)
    if (-not $rules.Count) {
        return $null
    }

    $alias = $null
    $allowed = @()
    foreach ($rule in $rules) {
        if ([string]$rule.Description -match "Interface: (?<alias>[^;]+); allowed addresses: (?<addresses>[^;]+);") {
            $alias = $Matches["alias"].Trim()
            $allowed = @($Matches["addresses"] -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            break
        }
    }
    $current = if ($alias) { @(Get-InterfaceTunnelAddresses -InterfaceAlias $alias) } else { @() }
    return [pscustomobject]@{
        Rules = $rules.Count
        Disabled = @($rules | Where-Object { [string]$_.Enabled -ne "True" }).Count
        InterfaceAlias = $alias
        AllowedAddresses = $allowed
        CurrentAddresses = $current
        UnallowedAddresses = @($current | Where-Object { $_ -notin $allowed })
    }
}
