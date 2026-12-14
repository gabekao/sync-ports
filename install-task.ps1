[CmdletBinding()]
param(
    [string]$TaskName = "SyncPorts-ProtonVPN-qBittorrent",
    [string]$LegacyTaskName = "SyncPorts-PIA-qBittorrent"
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\sync-common.ps1"

$watchScriptPath = Join-Path $PSScriptRoot "watch-port.ps1"
if (-not (Test-Path -LiteralPath $watchScriptPath)) {
    throw "watch-port.ps1 not found at '$watchScriptPath'."
}

$powerShellCommand = Get-Command pwsh -ErrorAction SilentlyContinue
$powerShellExe = if ($powerShellCommand) { $powerShellCommand.Source } else { "powershell.exe" }

$userId = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction `
    -Execute $powerShellExe `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$watchScriptPath`"" `
    -WorkingDirectory $PSScriptRoot

$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$logonTrigger.Delay = "PT30S"

# Watchdog: relaunch the watcher within 5 minutes if it exits or is killed. While it runs,
# MultipleInstances IgnoreNew makes each firing a no-op. With no -RepetitionDuration the
# repetition never ends.
$restartTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5)
$trigger = @($logonTrigger, $restartTrigger)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -DontStopOnIdleEnd `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -StartWhenAvailable `
    -Hidden

$principal = New-ScheduledTaskPrincipal `
    -UserId $userId `
    -LogonType Interactive `
    -RunLevel Highest

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description "Keeps qBittorrent listen port synced with Proton VPN forwarded port via Proton VPN app log parsing, restarts winnat when the port is reserved by WSL/Docker NAT, and restarts Proton VPN services to recover a dead forwarded port. Relaunches the watcher every 5 minutes if it is not running." `
    -Force | Out-Null

if ($TaskName -ne $LegacyTaskName) {
    $legacyTask = Get-ScheduledTask -TaskName $LegacyTaskName -ErrorAction SilentlyContinue
    if ($legacyTask) {
        Stop-ScheduledTask -TaskName $LegacyTaskName
        Unregister-ScheduledTask -TaskName $LegacyTaskName -Confirm:$false
        Write-Host "Removed legacy scheduled task '$LegacyTaskName'."
    }
}

Write-Host "Scheduled task '$TaskName' created or updated for user '$userId'."
Write-Host "Executable: $powerShellExe"

# The watcher runs this task to start qBittorrent again, unelevated, after restarting a wedged qBittorrent.
$configuredAppPath = ""
$qbtUrl = ""
try {
    $installConfig = Get-SyncConfig -ScriptRoot $PSScriptRoot
    $configuredAppPath = $installConfig.QbtAppPath
    $qbtUrl = $installConfig.QbtUrl
}
catch {
    # No usable .env yet; detect qBittorrent instead.
}
$qbtAppPath = Resolve-QbtAppPath -ConfiguredPath $configuredAppPath -QbtUrl $qbtUrl
if ($qbtAppPath -and (Test-Path -LiteralPath $qbtAppPath)) {
    if (Register-QbtLaunchTask -AppPath $qbtAppPath -UserId $userId) {
        Write-Host "Scheduled task 'SyncPorts-Launch-qBittorrent' registered to relaunch '$qbtAppPath'."
    }
}
else {
    Write-Host "qBittorrent was not found, so the relaunch task was not registered. If the watcher restarts qBittorrent it will start it through Explorer. Set QBT_APP_PATH and rerun setup to register it."
}
