# Configuration

[Guide](README.md) · [Recovery](recovery.md) · [Firewall](firewall.md) · [Diagnostics](diagnostics.md)

Edit `.env` in the installation folder and rerun `setup.bat`. Setup preserves the file and restarts the watcher. Nonblank process environment variables override `.env` values. Blank or missing entries fall back to the defaults below.

Use one `KEY=value` per line. Quote values to preserve leading or trailing spaces. Use `true` or `false` for switches. For custom paths, enter full paths. The reader does not expand `%LOCALAPPDATA%` in your file.

## Before the first run

Normally, [setup](../README.md#quick-setup) asks for your Web UI details and creates `.env` with access restricted to your account, Administrators and SYSTEM. It also tries to detect the running Proton VPN client’s path.

To choose settings before the watcher starts, copy [`.env.example`](../.env.example) to `.env` in a private folder. **Restrict access before entering credentials.** Setup uses an existing file as-is, including its permissions. Fill in `QBT_USER` and `QBT_PASS`, check `QBT_URL`, then set any overrides. For example, to disable diagnostic captures, change the existing line to `DIAG_ENABLED=false`. Run `setup.bat`.

Git ignores `.env`. It contains the password in plain text. Never publish it.

## qBittorrent

| Key | Default | Purpose |
| --- | --- | --- |
| `QBT_URL` | `http://localhost:8080` | Web UI base URL. Use HTTPS for a remote Web UI. |
| `QBT_USER` | Required | Web UI username |
| `QBT_PASS` | Required | Web UI password |
| `QBT_APP_PATH` | Auto-detect | Full path to the managed executable. Set this explicitly if you run multiple copies. |
| `QBT_DISABLE_UPNP` | `true` | Turn off UPnP / NAT-PMP when applying the forwarded port. |
| `QBT_BIND_ADDRESS` | Auto-detect | IPv4 override for the watcher's bind test and DHT probe. Configure the client's own interface in qBittorrent. |
| `QBT_AUTO_RESTART` | `true` | Restart the client after a [confirmed stall](recovery.md#qbittorrent-stalls). |
| `WINNAT_AUTO_RESTART` | `true` | Restart Windows NAT to resolve a [port collision](recovery.md#windows-port-conflicts). |

Without `QBT_APP_PATH`, the watcher looks for the local process serving the Web UI port, then the standard installation paths, then a running qBittorrent process. The standard 64-bit path is `C:\Program Files\qBittorrent\qbittorrent.exe`.

## Proton VPN and log paths

The defaults below use the signed-in user’s local application data folder.

| Key | Default | Purpose |
| --- | --- | --- |
| `PROTON_AUTO_RECONNECT` | `true` | Allow [Proton service recovery](recovery.md#proton-reconnects). |
| `PROTON_SERVICE_NAMES` | `ProtonVPN Service` | Comma-separated Windows service names |
| `PROTON_APP_PATH` | Unset unless detected by setup | Executable to relaunch if the client closed |
| `PROTONVPN_LOG_PATH` | `%LOCALAPPDATA%\Proton\Proton VPN\Logs\client-logs.txt` | Input log for port changes |
| `SYNC_LOG_PATH` | `%LOCALAPPDATA%\sync-ports\watch.log` | Watcher actions and errors |
| `SYNC_STATUS_PATH` | `%LOCALAPPDATA%\sync-ports\watch-status.json` | Heartbeat and state for `status.ps1` |

## Timing

All values are whole seconds. The minimum is the smallest accepted value.

| Key | Default | Minimum | Controls |
| --- | ---: | ---: | --- |
| `SYNC_HEARTBEAT_SECONDS` | 300 | 5 | Periodic status writes |
| `SYNC_POLL_SECONDS` | 30 | 1 | Fallback Proton log reads |
| `QBT_POLL_SECONDS` | 15 | 5 | qBittorrent status checks |
| `PROTON_PORT_STALE_SECONDS` | 180 | 1 | Maximum age of the latest port entry |
| `QBT_FIREWALL_GRACE_SECONDS` | 180 | 10 | Wait after a firewalled connection with active torrents or a stale port before Proton recovery |
| `RECONNECT_COOLDOWN_SECONDS` | 300 | 30 | Minimum interval between Proton reconnect attempts |
| `BIND_RETRY_COOLDOWN_SECONDS` | 600 | 60 | Wait before retrying a failed bind on the same port |
| `QBT_STALL_GRACE_SECONDS` | 180 | 60 | Time at zero DHT nodes before testing reachability |
| `QBT_RESTART_COOLDOWN_SECONDS` | 1800 | 300 | Minimum interval between qBittorrent restarts |

## Diagnostics

[What gets recorded](diagnostics.md) explains capture scope, retention and privacy.

| Key | Default | Purpose |
| --- | --- | --- |
| `DIAG_ENABLED` | `true` | Enable reconnect and stall diagnostics. |
| `DIAG_RECONNECT_CAPTURE` | `true` | Capture adapter or forwarded port changes. |
| `DIAG_DUMP` | `true` | Save memory dumps during stalls and hung shutdowns. |
| `DIAG_KEEP` | `10` | Number of automatic incident folders to retain, minimum 1. |
| `DIAG_DIR` | `%LOCALAPPDATA%\sync-ports\diag` | Parent folder for captures |
| `DIAG_EXTRA_LOG_DIRS` | Unset | Additional folders to copy recent files from, separated by semicolons |
| `DIAG_QBT_URL` | Unset | Local Web UI of a [second instance](diagnostics.md#diagnostic-qbittorrent-instance) |
| `DIAG_WFP_AUDIT` | `false` | Temporarily enable Windows Filtering Platform packet-drop auditing during a stall capture. |
