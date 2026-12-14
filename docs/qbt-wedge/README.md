# qBittorrent loses all UDP after a Proton VPN reconnect (Windows)

In Proton VPN's split tunneling **include mode**, a running app can stop receiving UDP on every socket when Proton reapplies its per-app filters. TCP keeps working. Restarting the app after the filters are in place restores UDP.

[Guide](../README.md) · [Firewall setup](../firewall.md) · [Diagnostic captures](../diagnostics.md)

## Outcome

- Removing both qBittorrent instances from Proton's split-tunnel list and restarting them prevented the UDP failure in repeated tests.
- Both clients had `reannounce_when_address_changed` enabled. In a single reconnect test the adapter disappeared for 7 s. The watcher applied a new forwarded port after 27 s. The main client connected 82 s later with 40 peers and DHT rebuilding, without a restart or manual re-announce. With the setting off, it had stayed firewalled with no peers for over 7 minutes.
- The Windows Firewall lock (`firewall-lock.ps1`) covered both executables. Its self-test passed. TCP peers stayed connected through the tunnel and an RSS refresh over the default route failed.
- **Two switches 7 s apart.** The main client had restarted after removal and recovered. The diagnostic process had started while listed and survived two earlier reconnects after removal. This time its UDP receive counters froze while `dht_messages_out` kept rising. Shutdown hung. After a forced restart it reached 128 DHT nodes in 15 s. This suggests that removing an app from the list can leave its running process affected.
- **Three switches 8 s apart.** Both processes had now started off the list. Both kept receiving UDP. The diagnostic client reached 264 DHT nodes in about 20 s. After another forwarded port change, the main client connected again in about 85 s with no intervention. Its DHT count stayed near 25–35 for several minutes, even as peers connected through tracker announces.
- See the [redacted report sent to Proton](proton-report.md).

## Confirmation

Adding the healthy diagnostic instance to the include list triggered a reconnect. Proton logged creation of its redirect filters. The process was still running, and libtorrent recorded the following changes.

- `net.on_udp_counter` (UDP packets received) frozen at 56135, `dht.dht_messages_in` and `utp.utp_packets_in` frozen.
- `dht.dht_messages_out` still rising (14990 → 15461 in a minute) with `dht_messages_out_dropped` unchanged: libtorrent keeps sending, nothing comes back.
- 155–196 TCP peers connected and downloading continued: TCP unaffected.

Then, still in the list:

- **New socket, same process** (changed listening port): still 0 UDP packets received after 35 s.
- **New process** (killed and started again): UDP worked at once (3513 → 4700 packets received, 262 → 272 DHT nodes).

The failure followed the lifetime of the process across socket changes. The main client also lost DHT during this reconnect. Removing the app from the list triggered another reconnect but left that process stuck. Its shutdown hung and required a forced restart.

Upstream targets: Proton VPN Windows app (split tunneling, include mode; UDP of an included app that was running when the filters were applied), and a note on qbittorrent/qBittorrent#23500 that Proton's split-tunnel app list is the trigger.

