# Offline tests for the firewall-lock helpers in sync-common.ps1 (address and port ranges, reading the lock state).
# Mocks the firewall and adapter cmdlets; changes nothing on the machine.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $repoRoot 'sync-common.ps1')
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

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    $match = (@($Expected) -join ' | ') -eq (@($Actual) -join ' | ')
    if (-not $match) {
        Write-Host "  expected: $(@($Expected) -join ' | ')"
        Write-Host "  actual:   $(@($Actual) -join ' | ')"
    }
    Assert-True $match $Name
}

$v6Max = 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'

# --- Address ranges ----------------------------------------------------------------------------------------------
Assert-Equal @('0.0.0.0-10.2.0.1', '10.2.0.3-126.255.255.255', '128.0.0.0-255.255.255.255', '0:0:0:0:0:0:0:0', "0:0:0:0:0:0:0:2-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('10.2.0.2', '127.0.0.0/8', '::1')) 'leaves only the tunnel address and loopback'
Assert-Equal @('0.0.0.0-10.2.0.1', '10.2.0.3-255.255.255.255', "0:0:0:0:0:0:0:0-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('10.2.0.2')) 'blocks all of IPv6 when no IPv6 address is allowed'
Assert-Equal @('0.0.0.0-10.2.0.1', '10.2.0.3-126.255.255.255', '128.0.0.0-255.255.255.255', '0:0:0:0:0:0:0:0', '0:0:0:0:0:0:0:2-2001:db8:0:0:0:0:2:1', "2001:db8:0:0:0:0:2:3-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('10.2.0.2', '2001:db8::2:2', '127.0.0.0/8', '::1')) 'allows a tunnel IPv6 address too'
Assert-Equal @('0.0.0.1-255.255.255.254', "0:0:0:0:0:0:0:0-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('255.255.255.255', '0.0.0.0')) 'handles the first and last IPv4 address'
Assert-Equal @('0.0.0.0-9.255.255.255', '11.0.0.0-255.255.255.255', "0:0:0:0:0:0:0:0-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('10.2.0.0/16', '10.9.9.9/8', '10.2.0.2')) 'merges overlapping and nested prefixes'
Assert-Equal @('0.0.0.0-10.2.0.1', '10.2.0.3-255.255.255.255', '0:0:0:0:0:0:0:0-fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff', "fe80:0:0:0:0:0:0:1-$v6Max") `
    (ConvertTo-IpRangeComplement -Allowed @('10.2.0.2', 'fe80::%40/128')) 'strips an IPv6 zone index'
Assert-Equal @("0:0:0:0:0:0:0:0-$v6Max") (ConvertTo-IpRangeComplement -Allowed @('0.0.0.0/0')) 'allowing all of IPv4 leaves only IPv6 blocked'
foreach ($bad in @('10.2.0', 'banana', '10.2.0.2/33', '10.2.0.2/x', '')) {
    $threw = $false
    try { ConvertTo-IpRangeComplement -Allowed @($bad) | Out-Null } catch { $threw = $true }
    Assert-True $threw "rejects '$bad'"
}

# --- Port ranges -------------------------------------------------------------------------------------------------
Assert-Equal @('1-8079', '8081-65535') (ConvertTo-PortRangeComplement -Excluded 8080) 'leaves out the Web UI port'
Assert-Equal @('1-8079', '8082-65535') (ConvertTo-PortRangeComplement -Excluded 8081, 8080, 8080) 'leaves out adjacent and repeated ports'
Assert-Equal @('2-8079', '8081-65534') (ConvertTo-PortRangeComplement -Excluded 1, 8080, 65535) 'handles the first and last port'
Assert-Equal @('1-65535') (ConvertTo-PortRangeComplement -Excluded @()) 'covers every port when nothing is left out'
Assert-Equal @('1', '3-65535') (ConvertTo-PortRangeComplement -Excluded 2, 0, 70000) 'writes a one-port gap alone and ignores invalid ports'

# --- Reading the lock state --------------------------------------------------------------------------------------
$description = "Added by sync-ports firewall-lock.ps1. Blocks this qBittorrent on every local address except loopback and the VPN adapter's. " +
    "Interface: ProtonVPN; allowed addresses: 10.2.0.2, 2001:db8::2:2; run firewall-lock.ps1 again if Proton changes them."
$global:SyncPortsTestRules = @()
$global:SyncPortsTestAddresses = @()
function Get-NetFirewallRule { param($Group, $ErrorAction) if ($Group -eq (Get-QbtFirewallLockGroup)) { return $global:SyncPortsTestRules } }
function Get-NetIPAddress { param($InterfaceAlias, $ErrorAction) if ($InterfaceAlias -eq 'ProtonVPN') { return $global:SyncPortsTestAddresses } }
function New-TestAddress { param($IPAddress, $State = 'Preferred') [pscustomobject]@{ IPAddress = $IPAddress; AddressState = $State } }

Assert-True ($null -eq (Get-QbtFirewallLockState)) 'no lock rules means no lock state'

$global:SyncPortsTestRules = @(1..6 | ForEach-Object { [pscustomobject]@{ Description = $description; Enabled = 'True' } })
$global:SyncPortsTestAddresses = @((New-TestAddress '10.2.0.2'), (New-TestAddress 'fe80::1'), (New-TestAddress '10.2.0.9' 'Tentative'))
$state = Get-QbtFirewallLockState
Assert-True ($state.Rules -eq 6 -and $state.Disabled -eq 0 -and $state.InterfaceAlias -eq 'ProtonVPN') 'reads the rules and the adapter from the description'
Assert-Equal @('10.2.0.2', '2001:db8::2:2') $state.AllowedAddresses 'reads the allowed addresses'
Assert-True ($state.UnallowedAddresses.Count -eq 0) 'link-local and not-yet-usable addresses are not counted as blocked'

$global:SyncPortsTestAddresses = @((New-TestAddress '10.2.0.3'))
$global:SyncPortsTestRules[1].Enabled = 'False'
$state = Get-QbtFirewallLockState
Assert-Equal @('10.2.0.3') $state.UnallowedAddresses 'spots a new adapter address the lock would block'
Assert-True ($state.Disabled -eq 1) 'counts disabled rules'

$global:SyncPortsTestAddresses = @()
Assert-True ((Get-QbtFirewallLockState).UnallowedAddresses.Count -eq 0) 'nothing is flagged while the adapter is gone'

if ($global:SyncPortsTestFailures) {
    Write-Host "$($global:SyncPortsTestFailures) test(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host 'All firewall-lock tests passed.'
exit 0
