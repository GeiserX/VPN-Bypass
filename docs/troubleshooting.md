---
title: "Fix Gatekeeper blocks, VPN DNS, routes, and extensions"
description: "Fix Gatekeeper blocks, routes not applying, DNS going through VPN, proxy 407 errors, verification failures, and per-app routing stalls or extension removal."
---

# Troubleshooting

Multi-VPN or proxy setups: **[Coexistence with other VPNs and proxies](coexistence.md)** explains the selection
and ownership rules, plus the commands to see what is actually happening.

## App won't open / "damaged" error (macOS Gatekeeper)

From 5.1.0 the app is signed with a Developer ID and notarized by Apple, so Gatekeeper opens it. Update to the latest release if you see this.

On the first launch of a release macOS asks once whether to open an app downloaded from the internet; click Open. If instead it says *"VPN Bypass" Not Opened, Apple could not verify "VPN Bypass" is free of malware*, click Done, not Move to Bin. The release itself is fine: the same dialog did not appear for a fresh copy of the same build in our tests, and this is what cleared it:

1. Move the app out of `/Applications` and back (drag it in Finder, or `mv` it in a terminal), then open it again.
2. If the dialog returns, delete the app and reinstall it from the release DMG, or run `brew reinstall --cask vpn-bypass`.

To confirm the copy you have is the notarized release, run `spctl -a -vv -t exec "/Applications/VPN Bypass.app"`; it answers `accepted`, `source=Notarized Developer ID`.

Earlier versions were signed ad hoc and not notarized, so Gatekeeper could block them on first launch with *"VPN Bypass is damaged and can't be opened"* or *"Apple cannot check it for malicious software"*. On those, remove the quarantine attribute:

```bash
xattr -cr /Applications/VPN\ Bypass.app
```

## Routes not being applied

1. Check if VPN is actually connected (look for utun interface)
2. Check that Settings → Status shows a gateway under Normal connection
3. In Settings → Logs, pick Warnings to see the warnings and errors
4. Use "Verify Routes" button to test connectivity

## Hosts file not updating

The app will prompt for admin password when modifying `/etc/hosts`. If you deny, disable this feature in Settings → General.

## Blocked names stay blocked after VPN Bypass is gone

A list rule on the Block route writes its names into their own section of `/etc/hosts`. The section stays while the app is closed, and goes when every list rule is deleted or turned off, when Pin listed names in /etc/hosts is turned off, on Remove All Routes, when config.json fails to load, and when the helper stops (at shutdown, or with `sudo launchctl bootout system/com.geiserx.vpnbypass.helper`). After a normal restart of the Mac the names are not blocked until VPN Bypass opens and writes the section again. After a power cut or a crash the helper never stopped, so the section is still there after the restart and the names stay blocked. If the helper files were deleted without stopping it first, the section is left behind. Remove it by hand: open `/etc/hosts` as an administrator (`sudo nano /etc/hosts`) and delete these two lines and every line between them:

```text
# VPN-BYPASS-BLOCKLIST - START
# VPN-BYPASS-BLOCKLIST - END
```

Every write to `/etc/hosts` makes every lookup on the Mac wait while macOS reads the file again, a few seconds with a large section, so expect one pause when you save.

## DNS still going through VPN

Some VPNs force DNS through the tunnel. The hosts file entries help bypass this, but you may also need to:
- Disable "Route all DNS through VPN" in your VPN client
- Use a local DNS resolver

## Proxy route returns `407 Proxy Authentication Required`

Your `HTTP(S)_PROXY` is pointing at the listener without its credentials — usually an address copied before you upgraded. Open the route and use **Copy Shell Exports** (or **Copy Proxy URL**) again, then re-source it wherever you keep it. The plain `http://127.0.0.1:<port>` form no longer works, by design: without it, any other account on the machine could spend your upstream proxy credentials.

## Route verification failing

If routes are applied but verification fails, the card says why:
- "Went into utun4": the address left through the VPN although its route sends it around. Refresh Routes, and check that no other VPN or filter claims it.
- "No answer on 443 via en0": the route is right, but nothing answered on port 443. The host may not serve HTTPS on that address; try the service directly.
- "Check broken": the control address left through another tunnel than the one it should take, so the check could not tell the two ways apart. A split-tunnel VPN, which carries only some networks and leaves the default route on the physical interface, is not reported as broken: each address is judged by its own route, and `vpnb why` says that an address such a VPN does not carry leaves around it even without the entry.
- `vpnb why <host>` says which entry routes a site and runs the same check on it.

## Per-app routing

