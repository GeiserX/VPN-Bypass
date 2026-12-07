<p align="center">
  <img src="docs/images/banner.svg" alt="VPN Bypass banner" width="900"/>
</p>

<h1 align="center">VPN Bypass</h1>

<p align="center">
  A macOS menu bar app that decides which traffic goes through your VPN. Pick the services and domains that should skip it, or the few that must use it, and it keeps the routes right as the VPN reconnects and addresses change.
</p>

<p align="center">
  <a href="https://github.com/GeiserX/VPN-Bypass/releases"><img src="https://img.shields.io/github/v/release/GeiserX/VPN-Bypass?style=flat-square" alt="Release"></a>
  <a href="https://github.com/GeiserX/VPN-Bypass/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/GeiserX/VPN-Bypass/ci.yml?style=flat-square&logo=github&label=CI" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/GeiserX/VPN-Bypass?style=flat-square" alt="License"></a>
  <a href="https://github.com/GeiserX/VPN-Bypass/releases"><img src="https://img.shields.io/github/downloads/GeiserX/VPN-Bypass/total?style=flat-square&logo=apple&logoColor=white" alt="Downloads"></a>
  <a href="https://github.com/GeiserX/VPN-Bypass/stargazers"><img src="https://img.shields.io/github/stars/GeiserX/VPN-Bypass?style=flat-square&logo=github" alt="Stars"></a>
  <a href="https://owndata.club/projects/vpn-bypass/"><img src="https://owndata.club/assets/badge/member.svg" alt="Member of OwnDataClub"></a>
</p>

Corporate VPN clients send everything through the tunnel, so streaming stalls, AirPlay and Chromecast break, and personal traffic crosses the company network. Most clients lock their own split tunnelling, and a route added by hand is gone at the next reconnect or when a CDN moves. VPN Bypass adds the routes for you from a menu bar dropdown and puts them back every time the VPN or the network changes.

<p align="center">
  <img src="docs/images/screenshots/menu-bar.png" alt="The VPN Bypass dropdown in Bypass mode: WireGuard connected, ON, four services and two domains skip the VPN" width="300">
  &nbsp;&nbsp;
  <img src="docs/images/screenshots/services.png" alt="The Settings window on the Services page: Telegram, WhatsApp, YouTube and Spotify under Your services, with Browse catalogue… under the list" width="400">
  <br>
  <sub>The dropdown in Bypass mode, and the Settings window on the Services tab</sub>
</p>

## Features

