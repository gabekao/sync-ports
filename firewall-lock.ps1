# Locks qBittorrent to the VPN adapter with Windows Firewall. For each qBittorrent executable it adds block rules
# (outbound, inbound UDP, inbound TCP except the Web UI ports) covering every local address except loopback and the
# adapter's own. A block rule beats any allow rule, so if qBittorrent ever sends from another address (its binding
# reset, a fallback to "any interface", RSS or URL downloads over the default route), Windows drops it.
#
# Run from an elevated PowerShell, with Proton VPN connected. Before touching qBittorrent, a self-test puts the same
# rule on a copy of curl.exe and checks that it blocks the default route but not the tunnel. Run it again if
# Proton gives the adapter a new address (the watcher logs a warning; qBittorrent is cut off until then).
# -Remove deletes the rules.
[CmdletBinding()]
param(
    [string]$InterfaceAlias = "ProtonVPN",
    [string[]]$AllowAddress = @(),
    [string[]]$Program = @(),
    [switch]$Remove,
    [switch]$SkipSelfTest
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\sync-common.ps1"

function Invoke-CurlProbe {
    # One HTTP request to 1.1.1.1, from -BindAddress if given (else the default route). Ok is true when it connected.
    param(
        [string]$Curl,
        [string]$BindAddress
    )

    $arguments = @("-sS", "-o", "NUL", "--max-time", "8")
    if ($BindAddress) {
        $arguments += @("--interface", $BindAddress)
    }
    $arguments += "http://1.1.1.1/"
    $ErrorActionPreference = "Continue"
    $output = @(& $Curl @arguments 2>&1 | ForEach-Object { "$_" })
    $ok = $LASTEXITCODE -eq 0
    return [pscustomobject]@{
        Ok = $ok
        Detail = $(if ($ok) { "connected" } else { (($output -join " ") -replace "\s+", " ").Trim() })
    }
}

function Invoke-LockSelfTest {
    # Puts the lock's outbound rule on a copy of curl.exe and probes before and after. Returns a problem that should
    # stop the lock from being applied, or $null; prints what it saw.
    param(
        [string[]]$Blocked,
        [string]$TunnelAddress
    )

    $dir = Join-Path $env:ProgramData "sync-ports\firewall-lock-test"
    $curl = Join-Path $dir "curl.exe"
    $ruleName = "sync-ports-firewall-lock-self-test"
    Remove-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot "System32\curl.exe") -Destination $curl -Force
    try {
        $before = [pscustomobject]@{ Default = (Invoke-CurlProbe -Curl $curl); Tunnel = (Invoke-CurlProbe -Curl $curl -BindAddress $TunnelAddress) }
        New-NetFirewallRule -Name $ruleName -DisplayName "sync-ports firewall lock self-test (temporary)" -Direction Outbound -Action Block `
            -Program $curl -LocalAddress $Blocked -Profile Any | Out-Null
        $after = [pscustomobject]@{ Default = (Invoke-CurlProbe -Curl $curl); Tunnel = (Invoke-CurlProbe -Curl $curl -BindAddress $TunnelAddress) }
    }
    finally {
        Remove-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host "Self-test with a copy of curl.exe (request to 1.1.1.1):"
    Write-Host ("  default route:   without rule {0}; with rule {1}" -f $before.Default.Detail, $after.Default.Detail)
    Write-Host ("  from {0}: without rule {1}; with rule {2}" -f $TunnelAddress, $before.Tunnel.Detail, $after.Tunnel.Detail)

    if ($before.Default.Ok -and $after.Default.Ok) {
        return "the rule did not block the default route, so something else is overriding Windows Firewall"
    }
    if ($before.Tunnel.Ok -and -not $after.Tunnel.Ok) {
        return "the rule also blocked the tunnel address $TunnelAddress"
    }
    if (-not $before.Default.Ok) {
        Write-Warning "The default route could not reach 1.1.1.1 even without the rule, so blocking it was not verified."
    }
    if (-not $before.Tunnel.Ok) {
        Write-Warning "$TunnelAddress could not reach 1.1.1.1 even without the rule, so the tunnel staying open was not verified."
    }
    return $null
}

if (-not (Test-IsElevated)) {
    throw "Windows Firewall rules can only be changed as administrator. Run this from an elevated PowerShell."
}

$group = Get-QbtFirewallLockGroup
$existing = @(Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue)
if ($Remove) {
    $existing | Remove-NetFirewallRule
    Write-Host "Removed $($existing.Count) qBittorrent firewall lock rule(s). qBittorrent's traffic is no longer limited to $InterfaceAlias by Windows Firewall."
    return
}

$config = Get-SyncConfig -ScriptRoot $PSScriptRoot

$tunnel = @(@(Get-InterfaceTunnelAddresses -InterfaceAlias $InterfaceAlias) + $AllowAddress | Where-Object { $_ } | Sort-Object -Unique)
if (-not $tunnel.Count) {
    throw "The $InterfaceAlias adapter has no address right now. Connect Proton VPN first, or pass -AllowAddress with its address."
}
$blocked = ConvertTo-IpRangeComplement -Allowed @($tunnel + @("127.0.0.0/8", "::1"))

$candidates = @($Program) + @(Resolve-QbtAppPath -ConfiguredPath $config.QbtAppPath -QbtUrl $config.QbtUrl) +
    @(Get-QbtProcess | ForEach-Object { $_.Path })
$programs = @($candidates | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath([string]$_) } | Sort-Object -Unique)
if (-not $programs.Count) {
    throw "No qBittorrent executable found. Pass -Program with its full path."
}
foreach ($path in $programs) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "qBittorrent was not found at '$path'."
    }
}

$webUiPorts = @(@($config.QbtUrl, $config.DiagQbtUrl) | Where-Object { $_ } | ForEach-Object { ([uri]$_).Port })
$tcpInboundPorts = ConvertTo-PortRangeComplement -Excluded $webUiPorts

if ($SkipSelfTest) {
    Write-Warning "Skipping the self-test."
}
else {
    $tunnelIPv4 = @($tunnel | Where-Object { $_ -match "^\d+\.\d+\.\d+\.\d+$" }) | Select-Object -First 1
    if ($tunnelIPv4) {
        $problem = Invoke-LockSelfTest -Blocked $blocked -TunnelAddress $tunnelIPv4
        if ($problem) {
            throw "Self-test failed: $problem. No qBittorrent rules were changed."
        }
    }
    else {
        Write-Warning "The $InterfaceAlias adapter has no IPv4 address, so the self-test was skipped."
    }
}

$existing | Remove-NetFirewallRule
$description = "Added by sync-ports firewall-lock.ps1. Blocks this qBittorrent on every local address except loopback and the VPN adapter's. " +
    "Interface: $InterfaceAlias; allowed addresses: $($tunnel -join ', '); run firewall-lock.ps1 again if Proton changes them."
$created = 0
foreach ($path in $programs) {
    $rules = @(
        @{ DisplayName = "sync-ports: qBittorrent only via $InterfaceAlias (outbound) - $path"; Direction = "Outbound" },
        @{ DisplayName = "sync-ports: qBittorrent only via $InterfaceAlias (inbound UDP) - $path"; Direction = "Inbound"; Protocol = "UDP" },
        @{ DisplayName = "sync-ports: qBittorrent only via $InterfaceAlias (inbound TCP) - $path"; Direction = "Inbound"; Protocol = "TCP"; LocalPort = $tcpInboundPorts }
    )
    foreach ($rule in $rules) {
        New-NetFirewallRule @rule -Group $group -Program $path -Action Block -Profile Any -LocalAddress $blocked -Description $description | Out-Null
        $created++
    }
}

Write-Host ""
Write-Host "Created $created firewall rules. qBittorrent can now only use $($tunnel -join ', ') on $InterfaceAlias (and loopback):"
$programs | ForEach-Object { Write-Host "  $_" }
if ($webUiPorts.Count) {
    Write-Host "Inbound TCP to the Web UI port(s) $($webUiPorts -join ', ') is left alone, so the Web UI stays reachable as before."
}
Write-Host "Undo with: .\firewall-lock.ps1 -Remove"
