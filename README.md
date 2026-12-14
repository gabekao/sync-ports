# Sync Ports

Sync Ports automatically sets qBittorrent’s listening port to the port forwarded by Proton VPN on Windows. It watches Proton’s log and updates qBittorrent through its Web UI, usually within 10 seconds of a port change.

## Quick setup

Use the same Windows administrator account that runs both apps. Windows PowerShell 5.1 is enough.

> [!IMPORTANT]
> Setup stores your Web UI password in `.env`. [Diagnostics](docs/diagnostics.md) are on by default and can save packet captures and memory dumps containing credentials. Keep these files private. To opt out before the first run, [prepare `.env` manually](docs/configuration.md#before-the-first-run) with `DIAG_ENABLED=false`.

1. In **Proton VPN**, enable port forwarding and auto-connect. Connect to a server that supports forwarding and leave the app running.
2. In **qBittorrent**, enable the Web UI, set a username and password, and check the URL (usually `http://localhost:8080`).
3. Clone or extract this repository into a permanent, trusted folder. The scheduled task runs scripts from that folder with administrator privileges.
4. Double-click **`setup.bat`**, approve the administrator prompt and enter the Web UI details if prompted. Setup verifies the login and starts the watcher.

## Recommended qBittorrent settings

In qBittorrent’s **Advanced** settings, use these values.

| Setting | Value |
| --- | --- |
| Network interface | `ProtonVPN` |
| Optional IP address to bind to | All addresses |
| Reannounce to all trackers when IP or port changed | Enabled |

If you use Proton’s **include-only split tunneling**, follow the [firewall setup](docs/firewall.md) before removing qBittorrent from the list. Restart qBittorrent after removal. This avoids a [reconnect problem that can stop incoming UDP](docs/qbt-wedge/README.md).

## Check the connection

Run `.\status.ps1` in PowerShell from the installation folder. Look for `EffectiveState` = `running` and `ProtonPortState` = `active`. Compare `LastAppliedPort` with the port shown in Proton VPN.

[Automatic recovery](docs/recovery.md) can restart Proton VPN, qBittorrent or Windows NAT. A NAT restart briefly interrupts WSL and Docker networking. To change these defaults, edit `.env` and rerun `setup.bat`.

## More help

- [Troubleshooting](docs/README.md) · [Pause and resume](docs/README.md#pause-and-resume) · [Uninstall](docs/README.md#uninstall)
- [Settings and defaults](docs/configuration.md) · [Recovery](docs/recovery.md) · [Firewall](docs/firewall.md) · [Diagnostics](docs/diagnostics.md)
- [Split-tunneling investigation](docs/qbt-wedge/README.md) · [Proton bug report](docs/qbt-wedge/proton-report.md)
