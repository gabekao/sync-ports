# Keep qBittorrent on the VPN

[Guide](README.md) · [Recommended settings](../README.md#recommended-qbittorrent-settings) · [Reconnect investigation](qbt-wedge/README.md)

Proton’s **include-only** mode sends selected apps through the VPN. In [reconnect tests](qbt-wedge/README.md#confirmation), an already running app on the list could lose incoming UDP until restarted. Removing the app from the list also removes the protection it receives from Proton’s split-tunnel kill switch.

qBittorrent’s interface binding covers torrent traffic, including peers, DHT and tracker announces. Other requests, such as RSS refreshes and downloads from URLs, can use the default route. The optional firewall lock blocks those requests when they would leave outside the tunnel. **RSS feeds and URL downloads may stop working.**

## Apply the lock

1. Connect Proton VPN and complete [Sync Ports setup](../README.md#quick-setup). Keep qBittorrent running.
2. In qBittorrent’s advanced settings, set **Network interface** to `ProtonVPN` and **Optional IP address to bind to** to **All addresses**. In the tested version, selecting a specific IP or **All IPv4 addresses** could leave outgoing connections unrestricted if the adapter temporarily had no address.
3. Enable **Reannounce to all trackers when IP or port changed**. Otherwise trackers may keep sending peers to the old port.
4. Open PowerShell as administrator in the installation folder and run `.\firewall-lock.ps1`. Review the self-test and confirm the listed executable paths. Run `.\status.ps1` and check `FirewallLock`.
5. If you use include-only split tunneling, remove qBittorrent from Proton’s app list after applying the lock. Fully exit and restart qBittorrent. A process started while listed can still lose UDP after removal.

In testing, both restarted clients kept receiving UDP through three rapid adapter changes. The main client reconnected about 85 seconds after another port change without a manual re-announce.

## What the script changes

The script normally tests the outbound rule on a temporary copy of `curl.exe`. It compares requests to `1.1.1.1` over the default route and from the tunnel’s IPv4 address before and after applying the test rule.

- If a working default route remains reachable or a working tunnel becomes blocked, the script stops before replacing qBittorrent’s rules.
- If a route was unreachable before the test, the script warns that it could not verify that route. Without a tunnel IPv4 address, it skips the test. A warning can accompany newly installed rules.

The script replaces its rule group with three Windows Firewall block rules per executable. It includes the configured or detected main client and any other running qBittorrent copies. The rules cover outbound traffic, inbound UDP and inbound TCP on local addresses other than the current tunnel addresses and loopback. Inbound TCP on the Web UI ports in `QBT_URL` and `DIAG_QBT_URL` keeps its existing firewall policy.

The rules match addresses and executable paths. They also cover new adapters using other addresses. An executable moved to a new path needs new rules.

## Refresh or remove the lock

The watcher checks the rules at startup and when the adapter changes. If Proton assigns a new address, the old rules can block it. If `FirewallLock` shows `BLOCKING`, reconnect Proton and rerun `.\firewall-lock.ps1` as administrator with the intended clients running. Check for disabled rules or missing executable paths.

Run `.\firewall-lock.ps1 -Remove` as administrator to delete this rule group. [Uninstalling the watcher](README.md#uninstall) leaves the lock in place.