What it does and what it leaves to the routes: [How it works](how-it-works.md#per-app-routing). Turning it off in Settings > General (or `vpnb engine.off`) takes it out of the way completely and leaves the app as it is without it, so that is the first step whenever you suspect it.

### Wildcard not routed: no DNS server is known

Wildcards around the VPN use the physical interface's own DNS server first, then a plain IPv4
server from Fallback DNS. Only when neither exists and the interface has a resolver on this Mac
(such as 127.0.0.54) does VPN Bypass ask that resolver, with helper 2.12.0 or newer. DoH and DoT
entries in Fallback DNS cannot serve a wildcard. If the status says the helper needs an update, update it in
Settings > Status and try again.

### A Bypass domain is routed but the site still uses the VPN

Check `vpnb why <host>` and the route shown by `vpnb routes.active`. A CDN name may resolve under a
wildcard whose other addresses were skipped. Check whether `/etc/hosts` pins are off, whether the
site uses IPv6, and whether Proxifier sends the app to a proxy rule. A kill switch can also block
the direct path. Refresh routes after changing DNS or a proxy rule.

### Per-app routing says no app is turned on

The Apps list belongs to the current network profile. Turn on an app in Settings > General > Apps,
then check the selected profile. In Custom mode, at least one rule for an app must use the Direct
route. `engine.status` reports `emptyList`, `allOff`, or `noDirectRule`.

### An app listed with Routes still uses the VPN

The first connection to a new server goes through the VPN. If it is still open when its route is
added, it may stall until the app reconnects. `vpnb engine.status` reports `via VPN` as a count of
sockets seen on the VPN in the latest scan, so a connection that closes between scans may never be
counted. Routes learns TCP and connected UDP destinations to public IPv4 addresses. Unconnected
UDP, IPv6, and connections with no address keep their normal path. Processes whose sockets Routes
cannot read (for example apps run by another user) cannot be inspected. A direct-path failure in
the first 20 seconds after a route is installed can also put a server back on the VPN for 30
minutes. Use `vpnb engine.routes` to check the learned addresses, then let the app reconnect.

`vpnb app.list` shows, for each listed app that runs, how many of its processes match and how
many connections Routes saw in its latest sweep, for example `running  3 routed  processes 1
connections 4 (4 through another proxy)`. If it shows `connections 0` while the app plays or
downloads, the traffic may leave from a helper process with its own signing identifier, which you
can add to the Apps list by its executable name. Unconnected UDP, connections shorter than a sweep
and processes Routes cannot read also show 0. `through another proxy` counts connections that
Proxifier or a similar app carries. Routes routes their servers too. For those connections, `via
VPN` shows the route the app's own socket got, not the way the other proxy sent the traffic.

### A listed app still uses the VPN

Settings > General > Per-app routing says why in its status line, and `vpnb engine.status` gives the same state as a code. The usual reasons:

- it is off, waiting for one of the two approvals, paused, or stopped after a crash: the line says which;
- you are in VPN Only mode, or the VPN sends every connection into its tunnel (`includeAllNetworks` or `enforceRoutes`), which no app can get around;
- the app's connection went to an IPv6, local or private address, or (under the System extension method) used UDP: the System extension method takes only TCP to public IPv4 addresses, while the Routes method learns TCP and connected UDP destinations to public IPv4 addresses;
- the app bound its connection to a network interface itself: the group counts those as "bound to a network interface", and they keep their route;
- in Custom mode, the rule for the app is not the first rule that matches it, or its route is not Direct.

### "macOS could not turn the extension on" (code 4)

The log says `the activation request failed (code 4)`. The extension is in the app, but macOS's own record of it is broken. This can happen when an update of the extension stops before it finishes. Restart the Mac, then turn per-app routing on again. If it still fails, send the output of `systemextensionsctl list` with your report. Versions before 6.5.3 showed this as "Not in this build" and greyed out the switch.

A VPN that sends everything into its tunnel with two routes (`0.0.0.0/1` and `128.0.0.0/1`) without becoming the Mac's main network service, as `wg-quick` does, can leave the physical interface with no route of its own. Connections tied to that interface then cannot connect, so the extension stops taking them for 30 seconds at a time and the app goes through the VPN instead.

### Everything stops when per-app routing is on

If every connection on the Mac stalls as soon as per-app routing is on, and works again once it is off, another app's transparent proxy is usually running beside it (Proxifier, AdGuard for Mac, a security product). A user on macOS 27.2.1 reported that two transparent proxies together stalled every connection. See [Other transparent proxies](coexistence.md#other-transparent-proxies-per-app-routing).

- Per-app routing now waits instead of starting when it finds one. Settings > General shows "Another app's transparent proxy is active", and `vpnb engine.status` shows `blocked` with `otherTransparentProxy`. Leave it that way, or turn the other proxy off in its own app or in System Settings > Network > Filters & Proxies. Per-app routing tries again every 30 seconds.
- While it waits, the apps on your Apps list are routed like every other app (`vpnb app.list` says `inactive: per-app routing is blocked`): by your domain, service and IP routes, and otherwise through the VPN. Those routes also apply to the other proxy's own connections. To keep an app off the VPN beside Proxifier, add the names or addresses it connects to as Bypass domains or Custom rules. If Proxifier sends that app through a proxy server, route the server's address instead. Those routes apply to every app that connects there.
- **Turn On Anyway** lasts until you quit VPN Bypass. When you reopen it beside the same proxy, it asks again. If a stall comes back, click **Stop Allowing** or turn per-app routing off.
- If the app warns that it could not save the switch, check `flowEngine.enabled` in `config.json` before relaunching. A failed save can leave the switch on. The app ignores any old proxy approval in that file.
- The app checks one TCP target at a time (by default `1.1.1.1:443`, then `8.8.8.8:443`, with no application data sent). If a comparison confirms a stall, the app turns per-app routing off and says "Connections stalled while per-app routing ran". `vpnb engine.status` shows `failed` with `connectionsStalled`. This withdraws approval. If macOS fails to stop the session for comparison, turn per-app routing off manually.
- `recoveryArmed` means no check has succeeded yet, but an approved proxy allows one comparison with routing stopped. If a firewall blocks the targets even then, monitoring returns to `noBaseline` after a pause. The app keeps checking without repeatedly interrupting the session.
- If status says `invalidTargets`, check that each entry has a public IPv4 address and port. Only the first three valid targets are used. [Change `flowEngine.safetyNetTargets`](coexistence.md#other-transparent-proxies-per-app-routing) to reachable targets or set it to `[]` to disable checks. The safety net does not probe physical egress separately.
- To get back at once: turn per-app routing off in Settings > General, or run `vpnb engine.off`. If the app does not respond, open System Settings > Network > Filters & Proxies, select **VPN Bypass per-app routing** and remove it (see [Remove the per-app routing extension](#remove-the-per-app-routing-extension)).

When you report it, use **Report a problem** in the About tab. The clipboard copy lists the other apps' transparent proxies, DNS proxies and content filters, and per-app routing's counters. The GitHub form opens with only the app version filled in. Review the copy before pasting it into Logs.

### Every new connection hangs for about 5 seconds

That is what macOS does once when the extension crashes: it holds new TCP connections for about 5 seconds, then lets them through without it. The app starts the extension again once; a second crash within 10 minutes turns per-app routing off, and Settings > General says so. If it keeps happening, turn per-app routing off.

### Remove the per-app routing extension

Turning per-app routing off removes its configuration and its extension; macOS asks for your administrator password once. If you cancel that prompt, the configuration is already gone, so no connection passes through the extension any more, and **Remove Extension** in Settings > General (or `vpnb engine.remove`) asks again. When the removal finishes, `systemextensionsctl list` shows `com.geiserx.vpn-bypass.proxy` as `[terminated waiting to uninstall on reboot]`, or no longer lists it. Turning per-app routing on again installs the extension again: macOS asks for both approvals again, or says it finishes after a restart.

Homebrew cannot remove a system extension: `brew uninstall` deletes the app and leaves the extension running. Turn per-app routing off first. If the app is already gone, either install it again, open Settings > General and click Remove Extension, or do it by hand:

1. System Settings > Network > Filters & Proxies (VPN & Filters on older versions of macOS; search System Settings for "Filters" if it is elsewhere): select **VPN Bypass per-app routing** and remove it. From then on no connection passes through the extension.
2. System Settings > General > Login Items & Extensions > Network Extensions: switch **VPN Bypass** off, with your administrator password.
3. Restart the Mac. `systemextensionsctl list` should no longer show `com.geiserx.vpn-bypass.proxy` as `activated`.


### Listed apps that connect by name stay on the VPN

A loopback-only resolver such as DNSCrypt on `127.0.0.54` may not answer a DNS lookup scoped to the physical interface. VPN Bypass closes the claimed connection without retrying the name through the VPN resolver, which could expose it or return a different answer. After two consecutive failures, new connections use normal routing (usually the VPN) for 30 seconds. Configure a resolver reachable on the physical interface, or use an address when the app permits it. `vpnb engine.status` and diagnostics show `nameLookupFailed` for these declines.
