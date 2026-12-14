# Sync Ports

Keeps qBittorrent's listening port synchronized with the forwarded port reported by the Proton VPN Windows app. Runs in the background through Windows Task Scheduler.

The watcher sleeps until Windows reports a write to the Proton VPN log, instead of polling it. Windows sends that notification when its write cache flushes, usually 5-8 seconds after Proton writes, so a new forwarded port typically reaches qBittorrent within about 10 seconds. The watcher also re-reads the log every 30 seconds in case a notification is missed, and checks qBittorrent's connection status every 15 seconds.

Automatic recovery is enabled by default: if an established forwarded port becomes stale, or qBittorrent stays firewalled with active torrents, the watcher restarts the configured Proton VPN service after a grace period. Recovery attempts have a cooldown. Proton VPN auto-connect must be enabled to restore the connection after a restart.

## Windows port reservations (WSL, Docker, Hyper-V)

The Windows NAT driver used by WSL, Docker and Hyper-V (`winnat`) reserves blocks of 100 ports from the dynamic range (49152-65535), separately for TCP and UDP. If Proton's forwarded port falls inside one, Windows refuses the bind and qBittorrent shows Offline (its log says `Failed to listen ... forbidden by its access permissions`). Proton forwards public port N to local port N, so the port cannot be remapped.

Before giving qBittorrent a port, and whenever qBittorrent reports `disconnected` (including after it restarts), the watcher:

1. Checks the port against `netsh interface ipv4 show excludedportrange` for UDP and TCP, and tries a test bind on qBittorrent's address.
2. On a real collision only, restarts `winnat` to release its reservations. WSL/Docker NAT networking drops for a moment.
3. Gives qBittorrent the port right away. A socket that is already open survives the reservations WSL/Docker make again shortly afterwards. qBittorrent ignores an unchanged port, so the watcher switches to a neighbouring port for a moment to force a rebind.
4. Confirms qBittorrent reports `connected` or `firewalled`, and repeats once if not. After that it logs an error and waits `BIND_RETRY_COOLDOWN_SECONDS` (default 600) before trying the same port again.

Restarting `winnat` needs administrator rights, which the scheduled task has. Set `WINNAT_AUTO_RESTART=false` to only log collisions. Administered exclusions (marked `*` by `netsh`) are not released by a restart and are reported instead.

## qBittorrent stuck after a Proton reconnect

When Proton VPN reconnects, it removes and recreates the `ProtonVPN` adapter that qBittorrent is bound to. qBittorrent can come out of that wedged. It still listens on the forwarded port, but its DHT stays at 0 nodes, it opens no peer connections and stays firewalled, and even its own shutdown hangs. Changing the port or turning DHT off and on does not help; restarting qBittorrent does.

**Cause:** Proton's split tunneling in include mode ("only selected apps use the VPN"). On every connect and reconnect, Proton removes and recreates its per-app filters, and an included app that is running at that moment can lose all incoming UDP until it is restarted. TCP keeps working. A process that was started while its app was on the list keeps the problem even after the app is removed from the list. The investigation, evidence and a report sent to Proton are in [docs/qbt-wedge](docs/qbt-wedge/README.md).

**Recommended setup:**

1. Take qBittorrent off Proton's split-tunnel list, then restart qBittorrent.
2. In qBittorrent's advanced settings, set *Network interface* to `ProtonVPN` and *Optional IP address to bind to* to *All addresses*. Do not pick a specific IP or "All IPv4 addresses": if the adapter has no address when the setting is applied, qBittorrent may then use any interface.
3. Turn on *Reannounce to all trackers when IP or port changed*. Without it, trackers keep the old port after a reconnect and qBittorrent can sit firewalled with no peers for many minutes.
4. Run `firewall-lock.ps1` (below), because off the list Proton's kill switch no longer covers qBittorrent.

In testing with this setup, reconnects (including several in quick succession) no longer wedged qBittorrent, and it was connected again about a minute and a half after a new forwarded port. The restart below remains as a fallback.

A working qBittorrent finds DHT nodes within seconds, even right after a port change. So when qBittorrent reports 0 DHT nodes for `QBT_STALL_GRACE_SECONDS` (default 180) while Proton's forwarded port is active, the watcher:

1. Sends its own DHT ping to qBittorrent's bootstrap nodes from the address qBittorrent listens on. If none answers, the tunnel is the problem: qBittorrent is left alone and the usual Proton recovery applies.
2. Otherwise asks qBittorrent to quit through the Web UI, waits up to 45 seconds, and force-closes it if it has not exited.
3. Starts qBittorrent again as you, unelevated, through the `SyncPorts-Launch-qBittorrent` scheduled task that setup registers (or through Explorer if that task is missing).

