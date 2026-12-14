# Bug report for Proton VPN (Windows)

[Investigation and evidence](README.md) · [Setup guide](../../README.md)

This public copy of the report submitted through the Proton VPN app omits log timestamps and local configuration details.

---

**Split tunneling (include mode): an app that is running when the split-tunnel filters are re-applied loses all incoming UDP until it is restarted**

**Environment**
- Proton VPN for Windows 5.1.10, WireGuard (UDP), port forwarding on, IPv6 on
- Windows 11 Pro 10.0.26300
- Split tunneling on, "include only selected apps" (inverse) mode
- Affected app: qBittorrent 5.3.1 (libtorrent 2.1.3), bound to the ProtonVPN adapter. It holds UDP sockets open for a long time (DHT, uTP).

**Steps to reproduce**
1. Turn on split tunneling in include mode, and connect.
2. Start qBittorrent (not yet in the list), bound to the ProtonVPN adapter. Wait until its DHT has nodes, which shows that UDP works.
3. Add the running qbittorrent.exe to the split-tunnel app list. The app reconnects to apply the change.

Also reproduces without step 3: with qbittorrent.exe already in the list, switch server or profile twice within about 10 seconds. A single reconnect sometimes triggers it too.

**What happens**
- Right after the app logs "Created N redirect filters" / "Enabling include mode succeeded", the qBittorrent process stops receiving UDP: its received-UDP counter stops increasing, DHT drops to 0 and stays there, and uTP stops. It keeps sending UDP (its DHT sent counter keeps rising) but no reply reaches it.
- A packet capture (pktmon) shows the replies arriving at the ProtonVPN WireGuard adapter. Outgoing packets from the process are counted as "Inspection absorb" drops at tcpip.sys, then reinjected and sent.
- TCP keeps working in the same process: about 150–200 peer connections stayed up and new ones opened.
- Opening a new UDP socket in the same process (changing its listen port) doesn't help.
- Removing the app from the split-tunnel list doesn't help. A process that was started while its app was in the list keeps the problem after the app is removed: at a later double reconnect its UDP died again, while a process of the same app started after the removal came through the same reconnects fine.
- Restarting the process fixes it at once, even while it is still in the list. A process started after the filters are in place is fine.
- The affected process also hangs when asked to exit (idle at 0% CPU until killed).

**Expected**
Apps already running when split tunneling is (re)applied keep working, as they do for TCP.

**Why it matters**
The app's filters are torn down and recreated on every reconnect ("SplitTunnel: Disabling succeeded" → WireGuard service restart → "Created 3/4 redirect filters" for BindRedirectV4/V6 and AppConnectRedirectV4/V6). So any long-running UDP app in the include list (torrent clients, games, VoIP) can silently lose UDP after a server switch or automatic reconnect.

**Control test**
A second copy of the same qBittorrent build, bound to the same adapter but *not* in the list, kept working through every reconnect. The moment it was added to the list while running, it broke in the same way.

**Supporting evidence**
The investigation used service and client logs, pktmon captures with counters and drop reasons, and per-second libtorrent counters.

---

## Report form ("Using the app", redacted)

**What are you trying to do?**

Keep a long-running UDP app (qBittorrent 5.3.1, libtorrent 2.1.3) working through Proton VPN with split tunneling, include-only mode ("inverse"), on Windows 11 Pro 10.0.26300 with Proton VPN 5.1.10 (WireGuard, port forwarding on, IPv6 on). qBittorrent is bound to the ProtonVPN adapter and uses UDP constantly (DHT, uTP).

Steps to reproduce:
1. Turn on split tunneling in include mode and connect.
2. Start qBittorrent (not yet in the list), bound to the ProtonVPN adapter. Wait until its DHT has nodes, which shows UDP works.
3. Add the running qbittorrent.exe to the split-tunnel app list. The app reconnects to apply it. UDP dies immediately.

It also happens without step 3: with qbittorrent.exe already in the list, switch server or profile twice within about 10 seconds. A single reconnect sometimes triggers it too.

**What went wrong?**

Right after the app logs "Created N redirect filters" / "Enabling include mode succeeded", the running qBittorrent process stops receiving UDP for good: its received-UDP counter freezes, DHT drops to 0 and stays there, and uTP stops. It keeps sending (its DHT sent counter keeps rising), but no reply reaches it. A pktmon capture shows the replies arriving at the ProtonVPN WireGuard adapter; the process's outgoing packets are counted as "Inspection absorb" drops at tcpip.sys, then reinjected and sent.

TCP keeps working in the same process (150-200 peer connections stayed up, new ones opened). Opening a new UDP socket in the same process (changing its port) doesn't help. The process also hangs when asked to exit (0% CPU until killed). Restarting the process fixes it at once, even while it is still in the list.

Removing the app from the list doesn't help either. A process started while its app was in the list keeps the problem after removal: at a later double reconnect its UDP died again, while a process of the same app started after the removal came through the same reconnects fine.

Expected: apps already running when split tunneling is (re)applied keep working, as they do for TCP. The filters are torn down and recreated on every reconnect ("SplitTunnel: Disabling succeeded", WireGuard service restart, "Created 3/4 redirect filters" for BindRedirectV4/V6 and AppConnectRedirectV4/V6), so any long-running UDP app in the include list (torrent clients, games, VoIP) can silently lose UDP after a server switch or automatic reconnect.

Control: a second copy of the same qBittorrent build, bound to the same adapter but not in the list, kept working through every reconnect, until it was added to the list while running.

The attached logs covered the reconnects and the change to the split-tunnel app list.

**Which quick fixes have you tried?**

Restarting the affected app fixes it until the next reconnect. Removing the app from the split-tunnel list does not help until the app is restarted. Changing the app's listening port (a new UDP socket) does not help. Reproduced on several servers and profiles. Current workaround: app removed from the list, bound to the ProtonVPN adapter itself and restarted after the removal, plus a Windows Firewall rule so it can only use the tunnel address.
