[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\sync-common.ps1"
if (-not (Test-IsElevated)) {
    throw 'Run this script in PowerShell as administrator, using the account that installed Sync Ports.'
}

$taskName = 'SyncPorts-ProtonVPN-qBittorrent'
$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($task) {
    # Disable first so the 5-minute restart trigger cannot relaunch the watcher before removal.
    Disable-ScheduledTask -TaskName $taskName | Out-Null
    Stop-ScheduledTask -TaskName $taskName
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host "Stopped and removed '$taskName'."
}
else {
    Write-Host 'Sync Ports task is not installed.'
}

$launchTaskName = 'SyncPorts-Launch-qBittorrent'
if (Get-ScheduledTask -TaskName $launchTaskName -ErrorAction SilentlyContinue) {
    # Not stopped first: its running instance is qBittorrent itself. Removing the task leaves it running.
    Unregister-ScheduledTask -TaskName $launchTaskName -Confirm:$false
    Write-Host "Removed '$launchTaskName'."
}
Write-Host 'Configuration, scripts and logs were kept. Proton VPN and qBittorrent were left running.'
