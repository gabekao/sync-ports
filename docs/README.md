# Sync Ports guide

[Quick setup](../README.md#quick-setup) · [Settings](configuration.md) · [Recovery](recovery.md) · [Firewall](firewall.md) · [Diagnostics](diagnostics.md)

## Troubleshooting

Run `.\status.ps1` from the installation folder. The watcher reports its last recorded state, so a recent change can take time to appear. Check `LastHeartbeatAt` and `LastError` first.

| What you see | What to check |
| --- | --- |
| Setup cannot log in | Open the Web UI at `QBT_URL`. Check the [credentials in `.env`](configuration.md#qbittorrent) and rerun `setup.bat`. |
| `EffectiveState` is `stale-heartbeat` or `not-running` | Check `TaskState` and the [watcher log](#logs). Rerun setup if the folder moved or the task is missing. |
| The watcher is running but the port is missing | Confirm Proton shows a forwarded port. Check `ProtonVpnLogPath` and [how the watcher reads the log](recovery.md#port-updates). |
| qBittorrent is offline or `BindFailedPort` is set | Check `LastPortReservation` for a [Windows port conflict](recovery.md#windows-port-conflicts). |
| `FirewallLock` says `BLOCKING` | The adapter has an address outside the existing rules. [Refresh the lock](firewall.md#refresh-or-remove-the-lock). |
| No peers after a reconnect | Check [re-announcing and split tunneling](firewall.md). If `DhtNodes` stays at zero, check [stall recovery](recovery.md#qbittorrent-stalls). |
| A restart did not help | Review the [local capture timeline](diagnostics.md#reading-a-capture) and the [split-tunneling investigation](qbt-wedge/README.md). |

## Logs

The default folder is `%LOCALAPPDATA%\sync-ports`. `watch.log` records actions and errors. `watch-status.json` holds the latest heartbeat. `.\status.ps1` shows the actual paths as `LogPath` and `StatusPath`. To read the last 40 lines at the default location, run the following in PowerShell.

```powershell
Get-Content "$env:LOCALAPPDATA\sync-ports\watch.log" -Tail 40
```

Keep logs and status output private. Redact addresses, ports, usernames and local paths before sharing excerpts.

## Startup and updates

Setup starts `SyncPorts-ProtonVPN-qBittorrent` immediately and checks for a fresh heartbeat. At subsequent logins, the watcher starts after 30 seconds. Task Scheduler tries again every five minutes while you are signed in and skips the launch if the watcher is already running. It uses PowerShell 7 when available.

Setup also registers `SyncPorts-Launch-qBittorrent` when it finds the executable. This task has no schedule. The watcher calls it to restart qBittorrent without administrator privileges.

After moving the installation or editing [`.env`](configuration.md), rerun `setup.bat` from the intended folder. Setup reuses the existing file, including the credentials.

## Pause and resume

Stopping the task alone lets the five-minute trigger start it again. To pause, open PowerShell as administrator and run both commands.

```powershell
Disable-ScheduledTask -TaskName SyncPorts-ProtonVPN-qBittorrent
Stop-ScheduledTask -TaskName SyncPorts-ProtonVPN-qBittorrent
```

To resume immediately, run both commands below.

```powershell
Enable-ScheduledTask -TaskName SyncPorts-ProtonVPN-qBittorrent
Start-ScheduledTask -TaskName SyncPorts-ProtonVPN-qBittorrent
```

## Uninstall

From the installation folder, run `.\uninstall-task.ps1` in PowerShell as administrator using the account that installed Sync Ports.

This removes both tasks and attempts to stop any packet capture the watcher left running. Proton VPN and qBittorrent stay open. The scripts, `.env`, logs, captures and [firewall rules](firewall.md#refresh-or-remove-the-lock) remain. If you want to remove the rules, run `.\firewall-lock.ps1 -Remove` before deleting the scripts.
