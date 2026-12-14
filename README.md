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

A working qBittorrent finds DHT nodes within seconds, even right after a port change. So when qBittorrent reports 0 DHT nodes for `QBT_STALL_GRACE_SECONDS` (default 180) while Proton's forwarded port is active, the watcher:

1. Sends its own DHT ping to qBittorrent's bootstrap nodes from the address qBittorrent listens on. If none answers, the tunnel is the problem: qBittorrent is left alone and the usual Proton recovery applies.
2. Otherwise asks qBittorrent to quit through the Web UI, waits up to 45 seconds, and force-closes it if it has not exited.
3. Starts qBittorrent again as you, unelevated, through the `SyncPorts-Launch-qBittorrent` scheduled task that setup registers (or through Explorer if that task is missing).

Restarts are at least `QBT_RESTART_COOLDOWN_SECONDS` (default 1800) apart. After two restarts in a row that do not bring DHT back, the watcher stops restarting qBittorrent and logs an error until DHT works again. While it is handling a stalled qBittorrent, the watcher does not restart Proton VPN for a firewalled qBittorrent, because a reconnect only recreates the adapter again. Set `QBT_AUTO_RESTART=false` to only log the stall. Nothing happens when DHT is turned off in qBittorrent.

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