- Three modes: Bypass sends the destinations you list around the VPN, VPN Only sends only them through it, and Custom routes each rule where you say, first match wins.
- A catalogue of 75 services (Telegram, WhatsApp, YouTube, Netflix, Spotify, Zoom, GitHub, and the government sites and main banks of France, Spain, Germany, Italy, the UK and the US, and more) plus any domain, wildcard or subnet you add.
- Not sure what to add? Turn on Lookups (off by default) to see the names your Mac looks up, most frequent first, and add any of them with one click.
- In Custom mode a rule can exit direct, through a specific VPN when several are up, through an HTTP or SOCKS5 proxy, or through a Tailscale peer.
- A Block route in Custom mode blocks names, a GeoSite list or a country, and a hosts-format ad list by its address, such as StevenBlack's: its exact names (up to 100,000, not their subdomains) go into their own `/etc/hosts` section, which stays while the app is closed, until a normal restart of the Mac; the app puts it back when it opens.
- Routes come back on their own when the VPN reconnects or the network changes, and domains are re-resolved as their addresses rotate.
- Detects GlobalProtect, Cisco AnyConnect, OpenVPN, WireGuard, FortiClient, Zscaler, Cloudflare WARP, Pulse Secure, Check Point, Proton VPN, AWS VPN Client and Tailscale exit nodes, and says when a VPN's kill switch leaves routes with no effect.
- Leaves Tailscale's own range, loopback and the other tunnels alone, so a mesh VPN and local proxies keep working next to it.
- `vpnb` scripts everything the app does over a socket only your account can open, answers in JSON with `--json`, and reads passwords from standard input, never from the command line.
- Shortcuts actions set the mode, add a domain, turn a service on or off and get the status, so a Focus, a time of day or a Wi-Fi network can drive the app.
- Per-app routing, off by default: the TCP connections of apps you list to public IPv4 addresses go around the VPN, through a Network Extension that macOS asks you to approve. Turning it off removes the extension, and the app works as before. [How it works](https://geiserx.github.io/VPN-Bypass/how-it-works/#per-app-routing).
- Everything else needs no kernel or system extension: one small root helper does the routing, and only this app can talk to it.
- Optional `/etc/hosts` DNS bypass, route verification, notifications, launch at login, and config import and export.

## Quick start

```bash
brew tap geiserx/vpn-bypass
brew trust --cask geiserx/vpn-bypass/vpn-bypass
brew install --cask vpn-bypass
```

Then open VPN Bypass from Applications, approve the one admin prompt that installs the root helper, connect your VPN, and turn on a service in Settings > Services or type a domain into the dropdown. It worked when the status chip in the dropdown reads On and the menu bar mark shows its arrow. Needs macOS 13 or later; the DMG, building from source and the fix for "the app is damaged" are in [Getting started](https://geiserx.github.io/VPN-Bypass/getting-started/).

## Documentation

Everything is at [geiserx.github.io/VPN-Bypass](https://geiserx.github.io/VPN-Bypass/).

- [Getting started](https://geiserx.github.io/VPN-Bypass/getting-started/): Homebrew, DMG, source, and the first run
- [Routing modes](https://geiserx.github.io/VPN-Bypass/routing/): Bypass, VPN Only and Custom; routes and rules
- [Usage](https://geiserx.github.io/VPN-Bypass/usage/): the dropdown, the Settings pages and the `vpnb` CLI
- [MCP server](https://geiserx.github.io/VPN-Bypass/mcp-server/): let an AI agent read and change VPN Bypass
- [How it works](https://geiserx.github.io/VPN-Bypass/how-it-works/): supported VPN clients and how they are detected
- [Other VPNs and proxies](https://geiserx.github.io/VPN-Bypass/coexistence/): what it touches when several tunnels or proxies run
- [Troubleshooting](https://geiserx.github.io/VPN-Bypass/troubleshooting/): Gatekeeper, routes, DNS and proxy errors
- [Development](https://geiserx.github.io/VPN-Bypass/development/): build, test, contribute

What changed between versions is on the [Releases](https://github.com/GeiserX/VPN-Bypass/releases) page; planned work is in the [roadmap](ROADMAP.md).

## Related projects

[vpn-bypass-mcp](https://github.com/GeiserX/vpn-bypass-mcp): an MCP server that lets an AI agent such as Claude Code read and change VPN Bypass through the same socket as `vpnb`.

## Support this project

Some links below are referral links — using them supports this project at no extra cost to you.

- Up to 20% off your first 12+ month plan (new customers) at [Hostinger VPS](https://www.hostinger.com/vps-hosting?REFERRALCODE=ZETQINFOOMAB) (code `ZETQINFOOMAB`): a Linux VPS for your own proxy or VPN endpoint, ready for Docker.
- $20 credit at [Railway](https://railway.com?referralCode=QfZlHJ) when you sign up through this link and upgrade to a paid plan: run Git repos and Docker containers as a managed service.
- [AdGuard VPN](https://adguard-vpn.com?aid=138805): a personal VPN for your Mac and phone. VPN Bypass sends the services you pick around its tunnel, like any other VPN.
- 10% off Raycast Pro at [Raycast](https://raycast.com/?via=sergio-fernandez): a macOS launcher with script commands, handy for running `vpnb` from the keyboard.

Every GeiserX discount and way to help is on [geiserx.github.io/referrals](https://geiserx.github.io/referrals/), and the [support page](https://geiserx.github.io/VPN-Bypass/support/) has the full list.

[CashPilot](https://github.com/GeiserX/CashPilot) is a self-hosted dashboard that runs passive-income apps on hardware you already have. What it earns depends on your country, ISP and hardware. Its sign-up links are referral links that also support these projects.

A star on GitHub helps other people find the project. You can also back the work on [GitHub Sponsors](https://github.com/sponsors/geiserx) or [Buy Me a Coffee](https://www.buymeacoffee.com/geiser).

## License

[GPL-3.0-or-later](LICENSE). Made possible by generous supporters: **Lee**.
