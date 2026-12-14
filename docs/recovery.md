# How port sync and recovery work

[Guide](README.md) · [Settings and timeouts](configuration.md#timing) · [Firewall](firewall.md) · [Diagnostics](diagnostics.md)

## Port updates

The watcher listens for writes to Proton VPN’s client log. Windows typically sends the notification when its write cache flushes, about 5–8 seconds after the write. The watcher also reads the log every 30 seconds in case a notification was missed and checks qBittorrent every 15 seconds.

It looks for the newest timestamped `Port pair` entry with matching public and local ports. It sends that port to qBittorrent through the Web UI and disables UPnP / NAT-PMP by default. Proton forwards the same port at both ends, so picking another local port would break forwarding.

Use `.\status.ps1` to compare `ProtonPortState`, `LastAppliedPort` and `PendingPort`. A fresh heartbeat confirms that the watcher started. It may still be waiting for the first usable port.

## Proton reconnects

With `PROTON_AUTO_RECONNECT=true`, the watcher can restart the configured Proton VPN service in either of these situations.

- **Stale port.** Once the watcher has applied a port, a log entry older than 180 seconds counts as stale. The watcher waits another 180 seconds before requesting recovery if the port stays stale.
- **Firewalled with active torrents.** qBittorrent stays firewalled for 180 seconds. The watcher defers this trigger while handling a suspected [DHT stall](#qbittorrent-stalls).

Reconnect attempts are at least five minutes apart by default. **Enable auto-connect in Proton VPN** so the client reconnects after the service restarts. If the app closed, the watcher can reopen it using `PROTON_APP_PATH`.

## Windows port conflicts

WSL, Docker and Hyper-V use Windows NAT (`winnat`). It can reserve blocks of 100 ports in the dynamic range (49152–65535), separately for TCP and UDP. If the forwarded port falls in one of those blocks, qBittorrent may show **Offline** and log `Failed to listen` with an access-permissions error.

Before applying a port, or when qBittorrent reports `disconnected`, the watcher checks TCP and UDP exclusions with `netsh interface ipv4 show excludedportrange` and tests the bind on qBittorrent’s address.

1. On a recoverable collision, the elevated watcher restarts `winnat`. **This briefly interrupts WSL and Docker NAT networking.** Administered exclusions marked `*` survive a restart, so the watcher reports them instead.
2. It applies the forwarded port immediately. If qBittorrent already has that port configured, the watcher briefly selects a neighboring port to force a fresh bind. An open socket can survive subsequent reservations.
3. It checks for `connected` or `firewalled` and retries once if needed. After a failed retry it waits 600 seconds before retrying the same port.

Set `WINNAT_AUTO_RESTART=false` to log collisions without restarting Windows NAT. Check `LastPortReservation`, `BindFailedPort` and `WinnatRestartCount` in the status output.

## qBittorrent stalls

A reconnect can leave qBittorrent listening on the right port while it stops receiving UDP. Existing TCP connections can still work. The [investigation](qbt-wedge/README.md) reproduced this with Proton’s include-only split tunneling. The [recommended settings](../README.md#recommended-qbittorrent-settings) also address a separate problem where trackers still have the old port.

With DHT enabled, the watcher looks for zero DHT nodes for 180 seconds while the applied port is active and qBittorrent reports `connected` or `firewalled`.

1. It pings DHT bootstrap nodes from qBittorrent’s address. If it cannot resolve a bound interface’s address, it skips the probe and restart. If the client uses any interface, the probe uses the default route.
2. If no node answers, the watcher treats this as a network problem and leaves qBittorrent running. Proton recovery can still apply.
3. If a node answers and [diagnostics](diagnostics.md#stall-captures) are enabled, the watcher records the stall and toggles DHT. If nodes return, it skips the restart.
4. Otherwise it requests shutdown through the Web UI, waits up to 45 seconds and force-closes a hung process. It relaunches qBittorrent as the signed-in user through `SyncPorts-Launch-qBittorrent`, falling back to Explorer if the task is missing.

Restarts are at least 30 minutes apart by default. After two consecutive restarts without recovery, the watcher logs an error and stops trying until DHT recovers. Check `DhtStallSince`, `DhtNodes` and `QbtRestartCount`. Set `QBT_AUTO_RESTART=false` to log stalls without restarting the client.