Restarts are at least `QBT_RESTART_COOLDOWN_SECONDS` (default 1800) apart. After two restarts in a row that do not bring DHT back, the watcher stops restarting qBittorrent and logs an error until DHT works again. While it is handling a stalled qBittorrent, the watcher does not restart Proton VPN for a firewalled qBittorrent, because a reconnect only recreates the adapter again. Set `QBT_AUTO_RESTART=false` to only log the stall. Nothing happens when DHT is turned off in qBittorrent.

## Locking qBittorrent to the VPN (firewall)

qBittorrent's *Network interface* setting binds its torrent traffic to the `ProtonVPN` adapter, and when that adapter is gone qBittorrent has nothing to send from. Its other web traffic (RSS feeds, adding torrents from a URL, search, update checks) is not bound, and if qBittorrent is not on Proton's split-tunnel list that traffic takes the normal route. `firewall-lock.ps1` adds Windows Firewall rules so nothing from qBittorrent can leave except through the tunnel:

```powershell
.\firewall-lock.ps1
```

Run it from an elevated PowerShell while Proton VPN is connected. For each qBittorrent executable (the one serving `QBT_URL`, plus any other running qBittorrent, such as the diagnostic instance) it adds three block rules, outbound, inbound UDP and inbound TCP, covering every local address except the adapter's current addresses and loopback. Inbound TCP to the Web UI ports in `QBT_URL` and `DIAG_QBT_URL` is left alone. A block rule beats any allow rule, so the lock holds even if qBittorrent's binding is reset. Before touching qBittorrent, the script puts the same rule on a copy of `curl.exe` and checks that it blocks the default route but not the tunnel; if not, it changes nothing.

Because it allows only the adapter's own addresses, the lock fails closed: if Proton ever gives the adapter a different address, qBittorrent is cut off until you run `firewall-lock.ps1` again. The watcher checks this whenever the adapter changes and logs a warning, and `status.ps1` shows the lock as `FirewallLock`. With the lock on and qBittorrent off Proton's split-tunnel list, RSS feeds and URL downloads stop working. Remove the lock with `.\firewall-lock.ps1 -Remove`; `uninstall-task.ps1` leaves it in place.

## Diagnostics

The watcher can record what happens around a reconnect and a stall. It was used to find the cause above, and it stays on so future problems can be diagnosed. Each capture is a folder under `%LOCALAPPDATA%\sync-ports\diag` named after its time and kind; the newest `DIAG_KEEP` (default 10) are kept. Folders with any other name are left alone.

- **Reconnect capture.** When Windows reports that the `ProtonVPN` adapter changed (or, as a fallback, when Proton's forwarded port changes), the watcher captures packets for 3 minutes after the adapter settles: UDP through the tunnel and anything on qBittorrent's port, at the network adapters. It also writes `timeline.csv` with qBittorrent's DHT nodes, connection status and external IP every 5 seconds, before/after snapshots, and copies of Proton's and qBittorrent's logs (Proton's rotate within hours). If qBittorrent's DHT recovered, the packet capture is deleted and the rest kept.
- **Stall capture.** Before restarting a stuck qBittorrent, the watcher captures packets on its port across the whole network stack (so dropped packets show where they were dropped) while it turns DHT off and on, writes snapshots of qBittorrent's sockets, threads, the adapter and routes, dumps the stuck process, and copies the logs. If turning DHT off and on brought it back, qBittorrent is not restarted. If qBittorrent's shutdown then hangs, the hung process is dumped too before it is force-closed.

Packet captures use the built-in `pktmon` and need administrator rights, which the scheduled task has; the watcher tests `pktmon` at startup and logs the result. They are saved as `.etl` and converted to `.pcapng` for Wireshark, plus `*-drops.pcapng` and pktmon's counters with drop reasons. A capture is skipped if `pktmon` has filters Sync Ports did not add. Dumps leave out memory-mapped torrent data, but still hold the Web UI login and other private data: keep them private, and share them only with a developer who asks.

Settings: `DIAG_ENABLED` (default `true`), `DIAG_RECONNECT_CAPTURE` (default `true`), `DIAG_DUMP` (default `true`), `DIAG_KEEP` (default 10), `DIAG_DIR`, `DIAG_EXTRA_LOG_DIRS` (semicolon-separated folders whose recent files are copied too, such as a diagnostic qBittorrent build's `diag` folder), `DIAG_QBT_URL` (the Web UI of a diagnostic qBittorrent, below) and `DIAG_WFP_AUDIT` (default `false`; when `true`, Windows Filtering Platform packet-drop auditing is turned on during a stall capture and restored afterwards, and qBittorrent's drop events from the Security log are saved).

### Diagnostic qBittorrent instance