Workarounds include restarting qBittorrent after an affected reconnect or taking it off the list, restarting it and relying on its adapter binding and the firewall lock. See the [recommended setup](../../README.md#recommended-qbittorrent-settings).

## Symptom

After the Proton VPN Windows app reconnects (server switch, profile switch, manual reconnect), qBittorrent, bound to the `ProtonVPN` adapter, can come out wedged:

- It still reports listening on the adapter address (`10.2.0.2`) and the port, but DHT stays at **0 nodes**, it opens no new UDP (DHT, uTP) traffic, and stays firewalled.
- **TCP keeps working**: in the stuck state it opened dozens of new outgoing peer connections, and HTTPS tracker announces succeed.
- Changing the listening port (sockets are reopened) and turning DHT off and on do **not** help. After a DHT restart the tunnel capture shows bootstrap queries and replies, but no follow-up queries.
- A normal exit **hangs**: the Web UI closes, the process idles at 0% CPU. qBittorrent's log stops after "qBittorrent termination initiated", before "Saving resume data completed". Only killing the process and starting it again recovers (DHT nodes within seconds).
- The port sync is not the cause: the trigger is the reconnect itself. A port change on a healthy qBittorrent only makes DHT rebuild slowly.

## Environment

- Windows 11 Pro 10.0.26300.
- qBittorrent 5.3.1 official x64 (libtorrent 2.1.3, Qt 6.11.3, Boost 1.92). Network interface: `ProtonVPN`, bind address: all, DHT on, UPnP/NAT-PMP off.
- Proton VPN Windows client 5.1.10, WireGuard (UDP), port forwarding on. **Split tunneling on, Inverse mode ("include only selected apps")**. Proton IPv6 support is on.
- Only the listed apps use the VPN by routing. The default route stays outside the tunnel.

## How to reproduce

1. Proton VPN app with split tunneling in include mode, `qbittorrent.exe` in the app list. Connect to a P2P server.
2. qBittorrent: Advanced → Network interface = the `ProtonVPN` adapter, DHT enabled, some active torrents. Wait until DHT has nodes.
3. Switch Proton profiles or servers **twice within about 10 seconds**.
4. qBittorrent: DHT stays at 0, no UDP traffic (check with `pktmon` or Resource Monitor). Close qBittorrent: it hangs.

A single reconnect sometimes caused the failure. In another test the first switch stalled outgoing UDP for about 20 s before it recovered. Two quick reconnects reproduced the failure reliably.

**Control:** a second qBittorrent 5.3.1 (same libtorrent, same interface binding, own portable profile, port not forwarded, a couple of test torrents) that is **not** in Proton's split-tunnel list recovered within 10 s after every switch.

## Evidence

Times in both tables are relative to the first reconnect. The watcher sampled `timeline.csv` every 5 s. The main client was in the split-tunnel list and the diagnostic client was outside it.

| Offset | Proton | Main DHT nodes | Diag DHT nodes |
|---|---|---|---|
| −183 s | connected | 360 | 79 |
| 0 s | reconnect to same server | 0 (rebuilding) | 2 → 128 → 199 |
| +29 s | switch to another server | 0 | 0 → 79 → 128 |
| +39 s | switch back | 0 | 128 → 264 |
| +68 s | new forwarded port applied | 0 | 264 |
| +208 s | DHT turned off and on (stall capture) | 0 | 280 |
| +303 s | main killed (exit hung) and restarted | 49 | 288 |

UDP packets per 10 s at the tunnel adapter (`pktmon --comp nics`), covering both listening ports used by the main client. Offsets mark the start of each bucket.

| Offset | main DHT in | main DHT out | main uTP in/out | diag in/out |
|---|---|---|---|---|
| −7 s | 4 | 0 | 4 / 0 | 15 / 13 |
| +3 s | 36 | **0** | 33 / 1 | 2816 / 1384 |
| +13 s | 24 | **0** | 29 / 2 | 5106 / 2199 |
| +23 s | 39 | 50 (burst) | 22 / 5 | 5748 / 1876 |
| +33 s onwards | 0 | 0 | 0–6 / 0–6 | 1500–3800 / 600–1900 |

After the first switch the main client received DHT queries but sent nothing for about 20 s, then a burst of 50. After the second switch its UDP stayed dead on both ports.

Stall capture (`pktmon --comp all`, filtered to the new listening port, 30 s including a DHT restart): the WireGuard adapter saw **7 packets out, 10 in**. `tcpip.sys` (TCP/IPv4 L3/L4) counted the same 7 outgoing packets as drops with reason **"Inspection absorb"** (a WFP callout absorbed them; they were reinjected and left the adapter). No inbound drops. Payload: 7 DHT bootstrap queries out, 7 replies in, then no follow-up queries.

Stuck state, `Get-NetTCPConnection` for the main process: dozens of `Established` outgoing peer connections from `10.2.0.2` created during the stall. Hung shutdown: UDP and TCP sockets closed, 13 threads left, 0% CPU.

Proton service log, the same sequence on every switch: "Connect requested" → stop `ProtonVPN WireGuard` service → "SplitTunnel: Disabling succeeded" → start service (adapter recreated, same GUID, ifIndex and `10.2.0.2/32`) → Connected → about 0.5–2 s later "Created 3/4 redirect filters" for layers `BindRedirectV4`, `AppConnectRedirectV4`, `AppConnectRedirectV6`, `BindRedirectV6` → "Enabling include mode succeeded". The main client's UDP died inside the second of these teardown/rebuild cycles, 10 s after the first.

No qBittorrent traffic was observed outside the tunnel in the filtered capture.

## Hypothesis

Proton's split-tunnel WFP callouts (bind/connect redirect for included apps) leave the existing `qbittorrent.exe` process unable to create or use UDP flows after their filters are torn down and rebuilt in quick succession. TCP is unaffected, a new socket in the same process (port change) is also affected, a new process is fine, and a process not in the list is fine. The hung shutdown could be libtorrent waiting for UDP operations that never complete. The exact mechanism remains unproven. The two clients differed in torrent count and port forwarding.

## Follow-up experiments

1. **Done, confirmed** (see "Confirmation"): adding the running diagnostic build to the list killed its UDP immediately; a restart of that process fixed it.
2. With both apps removed and the main client restarted, three quick switches left UDP working. The diagnostic client reached 128 DHT nodes within 11 s of each switch. The main client stayed near zero for about 3 minutes. After 5 minutes it was still firewalled with no peers despite listening on the correct forwarded port. A forced re-announce (`/api/v2/torrents/reannounce`, `hashes=all`) restored connectivity within 10 s. DHT rose from 36 to 258 nodes and peers returned. Automatic re-announcing was off in this test. See libtorrent#4412 and qBittorrent#21288, #23500 and #24992.

**Two failure modes, one trigger (the adapter being recreated):**
1. In Proton's split-tunnel list: the process loses all incoming UDP until restarted (Proton's per-app filters). Only a restart helps; PR #24992 would not.
2. Not in the list: stale tracker/DHT announces after the port/IP change, so no peers or incoming connections for a long time. A re-announce fixes it at once: enable `reannounce_when_address_changed`, or have the watcher re-announce after applying a new port or seeing the adapter change. Its own binding to the `ProtonVPN` adapter keeps it in the tunnel (shown by the diagnostic instance: all traffic from `10.2.0.2`, nothing when the adapter is gone).

