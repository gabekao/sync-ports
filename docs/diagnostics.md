# Diagnostics

[Guide](README.md) · [All diagnostic settings](configuration.md#diagnostics) · [Recovery](recovery.md) · [Investigation](qbt-wedge/README.md)

**Diagnostics are on by default.** Captures can contain network traffic, external addresses, paths and logs. Memory dumps can contain the Web UI password even though the dumper excludes memory-mapped torrent data. Keep the entire capture folder private.

## Choose what to collect

Edit `.env` and rerun `setup.bat`. To change defaults before setup, follow the [first-run instructions](configuration.md#before-the-first-run).

| Goal | Setting |
| --- | --- |
| Disable reconnect and stall diagnostics | `DIAG_ENABLED=false` |
| Keep diagnostics without memory dumps | `DIAG_DUMP=false` |
| Capture stalls only | `DIAG_RECONNECT_CAPTURE=false` |
| Keep fewer automatic incident folders | Set `DIAG_KEEP` to a positive number below 10 |

The watcher writes timestamped folders under `%LOCALAPPDATA%\sync-ports\diag` unless you set `DIAG_DIR`. It keeps the newest 10 automatic incidents by default and leaves differently named folders alone. Disabling diagnostics or uninstalling the watcher leaves existing files on disk.

## Reading a capture

Start with `timeline.csv`. Compare the port and DHT node count before and after the reconnect. Check connection status and the external IP, then compare the snapshots and copied logs. Proton’s own logs can rotate within hours.

The elevated watcher tests Windows Packet Monitor (`pktmon`) at startup. If it finds filters it did not create, it skips packet capture. Look for `.etl` files, `.pcapng` files for Wireshark, `*-drops.pcapng` and packet counters with drop reasons. The investigation includes [two Python tools for inspecting captures](qbt-wedge/README.md#artifacts).

## Reconnect captures

A change to the `ProtonVPN` adapter starts a capture. A forwarded port change can also trigger one. The watcher records tunnel UDP and traffic matching the monitored ports at the network adapters for three minutes after the adapter settles. This can include traffic from other apps.

The watcher samples status every five seconds and saves before-and-after snapshots plus Proton and qBittorrent logs. If the final sample shows DHT nodes again, it normally discards the packet files and keeps the other evidence. If a stall interrupts the capture, it keeps the packets.

## Stall captures

Before a [stall restart](recovery.md#qbittorrent-stalls), the watcher captures the listening port across the network stack for about 30 seconds. It turns DHT off and back on to observe bootstrap queries and replies. It saves socket, thread, adapter and route information, copies logs and normally writes `qbittorrent-stalled.dmp`.

If DHT recovers, the watcher leaves the client running. If shutdown hangs during a restart, it can also save `qbittorrent-shutdown-hung.dmp` before force-closing the process.

`DIAG_WFP_AUDIT=true` temporarily changes Windows Filtering Platform packet-drop auditing during a stall capture. The watcher attempts to restore the previous policy and saves relevant Security log events. This option is off by default.

## Diagnostic qBittorrent instance

For a side-by-side comparison, the [diagnostic 5.3.1 build](https://github.com/gabekao/qBittorrent/tree/diag-5.3.1) logs libtorrent traffic, network errors, counters and shutdown steps under `profile\qBittorrent\data\diag`. See `DIAG-BUILD.md` in that branch. It reports the same version as the official client.

1. Run the second copy in portable mode from its own folder. Set `QBT_APP_PATH` to the main executable so the watcher can identify it even when the main Web UI is unavailable.
2. Bind the second copy to `ProtonVPN` on an unforwarded port. Disable UPnP, local peer discovery, RSS, update checks and GeoIP. For the comparison in the investigation, the second client was outside Proton’s include list.
3. Keep its Web UI on loopback only, for example `127.0.0.1:8081`. The watcher requests its status without credentials. Set `DIAG_QBT_URL=http://127.0.0.1:8081` and add the full path of its log folder to `DIAG_EXTRA_LOG_DIRS`.
4. Rerun setup. Timelines and snapshots now include the second client’s status and DHT count. If using the [firewall lock](firewall.md), refresh it with both clients running.

To retire the second instance, close it, remove its startup entry and portable folder, clear its diagnostic settings and rerun setup. Refresh the firewall lock if needed.