To compare against the main client, a second qBittorrent can run alongside it: the diagnostic 5.3.1 build from the `diag-5.3.1` branch of [gabekao/qBittorrent](https://github.com/gabekao/qBittorrent/tree/diag-5.3.1) (see its `DIAG-BUILD.md`), which logs libtorrent's DHT traffic, network errors, counters and shutdown steps to `profile\qBittorrent\data\diag`. It reports the same version as the official 5.3.1. Run it in portable mode from its own folder, bound to the `ProtonVPN` adapter on a port Proton does not forward, with UPnP, local peer discovery, RSS, update checks and GeoIP lookups off, and its Web UI on `127.0.0.1:8081`. Keeping it off Proton's split-tunnel list also shows whether Proton's per-app handling matters.

With `DIAG_QBT_URL=http://127.0.0.1:8081` and its `diag` folder in `DIAG_EXTRA_LOG_DIRS`, the watcher records its DHT nodes and status next to the main client's in every timeline and snapshot and copies its logs. The watcher only ever restarts, dumps or captures the qBittorrent serving the Web UI at `QBT_URL` (or `QBT_APP_PATH`); a qBittorrent started from another folder is left alone.

To remove it: close it, delete its folder and anything you set up to start it, and remove the two `DIAG_` lines from `.env`.

## Setup on another Windows PC

1. Install Proton VPN and qBittorrent. Sign in to Proton VPN, enable port forwarding and auto-connect, and connect to a server that supports port forwarding. Keep the Proton VPN app running during setup.
2. In qBittorrent, enable the Web UI and set a username and password. For a local installation, use `http://localhost:8080` (or your configured port).
3. Clone this repo or download and extract its ZIP to a permanent folder owned by your Windows user.
4. Double-click `setup.bat`, approve the Windows administrator prompt, and enter the Web UI URL and credentials.

Use a Windows administrator account that also runs Proton VPN and qBittorrent. Do not supply a different account at the administrator prompt. Windows PowerShell 5.1 is sufficient; the scheduled task uses PowerShell 7 if installed. Docker is not required.

Setup saves a local `.env`, verifies the Web UI login, installs and starts `SyncPorts-ProtonVPN-qBittorrent`, registers `SyncPorts-Launch-qBittorrent` (no triggers; the watcher uses it to relaunch qBittorrent), and checks for a fresh watcher heartbeat. Automatic Proton VPN recovery needs no extra opt-in. The watcher also disables qBittorrent UPnP by default when applying the forwarded port.

The task starts again 30 seconds after you log in. While you are logged in, Task Scheduler also checks every 5 minutes and relaunches the watcher if it has exited, crashed or been stopped; when the watcher is already running, the check does nothing. To pause syncing, disable the task (`Disable-ScheduledTask SyncPorts-ProtonVPN-qBittorrent` as administrator) rather than only stopping it. Keep the folder in place. To move it or update settings, rerun `setup.bat` from the desired folder; existing `.env` settings are preserved. A heartbeat confirms the watcher started, not that a forwarded port is already available.

## Configuration and status

`.env.example` documents the basic settings. Setup detects the running Proton VPN client's executable path when creating `.env`; set `PROTON_APP_PATH` manually if needed so recovery can reopen a closed client. Optional overrides include `PROTONVPN_LOG_PATH`, `PROTON_SERVICE_NAMES` (default: `ProtonVPN Service`), `SYNC_POLL_SECONDS` (fallback log re-read, default 30), `QBT_POLL_SECONDS` (qBittorrent status check, default 15), `WINNAT_AUTO_RESTART` (default `true`), `BIND_RETRY_COOLDOWN_SECONDS` (default 600), `QBT_BIND_ADDRESS` (the IPv4 address for the test bind and the DHT check; by default it is read from the adapter qBittorrent is bound to), `QBT_AUTO_RESTART` (default `true`), `QBT_STALL_GRACE_SECONDS` (default 180), `QBT_RESTART_COOLDOWN_SECONDS` (default 1800) and `QBT_APP_PATH` (qBittorrent's executable; by default the running one, else `C:\Program Files\qBittorrent\qbittorrent.exe`). Process environment variables override `.env` values.

To inspect the watcher, open PowerShell in the repo folder and run:

```powershell
.\status.ps1
```

Logs and heartbeat state are stored under `%LOCALAPPDATA%\sync-ports`. If setup fails, correct the reported prerequisite or edit `.env`, then rerun it.

## Remove

Open PowerShell as administrator in this folder and run:

```powershell
.\uninstall-task.ps1
```

This stops and removes the watcher task and removes the qBittorrent relaunch task. qBittorrent keeps running, and local configuration and logs remain available.

## Credentials

Never publish `.env`: it contains your Web UI password in plain text. Git ignores it, and setup restricts a newly created file to your user, Administrators and SYSTEM. Only share the scripts and `.env.example`; each PC should create its own configuration. Keep the scripts in a trusted folder because the task runs with administrator privileges.