Further diagnostics could include WFP audit events 5152/5157 during a stall (`DIAG_WFP_AUDIT=true` changes audit policy) and a WinDbg analysis of a hung shutdown with the matching symbols.

## Upstream

- qbittorrent/qBittorrent#21288 (binding not recovered after the interface goes down), **#23500** (Proton users: "after updating the port, still orange flame until restart", on 5.1.3 and 5.3.0), #24881 (hangs with Proton IPv6 enabled), arvidn/libtorrent#4412 (DHT 0 after VPN reconnect, open since 2020).
- qbittorrent/qBittorrent#24992 (refresh bindings on interface change) reopens sockets on an adapter change. qBittorrent already reopened its sockets on its own here, and port changes did too, without recovery, so it likely does not fix this variant.

## Keeping qBittorrent in the tunnel without Proton's app list

- qBittorrent 5.3.1 with Network interface = `ProtonVPN` and "Optional IP address to bind to" = **All addresses** passes the adapter's GUID (or, if it cannot resolve it, the adapter name; never an empty value) to libtorrent as both `listen_interfaces` and `outgoing_interfaces` (`SessionImpl::applyNetworkInterfacesSettings`). When the adapter is gone, binds fail; nothing falls back to another adapter. Observed: the diagnostic instance, not in Proton's list, sent nothing over Ethernet through three adapter removals.
- Do **not** choose "All IPv4 addresses" or a specific IP: that path builds the restriction from the adapter's current addresses, and if it has none when the settings are applied, `outgoing_interfaces` ends up empty, which libtorrent treats as any interface (the comment in qbittorrent/qBittorrent#24992 points this out).
- The binding covers torrent traffic only (peers, DHT, tracker announces). qBittorrent's other HTTP (RSS feeds, adding torrents from URLs, search, update checks, GeoIP) uses the default route; Proton's include list is what currently sends it through the VPN.
- Proton's kill switch with split tunneling protects only the apps in the list.
- An OS-level guarantee, now `firewall-lock.ps1` in the repo root: Windows Firewall block rules for `qbittorrent.exe`, outbound and inbound, on every local address except the adapter's own and loopback (block rules win over allow rules). Blocking by address rather than by adapter also covers adapters added later. qBittorrent is then dead whenever the adapter is gone, including RSS.
- Alternative that keeps qBittorrent in the list: restart it right after every Proton reconnect (the watcher sees the adapter change at once) instead of waiting for DHT to stall.

## Artifacts

- The watcher saves captures under `%LOCALAPPDATA%\sync-ports\diag` by default. Keep packet captures, process dumps, logs and snapshots private. They can contain credentials, addresses and other personal data.
- The [diagnostic build](../diagnostics.md#diagnostic-qbittorrent-instance) ran as a second instance during the investigation.
- Analysis scripts in this folder: `pcapng_summary.py <file.pcapng> summary <port>=<name> ...` (packets per 10 s per port) and `classify.py <file.pcapng> <port>=<name> ...` (DHT query/reply vs uTP per 10 s). pktmon labels tunnel packets as Ethernet; the scripts detect raw IP.
- See [stall recovery](../recovery.md#qbittorrent-stalls) and [diagnostic captures](../diagnostics.md) for watcher behavior.
