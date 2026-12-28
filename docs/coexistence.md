---
title: "Use with Tailscale, Proxifier, local proxies, kill switches"
description: "How routing behaves alongside multiple VPNs, Tailscale, local proxies, transparent proxies like Proxifier and AdGuard for Mac, and macOS VPN kill switches."
---

# Other VPNs and proxies

VPN Bypass is rarely the only thing touching the network. A typical machine runs a corporate VPN
client, a mesh VPN such as Tailscale, and one or more local proxies at the same time. This page
states exactly what VPN Bypass will and will not do in that situation, so you can predict its
behaviour instead of discovering it.

The short version: in Bypass and VPN Only modes, VPN Bypass acts on one tunnel, the corporate VPN,
and leaves everything else alone. In Custom mode a VPN route can name a specific tunnel, so rules
can send traffic through more than one.

---

## VPN and travel router compatibility matrix

Filter common macOS VPN clients, travel routers, and companion tools by protocol, split-tunnel behavior with VPN Bypass, and hardware router support.

<div id="vb-vpn-matrix" class="vb-matrix" markdown="1">

| Provider / Tool | Protocol | macOS split-tunnel behavior with VPN Bypass | Hardware router option |
|---|---|---|---|
| **[AdGuard VPN](https://adguard-vpn.com?aid=138805)** | Proprietary (HTTP/2, QUIC) | **Native coexistence** — Bypass routes selected domains around its tunnel, while VPN Only routes selected domains through it; turn off its kill switch if enabled. | Router CLI (Linux / compatible routers) |
| **[AdGuard DNS](https://adguard-dns.io?aid=138805)** | Proprietary (DoH, DoT, DoQ) | **Native coexistence** — Works alongside domain and IP routes; with per-app routing, use the **Routes** method or a physical-interface resolver instead of a loopback-only DNS proxy. | Yes — configures directly on home and travel routers |
| **[AdGuard Ad Blocker](https://adguard.com?aid=138805)** | Proprietary (Local transparent proxy) | **Kill-switch / proxy notes** — Domain and IP routes work normally; for per-app routing, choose the **Routes** method instead of System extension to avoid chaining two macOS transparent proxies. | No — macOS app (pair with AdGuard DNS on routers) |
| **[Raycast](https://raycast.com/?via=sergio-fernandez)** (**10% off** Raycast Pro) | Proprietary (macOS launcher) | **Native coexistence** — Runs `vpnb` script commands to toggle rules, switch modes, and verify routes from the keyboard. | No — macOS desktop launcher |
| **Proton VPN** | WireGuard, OpenVPN, IKEv2, Proprietary (Stealth) | **Kill-switch notes** — Works in all modes when Kill Switch (`includeAllNetworks`) is off. When on, macOS overrides the routing table (`vpnb status` reports `kill switch: includeAllNetworks`); Allow LAN (`excludeLocalNetworks`) still lets local-network routes go direct. | Yes — WireGuard and OpenVPN router configs |
| **NordVPN** | WireGuard (NordLynx), OpenVPN, IKEv2 | **Kill-switch notes** — Works cleanly when Kill Switch is disabled; NordLynx creates a standard `utun` interface detected automatically. | Yes — OpenVPN and NordLynx on compatible routers |
| **Mullvad** | WireGuard | **Kill-switch notes** — Works cleanly when Lockdown mode is off; enable Local network sharing so LAN routes stay reachable. | Yes — WireGuard config export |
| **Tailscale** | WireGuard | **Native coexistence** — Always excluded from VPN Bypass tunnel selection (including exit nodes), and `100.64.0.0/10` plus `100.100.100.100` are protected by the helper. Use a Custom **Tailscale Peer** rule to send chosen traffic via an exit node. | Yes — runs on GL.iNet and OpenWrt routers |
| **GL.iNet Travel Routers** | WireGuard, OpenVPN | **Native coexistence** — Runs the VPN tunnel on the router so macOS sees a standard Wi-Fi or Ethernet gateway; VPN Bypass on macOS can still split a second corporate VPN, or pair with AdGuard DNS on the router. | Yes — dedicated travel router hardware (Beryl AX, Slate AX, Opal) |

</div>

<sub>Some links above may be affiliate links — if you use them, the author may earn a small commission at no extra cost to you, which helps keep VPN Bypass maintained. Direct support: [GitHub Sponsors](https://github.com/sponsors/geiserx) · [Buy Me a Coffee](https://www.buymeacoffee.com/geiser).</sub>

---

## What VPN Bypass can and cannot control

VPN Bypass works by adding entries to the system routing table. That single fact explains most of
what follows.

**It can** decide, per destination IP, whether traffic goes through the VPN or around it.

**Routes cannot** decide anything per application. The routing table has no field for the app that
sent a connection, so every route is about *where traffic is going*, never about *what sent it*.

Per-app routing is the one exception. It is off by default and offers two methods: **System extension** (a Network Extension transparent proxy that moves each listed app's new TCP connections around the VPN) and **Routes** (learns which servers listed apps connect to and adds guarded `/32` host routes around the VPN). With the System extension method on, VPN Bypass shares the Mac with every other transparent proxy, which brings the limits in [Other transparent proxies](#other-transparent-proxies-per-app-routing). With the Routes method on, there is no transparent proxy to chain.

---

## Two VPNs at once

When several tunnels are up, VPN Bypass picks exactly one to act on, in this order:

1. **The tunnel carrying the default route.** This is direct evidence of which tunnel is actually
   moving traffic, so nothing outranks it.
2. **The tunnel it already chose**, as long as that is still valid. Under a split tunnel — the
   normal case for most corporate clients — several tunnels can look equally valid indefinitely.
   Sticking with the existing choice matters more than it sounds: every change of mind is treated as
   the VPN having changed, which rebuilds the whole route set, and repeatedly rebuilding the route
   set is what destabilises a tunnel in the first place.
3. **A fixed tie-break**, so the same machine in the same state always makes the same choice, and a
   restart never silently picks differently.

### Tailscale is never chosen

Tailscale is excluded from that selection entirely — including when it is acting as an exit node and
carrying the default route.

This is deliberate. Tailscale's traffic is not what any of the app's modes are meant to reroute, and
choosing it would be actively harmful: in **VPN Only** mode the app installs catch-all rules to force
traffic around the tunnel it selected. If it selected the wrong tunnel, the *other* tunnel's traffic
goes straight out. Excluding Tailscale removes that failure entirely.

When Tailscale is running but does not say which addresses are its own, the app asks the helper which
program holds each tunnel in `100.64.0.0/10`. A tunnel held by another VPN it knows, such as Zscaler or
Cloudflare WARP, still counts as your VPN. One held by Tailscale, by a program it does not know, or
whose program cannot be read is left out until a later check gets an answer.

If you want traffic to egress via a Tailscale peer, use a **Tailscale Peer** rule in Custom mode.
That is a separate, explicit mechanism.

### Addresses that are never touched

Some destinations are refused outright, in the privileged helper rather than the app — so the refusal
holds no matter what the app asks for:

| Destination | Why |
|---|---|
| `100.64.0.0/10`, or any prefix covering it | Tailscale's own range. Routing it would silently redirect or delete Tailscale's route. |
| `100.100.100.100` | Tailscale MagicDNS. |
| `127.0.0.0/8` | Loopback — see the proxy section below. |
| `169.254.0.0/16`, `224.0.0.0/4`, `255.255.255.255` | Kernel-reserved. |
| `0.0.0.0/0` | The whole internet in one rule; the app expresses this as two halves so it can be reasoned about and torn down safely. |

Individual addresses *inside* `100.64.0.0/10` are **not** blanket-refused, because that range is
shared with Zscaler and Cloudflare WARP, and blocking all of it would break legitimate rules for
those clients.

---

## Local proxies

A local proxy listens on loopback (`127.0.0.1:<port>`) and makes its own outbound connection to some
upstream server.

**The listener is never affected.** `127.0.0.0/8` is refused by the privileged helper, so no rule,
in any mode, can route loopback traffic. Applications talking to a local proxy keep working
regardless of what VPN Bypass is doing. This holds for any number of proxies on any number of ports.

**The upstream follows the mode you chose**, like any other destination:

- **Bypass mode** — only the destinations you list are routed around the VPN. A proxy's upstream is
  unaffected unless you list it.
- **VPN Only mode** — everything not listed goes direct, *including* proxy upstreams. This is the
  mode's entire purpose, but it is worth stating plainly: a proxy that was reaching its upstream
  through the VPN will stop doing so.
- **Custom mode** — each rule decides for itself.

If a proxy's upstream must stay inside the corporate VPN, add it as a **VPN Only** entry (or a
Custom rule targeting the VPN) so it is routed through the tunnel explicitly rather than left to the
catch-all.

---

## Other transparent proxies (per-app routing)

This section applies only when per-app routing is on. Proxifier, AdGuard for Mac and some security
products are transparent proxies or app proxies too. macOS sets no order between two of them unless
a device-management profile sets one. A user on macOS 27.2.1 reported that, with Proxifier running
as a catch-all proxy, turning per-app routing on stalled every connection on the Mac. AdGuard for
Mac tracks a stall on the same macOS build when two transparent proxies are chained (with UDP
traffic). We think it is the same macOS fault, but we have not reproduced it.

VPN Bypass protects you from it in three ways:

- **It waits instead of starting.** Before it starts, and every 30 seconds while it waits, the app
  reads the Mac's network extension settings and the running processes. If another app's transparent
  proxy is enabled and runs, per-app routing does not start. Settings > General shows "Another app's transparent proxy is active (Proxifier)", and `vpnb engine.status` shows the
  state `blocked` with the reason `otherTransparentProxy`. On relaunch the guard asks macOS to stop
  an existing session and disable its configuration. If macOS refuses or the session is still up,
  status shows `shutdownUnconfirmed` and the guard retries every 30 seconds.
  GlobalProtect's known split-tunnel provider is exempt.
  If the app cannot read the store, routing can start and status shows `unreadable`. An unreadable
  entry needs approval only when it identifies an enabled type 2 proxy with another provider.
  Built-in VPNs without a tunnel type do not block startup.
  The app checks again on every heartbeat. A new proxy appears as `unapproved` while routing
  continues. It will block the next start unless you approve it.
- **You can still choose to run both.** **Turn On Anyway** (or `vpnb engine.on anyway=yes`) runs per-app
  routing beside the other proxies. Settings approves the list on screen. The CLI approves
  the latest scan, even while routing is running, or the first scan if none is available yet.
  Approval lasts until you quit VPN Bypass. The app keeps it in memory and asks again
  if the same proxy is running when you reopen it. A different proxy needs its own approval.
  Replacing a configuration requires fresh approval even if the provider stays the same.
  **Stop Allowing** immediately requests a stop and disables the configuration. Routing waits
  for a scan that finds no active proxy or for your approval, even if the store becomes unreadable.
  Turning the switch off also withdraws it, even when the app does so after repeated crashes.
- **It turns itself off when connections stall.** While per-app routing runs, the app opens one TCP
  connection at a time to the configured safety-net targets. The defaults are `1.1.1.1:443` and
  `8.8.8.8:443`, and the second target is tried only if the first fails. It sends no data and closes
  the connection at once. Checks run every 20 seconds for the first five minutes after a start or
  detected network change, then every two minutes. Status shows `inactive` when probing is disabled.
  The targets can see your source address and the timing of the checks.

Normally the app waits for a successful check (`noBaseline`). With **Turn On Anyway** and
an approved proxy running, status shows `recoveryArmed` before the first success. This allows
one comparison even if the connection was already stalled when you approved the proxy.

After three failures on an available network, the app briefly stops the session and tests again.
If a check succeeds while stopped, the app restarts the session and tests twice more. If both
checks fail, it turns off per-app routing and explains why in Settings > General. A change
to the targets or a network change the app detects cancels the comparison. The app watches
network status and interfaces. A change that leaves both unchanged can go unnoticed.

If the checks fail while stopped too, the app restarts the session. With a previous success
it waits before comparing again. Without one, it keeps testing but will not interrupt the
session again until a check succeeds, the app detects a network change, you change the targets
or you give fresh approval. If a firewall such as LuLu or Little Snitch blocks the checks,
the safety net may never get a baseline. If macOS does not confirm the stop within ten seconds,
the app skips the comparison and resumes monitoring. Turn per-app routing off yourself if the
stall persists.

To change the targets, quit VPN Bypass and edit `~/Library/Application Support/VPNBypass/config.json`.
In the existing `flowEngine` object, set `safetyNetTargets` to an ordered list of public IPv4
addresses and ports, for example `["9.9.9.9:443"]`. The app uses the first three valid targets.
It reports invalid and extra entries in `vpnb engine.status`, diagnostics and the log. If none
are valid, status shows `invalidTargets`. Use `[]` to disable checks intentionally. Reopen VPN Bypass.
The checks use the path taken by unlisted apps. They do not test the physical interface separately.

**Use Routes instead (recommended beside Proxifier).** When another transparent proxy blocks the System extension method, Settings > General offers **Use Routes Instead** (or run `vpnb engine.method method=routes`). The Routes method installs no Network Extension, needs no coexistence guard or safety net, and routes the servers that listed apps connect to via guarded `/32` host routes:

- **Proxifier Direct rule vs proxy rule:** Routes moves connections that Proxifier lets go out directly (Direct rule). Connections that Proxifier sends to a proxy server keep going through that proxy server — set the app to Direct in Proxifier if you want it to skip the VPN via Routes.
- **"Resolve hostnames through proxy":** if Proxifier hands an app a fake IP (`198.18.0.0/15` or `240.0.0.0/4`), the Routes guard refuses it (RFC 6890 non-public space) so nothing is broken or leaked.
- **Connections Proxifier carries:** when Proxifier takes a connection, the app's own socket still shows the server's address, but macOS reports it as `CLOSED`, because Proxifier sends the data instead of the system's TCP. Since 6.7.1, Routes reads such a socket as open and learns the address. The next connections that Proxifier opens directly to that server follow the route around the VPN. A connection already open when the route arrives keeps its path. `vpnb engine.status` and `vpnb app.list` count these connections as `through another proxy`. In 6.7.0 Routes skipped them, so an app that Proxifier carried got no route.
- **Unaddressed sockets:** if another proxy carries a socket with no remote address visible to the app, Routes counts it as `no address` (`unaddressed`) and installs nothing for it.

**While the System extension method waits, listed apps are routed like every other app.** Apps list entries and `process`
rules have no route of their own: routes work per destination and cannot tell apps apart. A listed
app goes where your domain, service, IP and wildcard routes send its destination, and otherwise
where the VPN sends it. Those routes also apply to the connections Proxifier opens itself, because
those follow the Mac's routing table like any other. For a connection Proxifier sends out directly,
that is the app's destination. For one it sends through a proxy server, it is the proxy server's
address, and a route for it moves every connection through that server. To keep an app's traffic
off the VPN while Proxifier runs, add the names or addresses it connects to (or, when Proxifier
sends that app through a proxy server, the server's address) as Bypass domains or Custom rules.
Those routes apply to every app that connects there, not only to the one you meant.

Per-app routing never takes Proxifier's own connections: Proxifier's team is on the list of
protected teams. This does not stop two proxies chaining, because a connection that another proxy
passes on still carries the app's identity. A connection that Proxifier takes over and opens again
comes from Proxifier, so **Turn On Anyway** routes only the listed apps' connections that Proxifier
leaves alone. Content filters, such as LuLu or Little Snitch's network
filter, do not block per-app routing. **Report a problem** copies the names and status of
transparent proxies, DNS proxies and content filters to the clipboard. The GitHub link fills
in only the app version. Review the copy before sharing it.

**A local DNS resolver on loopback.** For **wildcards** around the VPN, when the physical interface's scoped resolver is a local server on loopback (such as DNSCrypt on `127.0.0.54`) and Fallback DNS has no plain IPv4 server, helper 2.12.0+ can now ask that local server directly without binding the socket to the physical interface. A wildcard asks it for a name an earlier rule claims only when that rule is Direct or Block (including a narrower Block wildcard that is itself left out, for example with more than 64 exceptions); the system would ask the same server for that name without VPN Bypass. When an earlier rule sends a name under the wildcard into a tunnel or to a proxy, a Block wildcard leaves that name unanswered and a Direct wildcard is left out, both as before, so the local server never sees it through VPN Bypass. A name another resolver serves (a VPN's split DNS, Tailscale) still goes to that resolver. For the **System extension** method of per-app routing, however, `NameLookup` stays fail-closed: if your Mac's DNS server is a local resolver on `127.0.0.54`, a listed app that connects by name may get no answer from the physical interface's scoped lookup. VPN Bypass keeps that lookup scoped and fails the claimed flow instead of sending the name to the system or VPN resolver. After two consecutive failures, new connections use normal routing (usually the VPN) for 30 seconds. Configure a resolver reachable on the physical interface, switch per-app routing to the **Routes** method (which needs no lookups), or use an address when the app permits it. The engine status and diagnostics count these failures as `nameLookupFailed`.

---

## VPN kill switches

Some VPNs can send every connection into their tunnel whatever the routing table says. Then no
route this app adds changes anything: sites on your Bypass list still go through the VPN, and in
VPN Only mode everything else does too.

A VPN built on Apple's NetworkExtension does this with one of two settings:

- **`includeAllNetworks`**. macOS ties every connection to the tunnel before the routing table is
  read, and drops traffic while the VPN is not connected. This is what Proton VPN's kill switch
  turns on. Apple lets a few things out: its own control traffic, captive portals, and what the VPN
  allows on top. With **`excludeLocalNetworks`** (Proton calls it Allow LAN), addresses on your
  local network still go direct, and so do routes this app adds to them.
- **`enforceRoutes`**. The VPN's own routes win over the routing table and over apps that pick an
  interface. With a VPN that takes all traffic, that is everything.

No app that works through the routing table can get around either one, this one included. That
is how they are meant to work.

The app warns when a connected VPN has `includeAllNetworks` on, whichever tunnel it acts on, or
when the VPN it acts on has `enforceRoutes` on. A split VPN with `enforceRoutes` next to it leaves
the routes working, so it gives no warning. Then the dropdown's status chip reads Not routing and its
sentence says why, for example "Proton VPN's kill switch sends all traffic through the VPN. Sites
set to skip it still go through it." With `enforceRoutes` it says instead that anything the VPN's
own routes cover goes through it, since the app does not read those routes. Settings > Status says "No effect", the menu bar mark loses
its arrow, the log has a warning, and `vpnb status` shows `kill switch: includeAllNetworks`
(`killSwitch` on the socket). `excludeLocalNetworks` in that list means local-network addresses
still go direct. The routes stay installed, so they work again as soon as the setting is off.

There are two ways out:

1. **Turn the kill switch off** in the VPN app. The routes take effect at once. The chip catches
   up on the app's next VPN check: within 30 seconds, or when you open the menu.
2. **Use the VPN's own split tunnelling**, if it has one. Proton VPN's excludes apps from inside
   the tunnel, so it works where routes cannot. Proton turns its kill switch off when
   split tunnelling is on.

The app reads these settings from `/Library/Preferences/com.apple.networkextension.plist`, which
any user can read, each time it checks the VPN. A VPN that keeps its traffic in the tunnel some
other way, such as a firewall rule, is not detected.

---

## Checking what is actually happening

```sh
# Which tunnel currently carries the default route
route -n get default

# Every tunnel that is up
ifconfig | grep -E '^(utun|ipsec|ppp)[0-9]+'

# Tailscale's own addresses, to confirm which tunnel is Tailscale's
tailscale status --json | grep -A3 TailscaleIPs
```

The app's log names the tunnel it selected, and says so explicitly whenever more than one is up.
