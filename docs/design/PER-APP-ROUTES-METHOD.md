# Final design: Per-app routing method "Routes", loopback-DNS wildcard fix, and a visible "0 app rules" note (issue #297, v6.7.0)

- **Base:** `v6.6.2` (1588e336). Every file:line below refers to that commit, and every one this document relies on was re-read in the code.
- **Helper:** 2.11.1 → **2.12.0** (`HelperProtocol.swift:266`; `Helper/Info.plist` short version 2.12.0, `CFBundleVersion` 23 → 24).
- **`schemaVersion`:** unchanged.

**Basis.** This document starts from the winning "user" design (scores 41 / 41 / 41.5). It adds ideas from the other two designs and fixes every flaw the judges found:
- **Kept from "user":** two small guarded helper calls, app-side enumeration, per-app routes as `ActiveRoute`s, and the UX.
- **Taken from "minimal":** a static-signature identity cache keyed by path+mtime, reuse of `WildcardLedger` / `WildcardSafetyGuard` / `WildcardLearnLimiter` / `OpenTCPPeers` without changes, a stale-ledger cleanup at launch, teardown on VPN down, gateway change and kill switch, Custom non-Direct ranges added to the guard, and the local upstream also on the Block branch.
- **Taken from "robust":** via-VPN and "no address" socket counts, the direct-path-failed check with backoff, a 60-minute cap on shared use, a refusal when a VPN product owns the loopback resolver (later dropped, L8), and refusal (never CHANGE) on EEXIST.
- **Dropped:** robust's helper keeper, PROTO2 tag, lease and its `removeRoute` change; robust's SERVFAIL-on-any-duplicate loop guard (replaced by a depth cap); bundle-member matching (removed so both methods match the same processes).

---

## A. Config shape, migration, downgrade

### A.1 Shape (`Sources/VPNBypassCore/ConfigModel.swift:102-119`)

```swift
/// How per-app routing reaches the listed apps. Global: ProfileSettings (NetworkProfiles.swift:142-192)
/// does not carry flowEngine, so the method does not change with the network profile.
public enum PerAppMethod: String, Codable, CaseIterable, Sendable {
    case systemExtension            // wire "systemExtension"; default, today's behaviour
    case routes                     // wire "routes"
}

struct FlowEngineSetting: Codable, Equatable {
    /// "The system extension is wanted". Meaning unchanged since 6.1; the only key 6.6.2 reads.
    /// Always false while method == .routes.
    var enabled: Bool = false
    var safetyNetTargets: [String]
    /// New in 6.7.0. Missing or unknown value -> .systemExtension.
    var method: PerAppMethod = .systemExtension
    /// New in 6.7.0. The Routes method's switch. Always false while method == .systemExtension.
    var routesEnabled: Bool = false

    /// The one switch the UI and `vpnb engine.on|off` show.
    var isOn: Bool { method == .routes ? routesEnabled : enabled }
    var wantsRoutes: Bool { method == .routes && routesEnabled }
    /// The switch set for the current method; the other method's switch false.
    func switched(_ on: Bool) -> FlowEngineSetting
    /// `m` chosen, with the switch's position carried over (on stays on, off stays off).
    func with(method m: PerAppMethod) -> FlowEngineSetting
}
```

Two decoder lines are added to the hand-written `init(from:)` (`:114-118`), plus the invariant:

```swift
method = (try? c.decodeIfPresent(PerAppMethod.self, forKey: .method)) ?? .systemExtension
routesEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .routesEnabled)) ?? false
// The method decides which switch counts; the other is forced off (hand edits, a later build).
if method == .routes { enabled = false } else { routesEnabled = false }
```

- **Encoding** stays synthesized, so the new keys are written.
- **`Config.init(from:)`** (`:228`) already decodes `flowEngine` as a whole and needs no new line.
- **An unknown `method` value** decodes as `.systemExtension` with `routesEnabled` false. It never fails the load and never latches `isConfigLoadFailed` (the `geoSync` pattern at `:232`).
- **`sanitizedForExport`** (`:481-506`) needs no change: the fields are an enum and a bool.
- **Learned addresses** never go into `config.json` (see C.4).

On disk, Routes on looks like this:
`"flowEngine":{"enabled":false,"safetyNetTargets":[…],"method":"routes","routesEnabled":true}`

**Defensive gate.** `FlowEngineWiring.swift:16-19` changes `saveEnabled` to:

```swift
saveEnabled = { on in
    rm.config.flowEngine.enabled = on && rm.config.flowEngine.method == .systemExtension
    if on { rm.saveConfig() } else { try rm.saveConfigThrowing() }
}
```

- `isEnabled` stays `config.flowEngine.enabled` (`:15`). Under Routes it is always false, so fact-check A (the switch could not save "off") cannot happen.
- Even a stray `setEnabled(true)` under Routes can never write `enabled: true`.

### A.2 Migration from 6.6.2

No code is needed.
- `{"flowEngine":{"enabled":true}}` decodes to `.systemExtension` with `routesEnabled` false. Behaviour is identical, including the extension being blocked while Proxifier runs.
- The only new thing such a user sees is the **Use Routes Instead** button in the blocked state.
- The helper updates itself to 2.12.0 with no password (2.8.0+ self-update).

### A.3 Downgrade to 6.6.2

| 6.7.0 state | What 6.6.2 does |
|---|---|
| Extension method, on or off | Same as today. Its next save drops `method` and `routesEnabled` (synthesized encoder; proven for another key at `ProxyCoexistenceTests.swift:613-623`). |
| Routes on (`enabled:false, method:routes, routesEnabled:true`) | Per-app routing is **off**. No extension starts and nothing asks for approval. The Apps list is kept. |
| Routes on, 6.7 quit normally first | The kernel is clean: `cleanupOnQuit` → `removeAllRoutes` (`RouteManager.swift:6926`, `:3103`) takes the `app:` entries. |
| Routes on, 6.7 crashed, then downgraded | The per-app `/32`s are plain PROTO1 routes. 6.6.2's startup sweep removes them on the paths where it runs (`:2308`, `:2388`, `:3496`). Otherwise they stay until a reboot: the Custom-cache path returns at `:3429-3430` before the sweep, and the full apply has no sweep. `app-routes.json` is ignored. This is accepted and documented (K-R10). |
| Upgrading again after 6.6.2 saved | The method reads as System extension, with the switch where 6.6.2 left it. The Routes choice is lost, never inverted. |
| Helper | 6.6.2 expects 2.11.1 and sees 2.12.0. `versionCheckVerdict` returns `.update` (`HelperManager.swift:605-611`). `useOrUpdateOlderHelper` adopts 2.12.0, which supports `adoptable` (`:216-224`). The background reinstall of 2.11.1 then asks for the password, because self-update accepts only strictly newer versions (`HelperProtocol.swift:359-362`, `:443`). Every helper downgrade does this today; the release note says so. Nothing 2.12.0 wrote needs 2.12.0 to be removed. |

### A.4 Profiles and import

- The method is global and the Apps list is per profile (`NetworkProfiles.swift:151,180`).
- Import arrives through `rm.$config`, and both engines follow it (rows E-17 and E-18).

---

## B. Enumeration: where, matching, cadence, protocols, IPv6

### B.1 Where: in the app, not the helper

- **Readable without root.**
  - The listed apps come from the chooser (`BypassApps.swift:264-313`) and run as the user.
  - Same-uid descriptor lists can be read without root. `TunnelOwnership.swift:11-13` says only root daemons were denied; `loopback_peer_auth.c:40-130` already walks TCP sockets unprivileged in the app.
  - The app is not sandboxed (`entitlements/app.entitlements`).
- **System-wide use for expiry does not need root either.** `netstat -an -p tcp` is unprivileged and already used (`OpenTCPPeers`, `WildcardRoutes.swift:630-644`). This answers robust's main argument for root enumeration.
- **The helper's job stays small:** write and remove guarded routes. No per-second XPC, no signature parsing as root, and no new helper file.
- **Cost, documented:** processes of other users or root cannot be read. They are counted as `unreadable`, and their Apps row says so.

### B.2 Process matching (new `Sources/VPNBypassCore/AppProcessIdentities.swift`, `AppSocketSweep.swift`; neither is helper-compiled)

1. **Process scan.**
   - `proc_listpids(PROC_ALL_PIDS)`, skipping our own pid.
   - For each pid: `PROC_PIDTBSDINFO` gives `pbi_uid` and `pbi_start_tvsec/usec`; `proc_pidpath` gives the path.
   - The pid → path entry is cached under `(pid, start time)`, so a reused pid is read again.
2. **Identity, from the static signature.**
   - `SecStaticCodeCreateWithPath(path)` + `SecCodeCopySigningInformation` give `kSecCodeInfoIdentifier` and `kSecCodeInfoTeamIdentifier`.
   - Cached under `path + mtime + inode`, the `TunnelOwnerTeams` pattern (`FlowEngineWiring.swift:56-85`).
   - It is unprivileged and needs no Security call per pid. A binary replaced at the same path is read again.
   - **Cost, documented:** the identity is the file's at the process's path, not the code running in the process. The extension reads the flow's audit token; Routes has no flow, only a socket list. A process whose executable was replaced at the same path after it started (the identity cache follows path, mtime and inode, so a new file is read again) is matched by the file now at that path, so its sockets can count for another app's rule (or escape a team exclusion). A process whose path changes between the process scan and the socket walk is dropped (`AppSocketSweep.processIdentityMatches` rechecks pid, start time, UID and path). Only a process of the same user can arrange that (other users' processes cannot be read), and that user can already change VPN Bypass's own rules; what it gains is a host route around the VPN for an address it connects to, which the safety guard still checks. Use the System extension method where the signing identity of the running code must decide.
3. **Rule: exactly the extension's.** Extract `FlowDecider.firstMatch` (`Sources/VPNBypassPolicy/FlowDecider.swift:297-310`) into a public function, and make the existing `firstMatch(_:_:)` call it:
   ```swift
   extension AppMatcher {
       /// First matcher naming the app: dotted pattern = signing id equal or a dot-boundary child;
       /// dotless = executable basename. Shared by the extension and the Routes method.
       public static func firstMatch(_ matchers: [AppMatcher], signingIdentifier: String,
                                     executablePath: () -> String?) -> AppMatcher?
   }
   ```
   - The matchers come from `FlowPolicyCompiler.compile(await rm.flowPolicyInput(), generation: 0)`, which also covers Pause, kill switch and VPN Only (`FlowPolicyCompiler.swift:119-153`).
   - A process counts only when its **first** match has `egress == .direct`. A `vpnDefault` or `unsupported` matcher placed earlier wins, so Custom first-match order holds.
4. **Declined, mirroring `FlowDecider.decide` steps 2 and 6:**
   - VPN Bypass's own identifiers;
   - teams in `FlowDecider.protectedTeams` (`:223-240`, which includes Proxifier `NXELXU5YLW` and Proton `J6S6Q257EK`);
   - teams in `policy.declinedTeams` (the live tunnel owners' teams).
5. **Not covered, the same as the extension, and documented:**
   - children whose signing id is unrelated, including helpers inside the `.app`;
   - processes launched by a listed app (matching by parent pid);
   - shared system XPC services (WebKit networking).
   - Bundle-member matching is **dropped**: it would make the two methods match different processes. A user can list a helper's executable name as its own dotless entry.

### B.3 Sockets (pure parser `AppSocketSweep.classify`)

Loop pattern from `TunnelOwnership.swift:160-206`: `PROC_PIDLISTFDS`, then `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)` for each socket fd of **matched, same-uid pids only**.

- **TCP** (`soi_kind == SOCKINFO_TCP`, `pri_tcp.tcpsi_ini`, `tcpsi_state`):
  - *learned* in SYN_SENT(2), SYN_RECEIVED(3), ESTABLISHED(4) and CLOSE_WAIT(5);
  - *in use* (refreshes `lastSeen`) in states 2-9;
  - LISTEN, CLOSED and TIME_WAIT are ignored, except a CLOSED socket that another transparent proxy carries (M1).
- **Connected UDP** (`SOCKINFO_IN`, `soi_protocol == IPPROTO_UDP`, foreign address and port not zero) is learned and in use. QUIC is covered, which the extension cannot do. Unconnected UDP has no peer.
- **Address family:**
  - `INI_IPV4` → `insi_faddr.ina_46.i46a_addr4`;
  - `INI_IPV6` with a v4-mapped foreign address (`::ffff:a.b.c.d`) is treated as IPv4;
  - any other IPv6 is **counted per rule (`ipv6`) and never routed**.
- **Remote ports 53 and 853** are skipped: a public resolver is shared by every app.
- **A connected socket whose foreign address is 0** is counted as `unaddressed`. This is the sign of a flow-divert socket that carries no address (S2), and nothing is routed for it.
- **Path, from `insi_laddr`:**
  - on one of the physical interface's IPv4 addresses (`getifaddrs`, read once per sync) → `direct`;
  - otherwise → `viaVPN`, typically a connection opened before its route.

  Both counts go to the status. This shows the first-connection limit honestly.

```swift
struct AppSocketSweep {
    struct ProcessRow: Equatable, Sendable { var pid: pid_t; var start: UInt64; var uid: uid_t; var path: String }
    struct Connection: Equatable, Sendable {
        enum Proto: Sendable { case tcp(state: Int32), udp }
        var pid: pid_t; var proto: Proto; var remote: String?   // IPv4 dotted, nil = IPv6/unaddressed
        var ipv6: Bool; var unaddressed: Bool; var direct: Bool
    }
    static func processes() -> [ProcessRow]                                  // ~750 pids, < 2 ms
    static func connections(of pids: [pid_t], physicalAddrs: Set<UInt32>) -> (rows: [Connection], unreadable: Set<pid_t>)
    static func classify(_ info: socket_fdinfo, pid: pid_t, physicalAddrs: Set<UInt32>) -> Connection?   // pure, tested
}
actor AppProcessIdentities {
    struct Identity: Equatable, Sendable { var signingID: String?; var team: String? }
    func identity(path: String) -> Identity            // path+mtime+inode cache
}
```

### B.4 Cadence

| Tick | When | Work |
|---|---|---|
| Process scan | Every 5 s while the engine is `active`, and at once on `NSWorkspace.didLaunchApplication` / `didTerminateApplication` | `processes()` plus cached identities, then `firstMatch` |
| Socket tick | Every **1 s** (leeway 0.2 s), only while `active` and at least one matched process runs | `connections(of: matchedPIDs)`, guard, add |
| Maintenance | Every 60 s while anything is held | netstat, expiry, direct-fail, kernel-missing check, ledger save |

- When the engine is off, waiting or paused, no timer runs.
- Scans run in `Task.detached` and return value types. The bookkeeping runs on `@MainActor`.
- **Why 1 s:** the first connection to a new address is lost to the tunnel anyway. Speed matters for the reconnects a player makes when it seeks or fetches the next segment.

### B.5 IPv6 policy

- Never routed. The kernel engine is IPv4-only (`RouteKernel.swift:374-380` `sockaddr_in`; `isValidIP` takes dotted quads only, `HelperTool.swift:763-771`).
- Counted per rule and shown on the Apps row, in `engine.status`, `engine.routes` and diagnostics.
- No AAAA suppression is added.

---

## C. Route ownership, guard, expiry, ledger, cleanup, apply paths

### C.1 Ownership

- A per-app route is `ActiveRoute(destination: ip, gateway: localGateway, source: "app:" + ruleID)`. `ruleID` is the Apps-list entry's UUID or the Custom process rule's UUID (`AppMatcher.ruleID`, `FlowPolicy.swift:32-34`).
- In the kernel it is an ordinary unscoped host route tagged `RTF_UP|RTF_STATIC|RTF_PROTO1` (`RouteKernel.swift:114`).
- There is no PROTO2 tag and no helper journal. The app's ledger plus PROTO1 is enough, the same lifecycle as wildcard routes.

```swift
enum AppRouteSource {
    static let prefix = "app:"
    static func source(for ruleID: String) -> String
    /// "app:" followed by a parseable UUID, so a service named "app:x" never collides.
    static func isAppRoute(_ source: String) -> Bool
    static func ruleID(of source: String) -> String?
}
```

### C.2 Install guard (two layers)

**App side,** in `AppRoutesEngine` before the call. Each refusal is counted by reason:

1. **The guard** `WildcardSafetyGuard.refusal(for: ip, spec: nil)` (`WildcardDNS.swift:648-662`, used unchanged):
   - `notPublic` covers RFC 6890 space, including 198.18/15 and 240/4, the fake-IP ranges proxies use (`:617-621`);
   - `protected`.

   The guard is rebuilt on each `sync()`, not per tick, by the new `AppRoutesEngine.safetyGuard(...)`:
   - **`excludedHosts`:** `localGateway`; `vpnGateway` when it is an IP; `detectedDNSServer`; every IPv4 nameserver in `scutil --dns`; the plain-IPv4 entries of `fallbackDNS`.
   - **`excludedRanges`:**
     - VPN Only CIDRs (`inverseDomains`, enabled, `isCIDR`; as in `WildcardRoutes.swift:381-383`);
     - in Custom mode, every IP and CIDR rule whose route is not Direct;
     - every destination in `activeRoutes` whose gateway is not `localGateway`. This keeps any user route into a tunnel whole.
2. **`alreadyRouted`:** the address is already in `activeRoutes` under any source (listed or wildcard). It is skipped and no app entry is added.
3. **`limit`:** `WildcardLearnLimiter.admit(ip, suffix: "app:" + ruleID, nowNS:)` (`WildcardDNS.swift:687-724`, unchanged: 2048 per rule, 120 new per minute per rule), plus an engine-wide cap of 1024 live per-app routes.
4. **`backoff`:** the address failed its direct-path check less than 30 min ago (C.3).

**Helper side,** in the new `addAppRoutes` (D):
- `WildcardSafetyGuard(dictionary: context).refusal(for:)`, `isValidIP`, `allowsInstall`;
- then the pure step `RouteKernel.appRouteInstallStep` over the `installIndex` snapshot. The snapshot drops `RTF_WASCLONED` clones (`RouteKernel.swift:282-309`), so a connected destination's clone never counts as "another program's route":
  - `nil` → RTM_ADD (PROTO1);
  - our host route, not a block, through this gateway → `alreadyInPlace`;
  - **anything else** → refuse `routedOtherwise`. This covers another program's host route (OpenVPN's pin of its server via 192.168.1.254, the real protection under def1, where `vpnGateway` is `iface:utun10`, `RouteManager.swift:6587-6597`, `:6253-6262`), our own route through another gateway, and our block.
- **EEXIST on ADD → refuse.** It is never turned into a CHANGE, unlike `installRoute` at `HelperTool.swift:331-338`.

### C.3 Expiry and TTLs

The ledger is `WildcardLedger` (`WildcardRoutes.swift:391-438`), reused unchanged and keyed by `ruleID` instead of suffix. Every tick calls `ledger.record(ip, suffix: ruleID, at: now)` for each in-use remote of that rule.

| When | Rule | Constant |
|---|---|---|
| Maintenance (60 s) | `ledger.expired(at:maxAge: 600, openPeers: OpenTCPPeers.parse(netstat))`: no listed-app socket for 10 min **and** no ESTABLISHED TCP to it from anyone. If netstat fails, nothing expires on this rule (copies `WildcardEngine.expire`, `:435-453`). | `idleTTL = 600 s` |
| Maintenance | `ledger.expired(at:maxAge: 3600, openPeers: [])`: no **listed** app has used it for 60 min, whatever else is connected. This bounds how long unlisted apps share the bypass. | `unownedCap = 3600 s` |
| Maintenance | **Direct path failed.** In the 20 s after install, at least 3 socket ticks saw the rule's sockets to the address in SYN_SENT with `direct` true, and none ESTABLISHED with `direct` true. The route is removed and the address is refused for 30 min. This catches a pf kill switch (`VPNKillSwitch.swift:4-7` reads only the NE plist) or an ISP filter. | `directFailWindow = 20 s`, `backoff = 1800 s` |
| Sync | The rule is no longer a Direct matcher (app removed or off, Custom change, profile switch) → its routes go **now**. | — |
| Sync | The rebuilt guard now refuses the address (`excludedHost`, `insideExcludedRange`, `notPublic`) → removed **now** (guarded remove; never "released and forgotten", the flaw found in robust). | — |
| Maintenance | It vanished from the kernel table → the entry is forgotten without a delete and relearned on the next sighting. | — |
| Event | Teardown at once, with no wait for open peers, on: switch off, method change, VPN down, local gateway change, kill switch, VPN Only, Pause/Remove All/mode/profile (via `routesCleared`), quit. | — |

**Removal path.**
- `removeAppRoutes(ips, gateway:)` (D) deletes only `isOurs && isHost && !isOurBlock && gatewayAddress == gateway`, from a table read inside `routeQueue`. ESRCH counts as removed.
- The kernel route stays when another `activeRoutes` entry still holds the address (the `stillNeeded` logic of `WildcardEngine.removeLearned`, `:458-473`). A shared address goes only from the app's books.
- A failed removal keeps the entry, and the next pass retries.

### C.4 Ledger and persistence

- **File:** `~/Library/Application Support/VPNBypass/app-routes.json`, next to `wildcard-routes.json` (`RouteManager.swift:534`). Mode 0600, written atomically (`WildcardLedger.save`).
- **Not** exported and **not** in profiles.
- **Saved** 2 s after any change (debounced), at every maintenance pass, and at once when cleared. A new address's row and the add's gateway are saved before the add itself, and no add is sent when that save fails (R10), so a crash leaves no route the ledger does not name; the 2 s delay holds back only later changes, such as a last-seen time.
- **`ledgerDestinations(config:)`** returns the ledger addresses whose `ruleID` is a Direct matcher of `FlowPolicyCompiler.compile(Input(config:, paused:false, killSwitchActive:false, physicalInterface:nil, tunnelOwnerTeams:[]))` and whose `lastSeen` is within `unownedCap`. It is empty unless `wantsRoutes`.
- **`adoptLedgerIfNeeded()`** copies `WildcardEngine.swift:364-389`. It runs on the first `routesApplied()` after launch: a ledger address still in the kernel as our host route **through the current `localGateway`** becomes an `ActiveRoute` again. The rest go to cleanup.
- **Launch cleanup** (from minimal). In that same first `routesApplied()`, a ledger address that was not adopted (Routes off, rule gone, too old, other gateway) is removed with `removeAppRoutes(ip, gateway: <kernel gateway>)` when the kernel still has our host route there and no `activeRoutes` entry holds it. Then the ledger forgets it.
  - It runs after the apply commit, so a listed route at the same address is already in `activeRoutes` and is kept.
  - Each row also records the gateway its route went in through (`WildcardLedger.gateways`). An add's gateway is saved apart before the add (`pendingGateways`) when the row does not name it yet, and becomes the confirmed one when the add succeeds; a crash between the add and the confirmation's save leaves a route the cleanup still knows as ours. When the kernel shows our tag through neither of these, another program changed the route in place (a VPN client's server pin, say). The cleanup forgets the row and leaves the route: the row never authorizes deleting a route that is no longer the one we installed. The address goes to `relinquished` with that gateway, and the startup sweep, which deletes by destination, keeps it while a route with our tag is still there, through any gateway, since the tag alone does not prove it ours: a route moved on again (G2 to G3) stays kept (`AppRoutesEngine.sweepKeeps`). Only once the route has gone is the address forgotten, so no count limit ever evicts a live exemption; a new row for the address (our own route again) clears it. While the route is there the Routes method never claims it either: a listed app's connection to the address is refused (`routedOtherwise`), since an add would find the route in place and claim it without installing anything, and turning Routes off would then delete it; once the route has gone, the address is forgotten and learned afresh. Kept: the tag cannot tell a route of ours apart, so if the original route goes and a wildcard of ours installs a new one at the address, and the app then exits uncleanly before a drain records it, the next launch keeps that route under the old exemption instead of sweeping it. It stays until it goes (a reboot clears it); the error is a route of ours left in place, never another program's route deleted. The same holds when this app moves the route itself (a listed or wildcard install that changes it in place) and its entry commits only after a teardown or maintenance recorded the move: the record stays while the route is there, since an entry in the model cannot prove whose route the kernel holds, and goes once the route goes. A route a guarded delete keeps or the maintenance finds moved is recorded at once (`AppRoutesEngine.noteTakeovers`), with an add still out too. A ledger from before these fields has no gateways and is cleaned up as before.
  - This closes the startup-sweep gaps (`:3429-3430`, full apply) for our own routes.

### C.5 Crash, quit and helper restart

- **Quit:** `cleanupOnQuit` → `removeAllRoutes` takes the `app:` entries. An add still in flight is in `pendingKernelAdds`, which quit sweeps (`:6926-6950`).
- **App crash or `kill -9`:**
  - The routes stay, as listed and wildcard routes do. They point at the local router, so no traffic is stranded.
  - At relaunch: the startup sweep keeps `ledgerDestinations` (C.6), then adoption or launch cleanup runs.
  - If the app is never relaunched, they stay until a reboot (documented).
  - A helper lease is ruled out (K).
- **Helper restart or self-update:** kernel routes are untouched (`HelperManager.swift:101-111` comment).
  - XPC calls fail until the helper is back, and the engine keeps its records and retries on the next tick.
  - `restoreAfterHelperRestart` gets `RouteManager.shared.appRoutes.helperRestarted()` next to `wildcards.helperRestarted()` (`:111`). It re-reads `supportsAppRoutes` and runs a sync.
- **Mid-call teardown.** `RouteManager.addAppRoutesTracked` (new, mirrors `addRoutesBatchTracked` `:6230-6276`) does the following:
  1. refuses while paused or shutting down;
  2. inserts the addresses into `pendingKernelAdds` before the call and subtracts the refused ones after;
  3. the engine takes `acquireRouteOperation()` (skipping the tick if busy) and captures `routeEpoch` (`:378`);
  4. if the epoch moved, or the engine is suspended, after the await, the installed addresses not held by `activeRoutes` are removed with `removeAppRoutes` at once (the `WildcardEngine.record` suspended path, `:337-344`);
  5. otherwise each becomes an `ActiveRoute`, then `pendingKernelAdds.subtract`.

### C.6 Every RouteManager and apply-path site (lane B)

| Site | Change |
|---|---|
| `RouteManager.swift:445`, `:534` | `let appRoutesLedgerURL = appDir.appendingPathComponent("app-routes.json")` |
| `:457` | `private(set) lazy var appRoutes = AppRoutesEngine(manager: self, ledgerURL: appRoutesLedgerURL, helper: HelperManager.shared)` (stub in lane 0) |
| `:486-491` | Add `nonisolated static func isLearnedRoute(_ r: ActiveRoute) -> Bool { isLearnedWildcardRoute(r) \|\| AppRouteSource.isAppRoute(r.source) }`. `listedRoutes` (`:491`) uses it. `isLearnedWildcardRoute` is kept. |
| `:1444` `blockListedAddresses` | `!Self.isLearnedRoute($0)` |
| `:2749`, `:2898`, `:3508`, `:3792` | `appRoutes.routesApplied()` after each `wildcards.routesApplied()` |
| `:3202` `removeAllRoutes` | `await appRoutes.routesCleared()` after `wildcards.routesCleared()` |
| `:3496` startup sweep `desired` | `+ appRoutes.ledgerDestinations(config: config)` |
| `:3715` `learnedDestinations` | `filter(Self.isLearnedRoute)` |
| `:3788` commit | `activeRoutes = newRoutes + activeRoutes.filter(Self.isLearnedRoute)` |
| `:6163` `reconcileMissingRoutes` | `for r in activeRoutes where gatewayFor[r.destination] == nil && !AppRouteSource.isAppRoute(r.source)`. A vanished per-app route means the network changed; the engine forgets it and relearns it through the guarded add. (Reconcile only re-adds absent addresses, `:6141-6146`, so the risk was small; the exclusion keeps every per-app write on the guarded path.) |
| `:6230` (new function next to it) | `func addAppRoutesTracked(_ ips: [String], gateway: String, guard: WildcardSafetyGuard) async -> AppRoutesInstallReply?` |
| `:6779` `updateHostsFile` orphan scan | also skip `AppRouteSource.isAppRoute(route.source)`, or `app:<uuid>` is taken for a deleted domain or service |
| `:7476`, `:7533` profile logs | append `, Apps list N on` (symptom c) |
| Left alone | `WildcardEngine.removeLearned` (`WildcardEngine.swift:459`, wildcard-only filter); `removeRoutesForSource` (`:5179`) and DNS-refresh `stillNeeded` (`:4503`), which already test all of `activeRoutes`; `vpnBoundDestinations` (`:2494`): the engine tears its own routes down on VPN down; `hasInstalledRoutes` (`:1183`, `:1221`), the kept count (`:1379`) and PauseGate (`:3219`) count learned routes as they already do for wildcards |

**Wiring.** `VPNBypassApp.swift:142` and `:158` get `RouteManager.shared.appRoutes.start(observing: RouteManager.shared)` next to `FlowEngineManager.shared.start`. It subscribes to `$config`, `$pauseState`, `$vpnKillSwitch`, `$localGateway`, `$vpnInterface` and `$isVPNConnected`, debounced 300 ms (the same set as `FlowEngineWiring.swift:36-47`).

---

## D. Helper API (2.12.0)

### D.1 XPC (`Sources/VPNBypassCore/HelperProtocol.swift`, block "Since 2.12.0")

```swift
/// Routes for the servers per-app routing's Routes method found the listed apps connected to.
/// Each address must pass `WildcardSafetyGuard(dictionary: context)` (around the VPN: public only,
/// no excluded host or range), then `RouteKernel.appRouteInstallStep` over one silent table read
/// (clones ignored): added (RTF_PROTO1 host route to `gateway`) only where nothing comparable is
/// there; already in place when our host route to `gateway` is; refused otherwise (another
/// program's host route, our route through another gateway, a block). EEXIST on the add refuses,
/// never rewrites. Runs on `routeQueue` through `priorityLane`. At most 64 addresses. Since 2.12.0.
/// - reply: addresses that now have the route; refused ones -> reason code
///   (notPublic, protected, excludedHost, insideExcludedRange, routedOtherwise, invalid, failed).
func addAppRoutes(ips: [String], gateway: String, context: [String: String],
                  withReply reply: @escaping ([String], [String: String]) -> Void)

/// Removes the host routes at `ips` that are ours (RTF_PROTO1), not blocks, and go to `gateway`;
/// leaves every other route alone. An absent route counts as removed. On `routeQueue`, one table
/// read. At most 64. Since 2.12.0.
/// - reply: removed; kept (not ours, another gateway, a block, a wildcard's record waiting for
///   the next drain, or the delete failed); and the kept ones for which nothing was written to the
///   routing socket (all but a failed delete). The app stamps a possible write before the call
///   and takes the stamp back only when the reply shows no write for any address of the request;
///   no reply, an add in flight or an unreadable table keep it. Best effort, not exact: an
///   address absent at the read that is installed before the helper's delete and then deleted
///   is counted only if its installer stamped (the batch funnels do; a single repair add does
///   not), and one the helper's wildcard forwarder installed is kept unwritten (its record waits
///   for the drain).
func removeAppRoutes(ips: [String], gateway: String,
                     withReply reply: @escaping ([String], [String], [String]) -> Void)
```

**Helper implementation** (`Helper/HelperTool.swift`, lane A):
- Both calls validate `count <= 64` and `isValidGateway`.
- `addAppRoutes` uses `HelperTool.priorityLane.submit(on: routeQueue)` (the pattern at `WildcardForwarder.swift:387-425`), so a 1000-route batch cannot hold it.
- Both use new pure functions in `RouteKernel.swift` (helper-compiled, tested from the app target):

```swift
extension RouteKernel {
    public enum AppRouteStep: Equatable, Sendable { case add, alreadyInPlace, refuse }
    public static func appRouteInstallStep(current: KernelRoute?, gateway: String) -> AppRouteStep
    public static func appRouteMayGo(current: KernelRoute?, gateway: String) -> Bool   // isOurs && isHost && !isOurBlock && gw ==
}
```

- The delete reuses `deleteRoute` (`HelperTool.swift:348-364`) after the guarded check. An RTM_DELETE carries no gateway (`RouteKernel.swift:139-143`), so the gateway check is the table read, made on the same serial queue. The remaining window is microseconds against other writers.
- No new helper file, so no Makefile edit.

### D.2 DNS spec change (same bump)

- `WildcardSpec` gains `localUpstream: Bool` (key `"local":"1"`) and `localRefuseTeams: [String]` (key `"localRefuse"`, comma-joined team ids).
- Validation is in D.4 / F.2.

### D.3 Version and gating

- `HelperConstants.helperVersion = "2.12.0"` (`HelperProtocol.swift:266`), with the comment:
  `// 2.12.0: addAppRoutes/removeAppRoutes (per-app routing by routes: guarded add, refuse on another program's route, guarded delete); a wildcard around the VPN may ask a DNS server on this Mac (spec "local": loopback upstream, socket not bound) (#297). A 2.8.0 or later helper installs this one itself.`
- `Helper/Info.plist`: 2.12.0 / 24.
- `HelperManager.MethodSince` (`HelperManager.swift:500-516`):

```swift
static let appRoutes = "2.12.0"
static let localUpstream = "2.12.0"
var supportsAppRoutes: Bool { runningHelperSupports(MethodSince.appRoutes) }
var supportsLocalUpstream: Bool { runningHelperSupports(MethodSince.localUpstream) }
// AppRoutesHelper conformance (contract in J): nil = unsupported, not ready, or no reply.
func addAppRoutes(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard) async -> AppRoutesInstallReply?
func removeAppRoutes(_ ips: [String], gateway: String) async -> AppRoutesRemoveReply?
```

**With an older helper (< 2.12.0):**
- Unsupported calls return nil at once, never after the deadline. The Routes state is `waitingForHelper` and nothing is installed.
- **There is no fallback to `addRoutesBatch`.** It CHANGEs other programs' host routes (`HelperTool.swift:132-174`, `:305-344`).
- Local wildcard specs are never sent to such a helper. A 2.11.1 helper drops an invalid spec and still replies ok (`HelperTool.swift:658-662`), so the planner skips the wildcard with a reason instead.
- A 2.8.0+ helper updates itself with no password, so this normally clears during the first launch.

### D.4 Forwarder (`Helper/WildcardForwarder.swift`)

1. **`forward(_:query:spec:overTCP:)`** (`:443-447`): `ifIndex: spec.localUpstream ? nil : index`. The `index != 0` guard stays, so a spec whose interface is gone still answers nil. This is the unbound path the delegation forward already uses (`:453-461`). Still port 53, never 53530.
2. **Owner check in `configure`, once per configure.** For each local spec:
   - find the process with a UDP socket bound to `upstream[i]:53`, using a helper-local function in `WildcardForwarder.swift` built on the libproc loop pattern of `TunnelOwnership.swift:160-206`;
   - read its team with `SecStaticCodeCreateWithPath`.
   - **No listener** → drop the spec, unserved `"!local-none:<suffix>"`.
   - **Team in `localRefuseTeams`** (`FlowDecider.protectedTeams` ∪ live tunnel-owner teams, sent by the app because the helper does not link VPNBypassPolicy) → drop, `"!local-vpn:<suffix>"`.
   - **Unsigned or unreadable** (a Homebrew dnscrypt-proxy) → allowed.
3. **Loop cap** (fixes robust's fatal SERVFAIL-on-any-duplicate). At most **4** identical `(name, type)` queries may be in flight to a local upstream; a 5th gets SERVFAIL at once, logged once per suffix. Normal use (mDNSResponder retry plus two apps) stays under 4. A resolver that forwards back through the system stub hits the cap within milliseconds instead of piling up for 4 s. The 4 s `upstreamBudget` (`:39`) still bounds every query.

---

## E. State model and transitions

### E.1 Facade (`PerAppSwitch`, lane 0 contract, lane B body)

The only writer of the per-app switch and method. The UI toggle, the Method picker, **Use Routes Instead** and `engine.on|off|method` all go through it. (The name `PerAppRouting` is already taken by the words enum at `PerAppRoutingGroup.swift:11`.)

- **`setOn(on)`:**
  - extension → `FlowEngineManager.shared.setEnabled(on)`, unchanged;
  - Routes → `config.flowEngine = config.flowEngine.switched(on)`, then `saveConfig()`. The engine follows `$config`.
- **`setMethod(.routes)`:**
  - One save: `config.flowEngine = config.flowEngine.with(method: .routes)` gives `{enabled:false, method:routes, routesEnabled: <was on>}`.
  - It must **not** call `setEnabled(false)`, which would run `.remove` and ask for the password (`FlowEngineManager.swift:211-217`).
  - `$config` → `inputsChanged` → `followSwitch` (`:304-311`) → `turnOff()` with the default `.disable` (no password; R12 scoped default removed `:565`). `revokeAndSaveOff` then writes nothing (`:234-235`).
  - At a later launch, `begin()` → `disableStaleConfiguration` (`:194-199`).
- **`setMethod(.systemExtension)` while Routes is on:**
  - In one main-actor turn: save `{method: systemExtension, routesEnabled:false, enabled:false}`, then call `FlowEngineManager.shared.setEnabled(true)`. This saves `enabled:true`, forgets old failures (`:206-207`) and turns on.
  - Both writes happen before SwiftUI renders and inside one 300 ms debounce window, so no "off" state is shown and the inputs pass runs once.
  - Routes tears down on the same `$config` pass.
  - Turned off, it is a single save of `method` only.

### E.2 `AppRoutesState`

```swift
public enum AppRoutesState: Equatable, Sendable {
    case off, waitingForHelper, waitingForVPN, noNetwork, waitingForRoutes, noApps(NoAppsCause), active
    case paused(FlowEngineState.Paused)
    public enum NoAppsCause: String, Sendable { case emptyList, allOff, noDirectRule }
    public var code: String { get }        // "off","waitingForHelper","waitingForVPN","noNetwork",
                                           // "waitingForRoutes","noApps","active","paused"
    public var reasonCode: String? { get } // Paused raw value, or NoAppsCause raw value
    /// For the serving sites, which take a FlowEngineState (no new public cases there).
    var servingState: FlowEngineState { get }
    // off -> .off; waitingForHelper/noNetwork/waitingForRoutes -> .starting; waitingForVPN -> .active
    // (with the VPN down every app already goes direct; same as the extension's state(after:));
    // noApps -> .active; paused(x) -> .paused(x); active -> .active
}
```

`sync()` checks these in order, and the first match wins:
1. Not `wantsRoutes` → tear down, `off`.
2. Helper not ready, or `!supportsAppRoutes` → `waitingForHelper`.
3. Compile. Paused → `paused(.pause)`. Kill switch (`vpnKillSwitch != nil`) → tear down, `paused(.killSwitch)`. VPN Only → tear down, `paused(.vpnOnly)`.
4. VPN down → tear down, `waitingForVPN`.
5. `localGateway == nil` → tear down, `noNetwork`.
6. Suspended (after `routesCleared`, until `routesApplied`) → `waitingForRoutes`.
7. Local gateway differs from the held routes' gateway → tear down (guarded, old gateway), then continue.
8. 0 Direct matchers → drop all, `noApps(cause)`.
9. Drop the routes of rules that are no longer Direct; rebuild the guard and remove held addresses it now refuses.
10. `active`, start the timers.

**Why teardown on VPN down, gateway change and kill switch** (minimal's model, not user's "keep and expire"):
- With the VPN down there is nothing to route around.
- On reconnect, a held `/32` could collide with the VPN client's new server pin: its add would get EEXIST, and our later expiry would cut the VPN.
- A stale guard is never used.
- Connections that are still open relearn within 1 s, because their sockets still show the remote.

### E.3 Transition table

| # | Trigger | Created / removed | User sees | Way out |
|---|---|---|---|---|
| 1 | Upgrade from 6.6.2 | Nothing. Method = extension. Helper self-updates to 2.12.0. | As before. If blocked by Proxifier: a new **Use Routes Instead** button. | — |
| 2 | Off → on, method Routes | `routesEnabled=true`. While active: per-app `/32`s via the local router, ledger entries. | "Active. N servers routed around the VPN for M running apps." or a waiting line | Switch off (row 3) |
| 3 | On (Routes) → off | Guarded removal of every `app:` route; ledger cleared; timers stopped. No password. | "Off. Every app follows your routes, as before." | Switch on |
| 4 | On (extension) → method Routes | One save; extension `turnOff(.disable)` (no password, stays installed, R12 removed); engine starts. Listed apps' connections reset once. | Routes line + "The system extension is still installed but not used." + **Remove Extension** | Method back (row 5), Remove Extension, switch off |
| 5 | On (Routes) → method extension | Per-app routes removed; `setEnabled(true)` → `turnOn()`. With Proxifier the guard blocks (`FlowEngineManager.swift:441-470`). | Extension states; blocked shows Turn On Anyway + **Use Routes Instead** | Use Routes Instead (row 6), switch off |
| 6 | Extension blocked → **Use Routes Instead** | As row 4; nothing of the extension was installed (`.none`/`.disable`). | Routes active | Method back |
| 7 | Method changed while off | Config only | Picker and method line | — |
| 8 | VPN connects | Nothing until the apply commits; `routesApplied` → adopt/cleanup → learn | `waitingForVPN` → `waitingForRoutes` → `active` | — |
| 9 | VPN disconnects (any mode) | Every `app:` route removed (guarded); ledger kept for adoption only if VPN returns within `unownedCap` and the route is still there (it will not be, so in practice it is forgotten) | "Ready. Starts when the VPN connects." | — |
| 10 | VPN changes tunnel (`performReroute`, `:4824`) | Learned routes kept by the commit (`:3788`); guard rebuilt; newly refused addresses removed | Active | — |
| 11 | Local gateway changes, VPN up | Teardown via the old gateway (ESRCH = removed); relearned via the new one within 1 s | Active | — |
| 12 | Network lost (no router) | Teardown; kernel drops interface routes anyway | "Waiting for a network with a router." | — |
| 13 | Pause | `removeAllRoutes` (`:3238`) takes the `app:` entries → `routesCleared` (suspended) | Reused paused line | Resume → apply → `routesApplied` → relearn |
| 14 | Kill switch detected (NE `includeAllNetworks`) / cleared | Teardown / relearn | Reused kill-switch paused line | Turn the VPN's kill switch off |
| 15 | pf kill switch (undetected) | Direct-fail check removes each route after 20 s; 30 min backoff | "The direct path failed for N servers; they use the VPN again for 30 minutes." | Automatic; troubleshooting page |
| 16 | Mode → VPN Only / Custom / Bypass | `applyRoutingModeChange` (`:5435`) → `removeAllRoutes` + apply → cleared, then applied. VPN Only compiles `[]`. | `paused(vpnOnly)`, or active; Custom with no Direct rule → `noApps(noDirectRule)` | Mode back |
| 17 | Profile switch (`commitProfileChange`, `:7519-7540`) | As row 16, with the new profile's Apps list; log `Apps list N on` | Active, or `noApps(emptyList/allOff)` with "The Apps list belongs to the current network profile." | Switch profile, or edit Apps |
| 18 | Config import (`:887-965`) | Via `$config`: method and switch from the file; a 6.6.2 export → extension method | As imported | Picker / switch |
| 19 | App removed or turned off on the Apps list (or its Custom rule) | Its routes removed now (kernel kept if another source holds the address) | Row gone/off; counts drop | Re-add |
| 20 | Listed app opens a connection to a new server | Route within ≤ 1 s; that first connection goes through the VPN and may stall once if still open when its route is added (`viaVPN` count) | "Running · N servers around the VPN" | — |
| 21 | Listed app quits, crashes or relaunches | Nothing at once; routes go 10 min after last use with no ESTABLISHED peer, at most 60 min after the last listed use; a relaunch within that reuses them | Row "Not running" | Switch off for at once |
| 22 | VPN Bypass quits | `cleanupOnQuit` removes all; in-flight add caught by `pendingKernelAdds` | — | — |
| 23 | VPN Bypass crash, then relaunch | Kernel routes kept by the startup sweep (`ledgerDestinations`), then adopted; unwanted ones removed by launch cleanup | As configured | — |
| 24 | VPN Bypass crash, never relaunched | Routes stay until reboot (same as listed routes) | — | Relaunch or reboot |
| 25 | Helper restart or self-update | Kernel untouched; calls retried; `appRoutes.helperRestarted()` | Brief `waitingForHelper` only if the version is < 2.12.0 | Automatic |
| 26 | Helper < 2.12.0 and its update fails | Nothing installed | "Waiting for the helper to update. Until then, listed apps use the VPN." | Status > Update helper; switch to the extension |
| 27 | Remove All Routes button | `routesCleared` → suspended | "Waiting for your routes to be applied again (Refresh or reconnect)." | Refresh / reconnect |
| 28 | A listed domain resolves to a held address | Listed install: `installRoute` sees our host route via the same gateway → `alreadyCorrect`; both entries kept; the app entry's expiry leaves the kernel route (`stillNeeded`) | — | — |
| 29 | A Custom IP rule into a tunnel covers a held address | Guard rebuild → app entry dropped now; the listed install CHANGEs our route to the tunnel; guarded remove keeps it (gateway differs) | — | — |
| 30 | Proxifier starts or stops (Routes on) | Nothing: no coexistence guard, no safety net, no flow divert | Explanation note on proxies; `unaddressed` count if sockets show no address | — |
| 31 | Limit reached | Refused, `limit` counted | "Some servers were not routed: limit reached." | Fewer apps |
| 32 | Sleep / wake | Wake triggers gateway / VPN events → rows 9 / 11 | — | — |
| 33 | `vpnb engine.method` / `engine.on method=` | As rows 4 / 5 / 7 | — | — |
| 34 | Downgrade to 6.6.2 | See A.3 | Per-app off | Upgrade and pick Routes |
| 35 | Extension method, active, 0 Direct matchers | Nothing | New note: "On, but no app on the Apps list is turned on, so nothing skips the VPN." (Custom: "…no rule for an app uses the Direct route.") | Apps page |

---

## F. DNS fix and plain-domain findings

### F.1 Root cause (confirmed in the code)

- `physicalDNS` keeps en3's servers filtered by `isUsableUpstream`, then falls back to `fallback.filter(isUsableUpstream)` (`WildcardRoutes.swift:360-363`). `isUsableUpstream` drops `127.` (`:370-372`).
- The default fallback `["1.1.1.1","8.8.8.8"]` (`ConfigModel.swift:130,205`) would pass, so **this user's Fallback DNS holds no plain IPv4**. The skip text "no DNS server is known for en3" (`:340-343`) is therefore misleading.
- Simply allowing 127.0.0.54 would hang: the forwarder binds the socket to en3 (`WildcardForwarder.swift:443-447`, `IP_BOUND_IF` at `:513-521`), and the helper refuses loopback (`WildcardDNS.swift:1077-1082`).

### F.2 Fix (lane A)

1. **Planner** (`WildcardRoutes.swift`):

   ```swift
   struct PhysicalUpstream: Equatable { var servers: [String]; var local: Bool }
   /// 1. the interface's non-loopback IPv4 servers; 2. Fallback DNS plain IPv4;
   /// 3. last resort: the interface's own SCOPED default resolver (r.scoped, r.domain == nil,
   ///    r.interface == interface, port nil or 53) servers in 127/8, never isWildcardForwarder,
   ///    never MagicDNS -> local: true. Never the unscoped default resolver: a VPN client's DNS
   ///    proxy usually sits there.
   static func physicalUpstream(interface: String?, resolvers: [ScutilDNS.Resolver],
                                fallback: [String]) -> PhysicalUpstream
   ```

   - `physicalDNS` stays as a thin wrapper (`physicalUpstream(...).local ? [] : .servers`) for existing callers and tests.
   - `Environment` gains `physicalUpstream: PhysicalUpstream`, `localUpstreamSupported: Bool` and `localRefuseTeams: [String]`, filled in `WildcardEngine.environment` (`:233-262`).
   - Used in the `.physical` branch (`:337-344`) **and** for the Block branch's upstream for excluded names (`:302-304`), but only when every name an earlier rule claims under the suffix is claimed by a Direct (or Block) rule first (`Configured.excludedLeavePhysical`, computed from every claim under the suffix, before the excluded list is shortened). An exception an earlier rule sends into a tunnel or to a proxy is never asked of the resolver on this Mac through our forwarder: it stays unanswered, as before 6.7.0, and the block holds. A Direct wildcard in the same position is left out, as before 6.7.0 (its upstream is the only one it has, and it answers its excluded names through it), with the skip text below. **Never** for `.vpn` or `.pinned`. A name another resolver serves (`delegated`: a VPN's split DNS, Tailscale's MagicDNS) still goes to that resolver, whatever the wildcard; if that resolver is itself on loopback it sees the name, as it would without our resolver file.
   - When `local` holds and `localUpstreamSupported` holds → `WildcardSpec(..., upstream: servers.prefix(4), localUpstream: true, localRefuseTeams:)`.
   - Users whose wildcards work today keep the same upstream.
2. **Spec validation** (`WildcardDNS.swift:1098-1117`): a `127.` upstream is accepted **only** when `local == "1"`, **every** upstream is in 127/8 and not `127.0.0.0`, and the spec is not `intoTunnel` (a Block spec with an upstream for its excluded names may carry it). Without `local`, today's refusal stays.
3. **Skip texts** (English log, `WildcardEngine.swift:184-189`):
   - helper too old: `"en3's only DNS server is on this Mac (127.0.0.54); the helper needs an update to ask it"`
   - an excluded name leaves the physical network: `"en3's only DNS server is on this Mac, and a name under it that an earlier rule sends into a tunnel or to a proxy would be asked there"`
   - nothing at all: `"no DNS server is known for en3, and Fallback DNS has no IPv4 server (DoH and DoT entries can't serve wildcards)"`
   - (dropped with the owner check, L8: `!local-vpn:` "belongs to a VPN app" and `!local-none:` "nothing answers")
   - once per change, info: `"Wildcards around the VPN ask the DNS server on this Mac (127.0.0.54): en3 has no other and Fallback DNS has no IPv4 server"`
4. **`WildcardEngine.sync`** (`:205-216`) parses `"!local-…:"` entries from `result.unserved` separately from foreign-file suffixes.
5. **Leak properties:**
   - No query goes to the VPN provider's resolver, unless the user's own local resolver forwards there, or the loopback resolver is the VPN provider's own: its owner is not checked (L8), so a VPN product's process listening there is asked directly and sees those names (R15).
   - A wildcard's exception goes to the resolver on this Mac only when its earlier rule is Direct or Block. A Block claim counts even when its own wildcard is not served (a narrower Block wildcard left out of the plan, with more than 64 names under it going to earlier rules, still claims its suffix), so a served parent asks the resolver on this Mac for a name under it, as the system would without our resolver file. A claim that can never win, because an earlier rule's suffix covers it whole, sends nothing another way and counts as that earlier rule's. One that rule sends into a tunnel or to a proxy gets no answer from a Block wildcard, and a Direct wildcard over it is left out, both as before 6.7.0. With a plain physical resolver it is answered there, the trade-off documented since wildcards shipped. A name a domain-specific resolver serves (`delegated`) goes to that resolver in every case, as without our resolver file.
   - DNSCrypt's own upstream traffic stays encrypted inside utun10.
   - Learned routes still go via 192.168.1.254 and pass `WildcardSafetyGuard`.
   - Trade-off, documented: CDN answers are chosen from the DNSCrypt server's location.
   - Not changed: the extension's `NameLookup` on the physical interface (`Sources/VPNBypassProxy/NameLookup.swift:41-42`), per #300's fail-closed decision. Routes needs no lookups.

### F.3 Why a plain Bypass domain "did not work"

| Cause | Evidence | Change |
|---|---|---|
| 1. Streams on CDN names under wildcards that were all skipped | Same pass as "Applied 1 unique routes"; skip at `WildcardRoutes.swift:340-343` | **Code: F.2** |
| 2. `/etc/hosts` pins off, so the app gets another address than the one routed (VPN-pushed DNS, browser DoH, round robin) | `DNSResolver.swift:100-143` asks 127.0.0.54; pins only with `manageHostsFile` | **Small code:** `why` adds "/etc/hosts pins are off: apps may get another address than the one routed" (`SiteRoute.swift`). Diagnostics line (already has pins). Troubleshooting. |
| 3. IPv6: no AAAA is routed or suppressed for plain domains | `DNSResolver.swift:155`, `how-it-works.md:88` | **Small code:** a diagnostics line `IPv6 default route: <iface or none>`; `why` notes it when the route exists. Docs: pins force IPv4. |
| 4. Proxifier sends the app to a proxy server, or resolves through the proxy | `coexistence.md:168-174` | Docs only; Routes shows `unaddressed` and `viaVPN` |
| 5. Kill switch not built on the NE (pf) | `VPNKillSwitch.swift:4-7` | Routes' direct-fail check; diagnostics; docs |
| (c) "active … 0 app rule(s)" | `FlowEngineManager.swift:871` counts compiled matchers; the list had no enabled entry at push time; possibly a profile switch (`NetworkProfiles.swift:180`) | The `noApps` states, the extension's note (E-35), the `:871` log suffix, `appRules` on the wire, diagnostics Apps and profile lines, the profile-switch log. The behaviour stays: `BypassAppsTests.swift:179-190` makes it deliberate. |

**Log at `FlowEngineManager.swift:871` (lane B).**
- With 0 Direct matchers, the level becomes warning, and the line ends with ` — no app on the Apps list is turned on` (Bypass) or ` — no rule for an app uses the Direct route` (Custom).
- Text changes only.

---

## G. UI, CLI, diagnostics

### G.1 General > Per-app routing (`PerAppRoutingGroup.swift:103-199`, lane C)

```
Use per-app routing                                     [ on/off ]
  <state line>
Method                          [ System extension | Routes ]
  <method detail line>
  notes / buttons for the chosen method
```

- **Toggle:** bound to `PerAppSwitch.isOn` / `setOn`. Disabled only when `method == .systemExtension && !switchEnabled(engine.state)` (`:120`). Routes needs neither macOS 15 nor the entitlement.
- **Method:** segmented picker, `.accessibilityLabel("Per-app routing method")`, always enabled. When the extension is unavailable its item reads "System extension (needs macOS 15)", and the config is never changed silently.
- **Detail lines:**
  - System extension: *"Moves each connection of a listed app as it opens. Needs your approval in System Settings, and waits while another transparent proxy such as Proxifier runs."*
  - Routes: *"Adds a route around the VPN for each server a listed app connects to. Needs no extension or approval, and works beside Proxifier."*
- **Routes explanation** (replaces `explanation()`, `approvals()`, the safety-net notes and `updateNote()` under Routes):
  > *"VPN Bypass watches the connections of the apps on your Apps list and sends the servers they reach around the VPN. Good to know: the first connection to a new server goes through the VPN, and if it is still open when its route is added it may stall until the app reconnects. Any other app that reaches those same servers also skips the VPN. IPv6 connections keep their normal route. Apps run by another user or by the system are not seen. Connections that another proxy app sends to a proxy server keep that path; set the app to Direct there. A route goes about 10 minutes after the apps stop using it (up to an hour while another app keeps a connection to that server open), and at once when you turn this off."*
- **Routes off note:** *"Turning it off removes these routes at once. A connection that is still open to one of these servers may stall until the app reconnects."*
- **Routes pause note:** *"Pause takes these routes out too."*
- **State lines** (`AppRoutesState.line(in:)`, new file `AppRoutesWords.swift`):

| State | Line |
|---|---|
| off | reuse *"Off. Every app follows your routes, as before."* |
| waitingForHelper | *"Waiting for the helper to update. Until then, listed apps use the VPN."* |
| waitingForVPN | *"Ready. Starts when the VPN connects."* |
| noNetwork | *"Waiting for a network with a router."* |
| waitingForRoutes | *"Waiting for your routes to be applied again (Refresh or reconnect)."* |
| paused(x) | reuse the three existing paused lines |
| noApps(emptyList/allOff) | *"On, but no app on the Apps list is turned on, so nothing skips the VPN."* + *"The Apps list belongs to the current network profile."* when a profile is active |
| noApps(noDirectRule) | *"On, but no rule for an app uses the Direct route."* |
| active, apps running | *"Active. \(n) servers routed around the VPN for \(m) running apps."* |
| active, none running | *"Active. None of the listed apps is running."* |

  Suffixes, when they apply:
  - *" \(k) connections are still in the VPN (opened before their route)."*
  - *" \(i) IPv6 connections keep their normal route."*
  - *" \(u) connections show no address (another proxy may carry them)."*
  - *" The direct path failed for \(f) servers; they use the VPN again for 30 minutes."*
  - *" Some servers were not routed: limit reached."*
- **Extension active with 0 Direct matchers:** `PerAppRouting.stateLine` gains `appRules: Int` and shows the `noApps` line instead of "active".
- **Blocked by another proxy** (`:157-171`): adds a **Use Routes Instead** button → `PerAppSwitch.shared.setMethod(.routes)`, with *"Routes works beside \(names): it moves the connections that proxy makes directly, not the ones it sends to a proxy server."*
- **Remove Extension:** `showsRemoveButton(enabled:state:mayBeInstalled:removal:)` (`:61-64`) is **unchanged**. It is passed `config.flowEngine.enabled`, which is false under Routes, so it shows whenever the extension may be installed and the state allows it. Under Routes it adds *"The system extension is still installed but not used."*

### G.2 Apps page, Status, menu, Rules, `why` (lane C)

- **Serving sites** pass `PerAppSwitch.shared.servingState` instead of `FlowEngineManager.shared.state`; the `serving` functions themselves are unchanged:
  - `AppsPage.swift:90,94,148`
  - `StatusTab.swift:601,604`
  - `MenuBarViews.swift:1834-1847,2176-2182`
  - `RulesTab.swift:847,985-988`
  - `ClassicControl.swift:298-306`
  - `ControlSurface.swift:105,112-113`
  - `SiteRoute.swift:705`
  - `AboutPage.swift:253`
- **Apps row detail under Routes:**
  - *"Running · \(n) servers around the VPN"*
  - *"Not running"*
  - *"Routes can't read its connections (it may run as another user)"*
  - suffix *" · also uses IPv6, which keeps its normal route"*
- **Apps notice** adds the shared-destination caveat once.
- **Status per-app row:** *"Per-app routing (Routes): 14 servers for 2 apps"* / *"Per-app routing (System extension): <state>"*.
- **Status route list:** an `app:<uuid>` source shows as the app's name + " (app)".
- **`RuleServedBy`:** keeps `.perAppEngine` for both methods, with the doc comment changed to "per-app routing, by the chosen method". A new case would be safe (`RuleServedBy.lenient`, `CommandRouter.swift:263`; `ClassicControl.swift:95`), but it is not needed.

### G.3 CLI (lane C)

| Verb | Mutating | Behaviour |
|---|---|---|
| `engine.status` | no | Line 1: `per-app routing: active  method: routes  switch: on  app rules: 2`. Line 2: `  routes: 14 addresses for 2 running apps; via VPN 2; ipv6 5; no address 0; unreadable 0; refused notPublic 3, routedOtherwise 1`. Line 3: `  routes are per address: any app that reaches these addresses skips the VPN too`. Plus `  no app to route: <cause>` when `appRules == 0` (both methods). |
| `engine.method method=routes\|extension` (alias `systemExtension`) | yes | `setMethod`; replies `ControlResult.engine`; otherwise `invalid_args` |
| `engine.on [method=…] [anyway=yes]` | yes | Method-aware. `anyway=yes` under Routes → `invalid_args` "anyway applies to the system extension method". The `unavailable` refusal applies only to the extension. |
| `engine.off` | yes | Routes: "per-app routing (routes) is off; its routes were removed (an address a listed or wildcard entry also uses keeps its route for that entry)" |
| `engine.remove` | yes | Unchanged; allowed under either method |
| `engine.routes` (new) | **no** (added to `CommandRouter.isMutating`'s read-only list, `:321-327`) | One line per route: `151.101.1.1  IINA (com.colliderli.iina)  via 192.168.1.254  last seen 2 s ago  goes in ≤10 min` |
| `app.list` | no | `ControlApp` gains `running: Bool?`, `routedAddresses: Int?` |

- **`FlowEngineStatus`** (`FlowEngineState.swift:230-265`) gains optional fields, left out when nil:

  ```swift
  public var method: String? = nil            // "systemExtension" | "routes"
  public var appRules: Int? = nil             // compiled Direct matchers
  public var extensionInstalled: Bool? = nil
  public var routes: AppRoutesStatus? = nil
  public init(routes: AppRoutesStatus, enabled: Bool, appRules: Int, extensionInstalled: Bool)
  ```

  - `enabled` = `PerAppSwitch.isOn`.
  - Under Routes, top-level `state` and `reason` are `AppRoutesState.code` / `reasonCode`; an older `vpnb` prints them as strings.
- **`VPNBCLI.swift:229`:** `engine.enabled || engine.state != "unavailable" || engine.method == "routes"`.
- **Usage text:** `Sources/vpnb/main.swift:92-107`.

### G.4 Diagnostics (`AboutPage.swift:56-258`, lane C, consuming lane A's `DNSDiagnostics`)

```
Lists: …, apps 2 listed, 2 on
Per-app routing: active; method routes; switch on; app rules 2; extension installed no; …existing parts…
Routes method: 14 addresses for 2 running apps; via VPN 2; IPv6 5; no address 0; unreadable 0; direct failed 0; refused notPublic 3, routedOtherwise 1, limit 0; last learned 12 s ago; helper 2.12.0
Network: physical en3; DNS on en3: on this Mac (loopback, scoped); fallback DNS: 0 plain IPv4, 1 DoH/DoT; /etc/hosts pins off; IPv6 default route: none; kill switch none
Wildcards: 5 configured, 5 served (local DNS server), 0 skipped {}
Profiles: 2, one in use (the Apps list belongs to each profile)
```

- Counts only: no addresses, names or profile names.
- **`names(in:)`** (`:204-213`) also redacts every `bypassApps` pattern and name, every profile name, and each profile's lists. Without that, a dotless name such as "vlc" leaks in log lines.

---

## H. Tests to add

**Lane 0 (contract), `ConfigCodableTests`, `ConfigCompatTests`, new `PerAppMethodConfigTests`:**
- `{}` → `.systemExtension`, both off.
- 6.6.2 fixture `{"flowEngine":{"enabled":true}}` → extension on.
- Round trip of `method` and `routesEnabled`.
- Unknown `"method":"warp"` loads and does not latch `isConfigLoadFailed`.
- `enabled:true, method:routes` → `enabled == false`.
- `routesEnabled:true, method:systemExtension` → `routesEnabled == false`.
- Downgrade shape: the encoded Routes-on config has `flowEngine.enabled == false`.
- `switched` / `with(method:)` keep the switch position.

**Lane A (helper and DNS):**
- `HelperAppRoutesTests` (new):
  - `appRouteInstallStep`: nil → add; ours host, same gateway → alreadyInPlace; another program's host → refuse; ours, other gateway → refuse; our block → refuse; a clone is invisible through `installIndex`.
  - `appRouteMayGo`: ours host same gateway → true; not ours, other gateway, block, network route → false.
  - `MethodSince`: 2.11.1 does not support `appRoutes` / `localUpstream`; 2.12.0 does.
- `WildcardTests`:
  - rework `:573` (`testAWildcardWithNoDNSServerOrRouteIsSkippedAndSaysWhy`);
  - en3 scoped `[127.0.0.54]` + fallback `[]` or DoH → local spec;
  - + fallback `1.1.1.1` → fallback, not local;
  - unscoped-only loopback → skipped with the precise text;
  - `isWildcardForwarder` and MagicDNS never local;
  - old helper → "needs an update" text;
  - Block branch uses the local upstream;
  - `!local-vpn:` / `!local-none:` unserved parsing.
- `WildcardSpecLocalTests`:
  - local round trip incl. `localRefuseTeams`;
  - local mixing loopback and public → nil;
  - local + bare block (no upstream) → nil; local + intoTunnel → nil; a block with an upstream for its excluded names may be local;
  - non-local `127.x` → nil; `127.0.0.0` → nil.
- `WildcardDelegationTests` stay green. `HelperVersionDriftTests` passes at 2.12.0. `scripts/check-helper-version.py` passes.
- Forwarder loop cap and owner check: covered by a pure `LocalUpstreamGate.admit(name:type:inFlight:)` and `LocalUpstreamGate.verdict(team:refuse:)` in `WildcardDNS.swift`, tested from the app target. `Helper/` is not in the SPM test targets (`Package.swift:57-64`).
- `DNSDiagnosticsTests`: the line texts carry no address the redaction regex would miss.

**Lane B (engine):**
- `AppSocketSweepTests`, over synthetic `socket_fdinfo`:
  - TCP states (2–5 learned, 6–9 in use, LISTEN, TIME_WAIT and CLOSED dropped; CLOSED carried by another proxy read as SYN_SENT or ESTABLISHED, M1);
  - connected UDP kept; unconnected UDP dropped;
  - v4-mapped → IPv4; native IPv6 counted;
  - faddr 0 → unaddressed; ports 53 and 853 skipped;
  - laddr on the physical interface → direct, otherwise viaVPN.
  - Live smoke test gated by `VPNB_LIVE_NETWORK`: own-process connect to a `TestPorts` listener is seen; it prints the median process scan and the median socket walk of 20 same-user pids (S5).
- `AppMatcherFirstMatchTests` (VPNBypassPolicyTests): the extracted function equals the old cases (dot-child, exact, dotless basename, first-match order); `FlowDecider` tests stay green.
- `AppRoutesEngineTests`, with seams `scan`, `sockets`, `identity`, `openPeers`, `kernelTable`, `now` and a fake `AppRoutesHelper`:
  - each guard refusal (private, 198.18/15, gateway, every scutil DNS, fallback IPv4, VPN Only CIDR, Custom tunnel CIDR, non-local-gateway `activeRoutes` destination);
  - `alreadyRouted`; limiter; total cap;
  - `vpnDefault` before Direct → no route; protected/declined team → no route; other-uid process → unreadable;
  - expiry: idle 10 min + no peer → removed; with a peer → kept until the 60 min unowned cap; netstat failure → kept;
  - direct-fail → removed and backoff;
  - teardown on VPN down, gateway change, kill switch, VPN Only, switch off, method change;
  - per-rule drop on removal, shared address kept in the kernel;
  - epoch change mid-add → strays removed; `pendingKernelAdds` in and out;
  - suspended after `routesCleared` → `waitingForRoutes`;
  - adoption only via the current gateway; launch cleanup when not wanted;
  - old helper → `waitingForHelper` and **no** add call;
  - every `AppRoutesState` order case and its `servingState`.
- `AppRoutesRouteManagerTests` (new): `listedRoutes`, the commit at `:3788`, the orphan set at `:3715`, `blockListedAddresses` (`:1444`), `reconcileMissingRoutes` (`:6163`) and `updateHostsFile` (`:6779`) leave `app:` routes alone; startup-sweep `desired` includes the ledger; `isAppRoute("app:x") == false`.
- `PerAppSwitchTests`:
  - extension on → routes: one save `{false, routes, true}`, never `setEnabled(false)`, `FlowEngineManager` reaches `.off` with `.disable`;
  - routes on → extension: `setEnabled(true)` called, failures cleared;
  - `setOn(false)` under Routes saves off (fact-check A regression);
  - `saveEnabled` never writes `enabled:true` under Routes.
- `AppRuleCountLogTests`: the `:871` text in Bypass and Custom with 0 Direct matchers.

**Lane C (surfaces):**
- `FlowEngineManagerTests` (ControlSurface part):
  - `engine.method` valid and invalid; `engine.on anyway=yes` under Routes → `invalid_args`;
  - `engine.routes` is read-only;
  - `textLines` with method, app rules, routes and the no-app note;
  - a status JSON with the new fields decodes in a decoder without them.
- `CommandRouterTests`: `isMutating("engine.routes") == false`.
- `PerAppSurfacesTests` (new):
  - `AppsPage.rows` / `notice` for each Routes state;
  - `StatusTab` `appsServed` under Routes;
  - `showsRemoveButton` under Routes;
  - `stateLine` with `appRules == 0`;
  - `BypassAppServing`/`ProcessRule.serving` with Routes while the extension is `unavailable` → served.
- `GeneralAboutPageTests:297-312`: the picker's accessibility label, Use Routes Instead, the Routes notes; diagnostics lines; redaction of "vlc" and a profile name.
- `LocalizationCoverageTests`: "Method", "System extension", "Routes", "Use Routes Instead", "Per-app routing method" in all 19 translations. `scripts/check-localizations.py` passes.

---

## I. Docs to change

**Lane C:**
- `README.md:42-43`.
- `docs/index.md:93,118,125`.
- `docs/how-it-works.md`:
  - `:107`;
  - `:127` ("routes cannot tell apps apart" → "the Routes method learns per app and routes per destination");
  - `:147-173`: Per-app routing with two methods, a comparison table, and the limits (first connection, shared addresses, IPv6, other users, no matching by parent process or helper, proxies).
- `docs/usage.md`: `:57` (Apps rows), `:65`, `:115` (Method), `:149-165` (`engine.method`, `engine.on method=`, `engine.routes`).
- `docs/routing.md:25`.
- `docs/getting-started.md:61`.
- `docs/coexistence.md`:
  - `:24-27`;
  - `:101-191`: a Proxifier "Use Routes instead" section, Direct vs proxy rule, "resolve through proxy" (fake IPs refused), the `unaddressed` count, loopback DNS now served for wildcards;
  - keep the extension's fail-closed `NameLookup` note.
- `ROADMAP.md:13-15,86,93`.
- Design notes:
  - `docs/design/NETWORK-EXTENSION-DESIGN.md` §2/§5/R2: a pointer to the second method;
  - `docs/MULTI-ROUTE-DESIGN.md:155-158`;
  - `docs/design/APP-REWORK-PROPOSALS.md:284-288`;
  - new `docs/design/PER-APP-ROUTES-METHOD.md` with this document. `design/` is excluded from the build.
- `CLAUDE.md`, learned pattern: "Learned routes are `*.suffix` (wildcards) or `app:<uuid>` (Routes method); apply paths use `RouteManager.isLearnedRoute`; per-app installs go only through the guarded `addAppRoutes`/`removeAppRoutes` (never `addRoutesBatch`)."

**Lane A:**
- `docs/troubleshooting.md:63-115`, with new entries:
  - "Wildcard not routed: no DNS server is known for en3" (local server now used; DoH/DoT fallback can't serve wildcards; the helper-update text);
  - "A Bypass domain is routed but the site still uses the VPN" (checklist: CDN wildcards, `vpnb why`, pins, IPv6, Proxifier proxy rule, kill switch);
  - "Per-app routing says no app is turned on" (Apps list, profiles);
  - "An app listed with Routes still uses the VPN" (first connection / via VPN, `engine.routes`, IPv6, no address, other user, direct path failed).
- New `docs/release-notes/6.7.0.md`. "Before you upgrade": the helper updates itself to 2.12.0; the default method keeps today's behaviour; a downgrade to 6.6.2 turns per-app routing off and asks for the password to reinstall helper 2.11.1. Then the Routes limits.

Not touched: `docs/CHANGELOG.md` (frozen). No new site page, so no nav change. `python -m zensical build --clean --strict` and `site-check.py` must pass. Follow-up outside this release: vpn-bypass-mcp gets `engine.*` and `app.*` tools.

---

## J. Implementation lanes

### Lane 0: contract commit (coordinator, about 300 lines, no behaviour change; merged to `feat/297-base` before the lanes fork)

1. `ConfigModel.swift`: `PerAppMethod`, the fields, the decoder lines and invariant, `isOn`, `wantsRoutes`, `switched`, `with(method:)`, and the lane-0 config tests.
2. `HelperProtocol.swift`: the two XPC methods (D.1), `helperVersion = "2.12.0"` and its comment. `Helper/Info.plist`: 2.12.0 / 24. `Helper/HelperTool.swift`: stub bodies replying `([], [:])` / `([], ips)`. Every lane's CI then passes `check-helper-version.py`.
3. `Sources/VPNBypassCore/PerAppContract.swift` (new):

   ```swift
   public enum AppRoutesState { …E.2… }
   public struct AppRoutesRuleCount: Codable, Equatable, Sendable {
       public var ruleId: String; public var running: Bool; public var addresses: Int
       public var ipv6: Int?; public var unaddressed: Int?; public var viaVPN: Int?; public var unreadable: Bool?
   }
   public struct AppRoutesStatus: Codable, Equatable, Sendable {
       public var state: String; public var reason: String?
       public var addresses: Int; public var runningApps: Int
       public var rules: [AppRoutesRuleCount]?; public var refused: [String: Int]?
       public var ipv6: Int?; public var unaddressed: Int?; public var viaVPN: Int?
       public var unreadable: Int?; public var directFailed: Int?; public var lastLearnedAt: Date?
   }
   public struct AppRouteEntry: Codable, Equatable, Sendable {      // engine.routes
       public var address: String; public var ruleId: String; public var gateway: String
       public var firstSeen: Date; public var lastSeen: Date; public var expiresAt: Date?
   }
   enum AppRouteSource { static let prefix = "app:"; static func source(for ruleID: String) -> String
                         static func isAppRoute(_ s: String) -> Bool; static func ruleID(of s: String) -> String? }
   @MainActor final class PerAppSwitch: ObservableObject {       // bodies stubbed; lane B fills
       static let shared = PerAppSwitch()
       var method: PerAppMethod { get }
       var isOn: Bool { get }
       var routesState: AppRoutesState { get }
       var servingState: FlowEngineState { get }       // extension: FlowEngineManager.shared.state
       var appRules: Int { get }
       var noAppsCause: AppRoutesState.NoAppsCause? { get }
       func setOn(_ on: Bool)
       func setMethod(_ m: PerAppMethod)
       func status() -> FlowEngineStatus
       func routesStatus() -> AppRoutesStatus?
       func learnedRoutes() -> [AppRouteEntry]
       func routedCount(ruleID: String) -> Int
   }
   ```

4. `Sources/VPNBypassCore/AppRoutesHelperContract.swift` (new):

   ```swift
   struct AppRoutesInstallReply: Equatable { var installed: [String]; var refused: [String: String] }
   struct AppRoutesRemoveReply: Equatable { var removed: [String]; var kept: [String] }
   @MainActor protocol AppRoutesHelper: AnyObject {
       var supportsAppRoutes: Bool { get }
       var isReadyForAppRoutes: Bool { get }          // helperState.isReady
       func addAppRoutes(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard) async -> AppRoutesInstallReply?
       func removeAppRoutes(_ ips: [String], gateway: String) async -> AppRoutesRemoveReply?
   }
   extension HelperManager: AppRoutesHelper { /* stubs: false / nil; lane A replaces in HelperManager.swift */ }
   ```

5. `Sources/VPNBypassCore/AppRoutesEngine.swift` (new): a stub engine with the final signatures (lane B fills it):

   ```swift
   @MainActor final class AppRoutesEngine: ObservableObject {
       @Published private(set) var state: AppRoutesState = .off
       @Published private(set) var status: AppRoutesStatus
       init(manager: RouteManager, ledgerURL: URL, helper: AppRoutesHelper)
       func start(observing rm: RouteManager)
       func requestSync()
       func routesApplied()
       func routesCleared() async
       func helperRestarted()
       func ledgerDestinations(config: Config) -> [String]
       func entries() -> [AppRouteEntry]
       func routedCount(ruleID: String) -> Int
   }
   ```

6. `RouteManager.swift`: only `appRoutesLedgerURL` (`:445`, `:534`) and `lazy var appRoutes` (`:457`).
7. `FlowEngineState.swift`: the four optional `FlowEngineStatus` fields and `init(routes:enabled:appRules:extensionInstalled:)`.
8. `Sources/VPNBypassCore/DNSDiagnostics.swift` (new, stub):

   ```swift
   struct WildcardDNSFacts: Equatable { var configured: Int; var served: Int; var skipped: [String: String]; var usesLocalServer: Bool }
   enum DNSDiagnostics {
       static func lines(config: Config, resolvers: [ScutilDNS.Resolver], physicalInterface: String?,
                         wildcards: WildcardDNSFacts, ipv6DefaultInterface: String?) -> [String]   // stub []
       static func ipv6DefaultInterface() async -> String?                                         // stub nil
   }
   extension WildcardEngine { var dnsFacts: WildcardDNSFacts { get } }                            // stub
   ```

### Lane A: helper and DNS

- **Owns:**
  - `Helper/HelperTool.swift`, `Helper/WildcardForwarder.swift`
  - `Sources/VPNBypassCore/RouteKernel.swift` (`appRouteInstallStep`, `appRouteMayGo`)
  - `WildcardDNS.swift` (`WildcardSpec.localUpstream`, `localRefuseTeams`, validation, `LocalUpstreamGate`)
  - `WildcardRoutes.swift` (`physicalUpstream`, planner, texts)
  - `WildcardEngine.swift` (`environment`, unserved parsing, `dnsFacts`)
  - `HelperManager.swift` (MethodSince, `supports*`, XPC wrappers and the `AppRoutesHelper` conformance, `appRoutes.helperRestarted()` at `:111`)
  - `AppRoutesHelperContract.swift` (removes the stub extension)
  - `DNSDiagnostics.swift`
  - `docs/troubleshooting.md`, `docs/release-notes/6.7.0.md`
  - tests: `WildcardTests`, `WildcardDelegationTests`, new `HelperAppRoutesTests`, `WildcardSpecLocalTests`, `DNSDiagnosticsTests`
- **Must not touch:** `RouteManager.swift`, the UI, `.strings` (its texts are English log lines).
- **Provides:** `HelperManager: AppRoutesHelper`; `HelperManager.supportsLocalUpstream`; `WildcardEngine.dnsFacts`; `DNSDiagnostics.lines`.

### Lane B: Routes engine and integration

- **Owns:**
  - `AppRoutesEngine.swift` (fills it), new `AppSocketSweep.swift`, `AppProcessIdentities.swift`, `AppRoutesGuard.swift` (`static func safetyGuard(config:localGateway:vpnGateway:detectedDNS:resolvers:activeRoutes:) -> WildcardSafetyGuard`)
  - `PerAppContract.swift` (fills `PerAppSwitch`)
  - `RouteManager.swift` (every C.6 site + `addAppRoutesTracked`)
  - `FlowEngineWiring.swift` (`saveEnabled` gate)
  - `FlowEngineManager.swift` (`:871` text only)
  - `Sources/VPNBypassPolicy/FlowDecider.swift` (`AppMatcher.firstMatch`)
  - `VPNBypassApp.swift` (`:142`, `:158` start)
  - `ConfigModel.swift` after lane 0
  - tests: `AppSocketSweepTests`, `AppMatcherFirstMatchTests`, `AppRoutesEngineTests`, `AppRoutesRouteManagerTests`, `PerAppSwitchTests`, `AppRuleCountLogTests`, `ConfigCodableTests`, `ConfigCompatTests`, `PerAppMethodConfigTests`
- **Adds no `String(localized:)`.** It exposes codes and counts only.
- **Consumes:** `AppRoutesHelper` (a fake in tests), `HelperManager.shared` at runtime.

### Lane C: surfaces, strings, docs

- **Owns:**
  - `PerAppRoutingGroup.swift`, `GeneralPage.swift`, `AppsPage.swift`, `StatusTab.swift`, `MenuBarViews.swift`, `RulesTab.swift`
  - `BypassApps.swift` and `ProcessRule.swift` (call sites and doc comment only)
  - `SiteRoute.swift` (`app:` source wording, pins-off and IPv6 notes)
  - `ControlSurface.swift`, `ClassicControl.swift`, `CommandRouter.swift`, `VPNBCLI.swift`, `Sources/vpnb/main.swift`
  - `FlowEngineState.swift` (`textLines` only)
  - `NetworkProfiles.swift` (the Apps-count log at `:180`)
  - `AboutPage.swift`
  - new `AppRoutesWords.swift` (`AppRoutesState.line(in:)`, method lines, notes)
  - all 20 `Resources/*.lproj/Localizable.strings`
  - every doc in I except lane A's two
  - tests: `GeneralAboutPageTests`, `LocalizationCoverageTests`, `FlowEngineManagerTests` (ControlSurface part), `CommandRouterTests`, new `PerAppSurfacesTests`
- **Consumes only:** `PerAppSwitch`, `AppRoutesState`, `AppRoutesStatus`, `AppRouteEntry`, the `FlowEngineStatus` fields, `DNSDiagnostics`, `WildcardEngine.dnsFacts`.

### Merge plan

1. `gh variable set AUTO_RELEASE --body false --repo GeiserX/VPN-Bypass` before the first merge.
2. Merge in this order: lane 0 → A → B → C.
   - After lane 0 the files are disjoint.
   - `FlowEngineState.swift` is edited by lane 0 (fields) and lane C (`textLines`) at different lines.
   - `ConfigModel.swift`, `RouteManager.swift` and `AppRoutesEngine.swift` belong to lane 0 first, then lane B.
3. Each lane runs `swift test`. Lane A also runs `scripts/check-helper-version.py`; lane C runs `scripts/check-localizations.py`; lanes A and C run `zensical --strict`.
4. After lane C: `gh variable set AUTO_RELEASE --body true`, then `gh workflow run auto-tag.yml -f bump=auto`. A `feat:` gives 6.7.0.
5. Spikes S1–S4 run before lane B merges; S6–S7 before lane A merges.

---

## K. Risks, live checks, what is ruled out

### K.1 Flaws the judges found, and how this design fixes them

| Flaw | Where checked | Resolution |
|---|---|---|
| Per-app adds through `addRoutesBatch` CHANGE another program's host route; the VPN-gateway check protects nothing under def1 | `HelperTool.swift:132-174`, `:305-344`; `RouteManager.swift:6253-6262`, `:6587-6597` | Guarded `addAppRoutes` with an in-helper step on `routeQueue`; EEXIST refuses; no fallback for older helpers |
| An app-side ownership check over the raw table sees clones | `RouteKernel.swift:282-309`; `HelperTool.swift:284-287` | The check is in the helper, over `installIndex` (clones dropped) |
| Unguarded delete on expiry | `HelperTool.swift:348-364` | `removeAppRoutes` checks ours + host + not a block + gateway; `removeAllRoutes`, quit and the startup sweep also send `app:` routes there (K-R7) |
| No hard cap on expiry | `WildcardLedger.expired` | `unownedCap` of 60 min |
| `reconcileMissingRoutes` re-adds through the unguarded path | `:6156-6212` (only absent addresses, `:6141-6146`) | `app:` routes excluded |
| Robust: `removeRoute` semantics changed, a lease that could not be stopped, PROTO2 bet, 700 lines of root code, SERVFAIL-on-duplicate | — | None adopted; loop cap of 4 instead |
| Robust: excludedHost "released" strands a bypass to DNS | — | Removed now (C.3) |
| Wrong claim that a new `RuleServedBy` case breaks old vpnb | `CommandRouter.swift:263`, `ClassicControl.swift:95` | Corrected; `.perAppEngine` kept anyway because it is not needed |
| Bundle-member matching diverges from the extension | `FlowDecider.swift:297-310` | Dropped |
| `setMethod(.systemExtension)` shows "off" briefly | `FlowEngineManager.swift:204-232` | Both writes in one main-actor turn |

### K.2 Risks kept

- **R1. The first connection is in the tunnel.** When the routing table changes, macOS re-looks-up the route of an open connection while keeping its old source address, so an established utun-sourced flow may stall until the app reconnects, and reconnects go direct. Shown as `viaVPN`. To verify live (S3).
- **R2. Shared CDN addresses take other apps around the VPN.** Bounded by public-only, the excluded hosts and ranges, `alreadyRouted`, 10 min idle / 60 min unowned, the limiter and the cap. Said in the UI, CLI and docs.
- **R3. Proxifier.**
  - **Proxy** rules: the routes do nothing for the listed apps and still bypass the shared address for others.
  - **Fake IPs** (198.18/15, 240/4) are refused (`WildcardDNS.swift:617-621`).
  - Proxifier's own re-dial must follow the unscoped table.
  - To verify live (S2).
- **R4. Access to hardened-runtime apps** (IINA, VLC): unprivileged fd reads are not measured. If they are refused, the counts show `unreadable` and the row says so (S1).
- **R5. IPv6** is not routed (`RouteKernel.swift:374-380`); it is counted and shown.
- **R6. pf kill switch:** handled by the direct-fail check plus docs. A kill switch built on the NE is handled by the state machine.
- **R7. `removeAllRoutes`, quit and the startup sweep.** Changed at integration review: `removeAllRoutes` leaves `app:` entries out of its generic batch and calls `AppRoutesEngine.releaseForRemoveAll()` (guarded delete; a failure keeps its entry for the retry). The startup sweep leaves every ledger address to the engine's launch cleanup. A `/32` the ledger never recorded still goes by the generic PROTO1 orphan sweep, as before; since every add's row is saved before the add (R10), a per-app route is not one of them.
- **R8. RTM_CHANGE keeps flags** (`RouteKernel.swift:296-299`). A VPN client that CHANGEs our `/32` into its pin keeps PROTO1. Our guarded remove still deletes it only if the gateway equals ours, in which case traffic was going there anyway. Pre-existing class.
- **R9. Same-gateway sharing with listed routes.** Indistinguishable in the kernel; handled by `stillNeeded` on the app side. Only a committed entry counts as an owner: a listed add still waiting for the helper (`pendingKernelAdds`) may fail without taking the route over, so the per-app entry, its ledger row and any pending removal stay, and are retried once that add has committed (the entry then goes without a delete) or failed (the guarded delete runs).
- **R10. Downgrade:** after a crash, `/32`s via the local router stay until 6.6.2's sweep path or a reboot. A normal quit removes them through the helper; a removal the helper refuses or cannot answer is left for the retry, which ends with the app, and an empty `engine.routes` does not prove cleanup (it lists tracked routes, not in-flight adds or the last run's ledger). Each per-app address is written to `app-routes.json`, with the gateway the add goes through, and saved before the helper add (no add when the save fails), so a crash at any point leaves a row: the next launch's cleanup removes the route through the guarded delete (unless another program has moved it to another gateway since), and `engine.off` counts the row until then. So before going back to 6.6.2, run `vpnb engine.off` while Routes is still selected and go on only when it exits 0; if it cannot confirm the cleanup, restart the Mac before the downgrade (release notes 6.7.0).
- **R11. Local-DNS loop:** loop cap 4 identical questions, 8 local exchanges in all, 4 s budget; port 53530 is never asked. Kept: the cap bounds the work, not the listener slots. A lookup waiting on the local resolver holds a shared UDP slot while it waits, and a resolver that asks back over TCP holds a shared TCP slot per connection until it closes or times out, so heavy recursion can delay or drop other wildcard lookups until slots free up.
- **R15. Who the local resolver is:** it is the scoped resolver macOS lists for the physical interface (`scutil --dns`); no owner check is made (L8). Names under a wildcard around the VPN now go to it, although without the wildcard they would go to the default resolver. If a VPN product's process listens there, it sees those names and supplies the answers; the safety guard still limits which addresses get a route.
- **R17. A wildcard relying on an app route:** the forwarder answers at once when our tagged route to the right gateway is already in place, possibly one Routes added. Until the app's next drain records the wildcard as an owner, `removeAppRoutes` keeps an address the forwarder learned since the last drain, so a per-app release cannot take the route a wildcard just answered with. Kept: the forwarder's in-place check is not on the route queue, so a release in the instant between that check and its record can still remove the route; the wildcard then reinstalls it on the next lookup, and once the drain records the wildcard, it is put back at once: every address a guarded delete removed is watched for 30 seconds, and an entry that starts tracking it then triggers the restore (`RouteManager.checkJoinedOwners`, R18). The drain clears the helper's record before the app records the owner, so a release in that gap can also remove the route; the same watch puts it back. Kept too: a drain reply lost to the XPC deadline. The helper has already forgotten those records and the app never records the wildcard as an owner, so a per-app release can remove the route; traffic that reuses the DNS answer then takes the VPN, never outside it, until a later lookup of that name reinstalls the route. No deadline is set on that: the answer's TTL is capped at 300 s, but a client may keep using an answer longer. Remove All drains whatever its stop's outcome (a lost stop reply, or nothing believed served) and hands that drain's routes over as strays, never adopting them directly, even if an apply resumed the engine meanwhile. The helper drains one list with no generation, so when an apply resumed the engine during the stop, that drain can hold the successor's own records. A stray that the engine's current plan would learn the same way (the same wildcard through the same gateway, `WildcardEngine.plannedSpecs`, which is the list the helper acknowledged serving, with that pass's guard accepting the address for that wildcard; every wildcard an address was learned for is kept, and one still served is enough) is therefore adopted as the running wildcard's route, never deleted, whatever the delete path: it is the successor's route, or the one the successor would install on its next lookup. The plan is cleared whenever the engine suspends, and a pass that began before a Remove All does not set it, so a plan from before a mode switch cannot keep a route the new policy would not make. A resumed engine whose plan no pass has set yet, or whose pass is still making a new one or waiting for the helper's answer (each pass starts by setting the last plan aside, since the policy may have changed, and a failed send leaves it aside), decides no stray: each one waits for the plan (given up and reported after 30 rounds, as when no helper can set it). A match waits while a Remove All still runs (which would forget it), without counting toward giving up, and one whose route is gone is forgotten. An adopted route is treated as a live learned route is: names an earlier rule has since claimed are not checked (the record keeps no name), as for a route learned before that rule changed, which also stays until it expires. Remove All fences the engine before its first await, so before it lists the routes to delete: from then on a drain reply is not adopted into the model (where Remove All, having listed its routes already, would forget it while the route stayed). No tick drains while the engine is suspended or a Remove All is still running, and a tick's reply that returns after a Remove All began is not adopted under whatever policy follows: its routes are taken out the same way. Which addresses go is decided under the route-operation gate, which every listed apply and per-app add holds, so no add is out between that check and the delete: one an entry tracks or a block holds (a delete by destination would open it) leaves the queue (one a tracked route holds is first recorded under every other wildcard still served that learned it too, so removing the first wildcard later does not take the route the other answered with); one an add from before the gate is still out for waits until that add has committed or failed, since a failed add leaves the route ours (after 30 rounds in a row it is given up and reported) (at quit the gate is refused to everyone and nothing new can start, so the delete goes ahead without it). Strays go through the helper's guarded per-app delete (`WildcardEngine.deleteStrays`): it deletes only our host route through the stray's gateway, re-read just before each delete, and keeps an address a running wildcard answered with since its last drain, which the app does not see as an owner yet; a kept one is tried again, and once the drain records the wildcard it is owned and leaves the queue. A guarded call with no answer is tried again, never followed by a delete by destination. A route through an interface (`iface:`), which the guarded delete does not handle, and a helper older than 2.12.0 fall back to the delete by destination. A successor's route is not taken there either, since it matches the plan and is adopted. Another wildcard served now through the same gateway can also answer from the route at any moment, since the forwarder reuses a route by address and gateway whatever wildcard learned it, and no owner shows that before its next drain. So on that path a stray whose gateway a served wildcard uses (not a block, its planned guard accepting the address) is never deleted while that wildcard is served (`WildcardEngine.sharesGateway`): it waits, and leaves the queue once a drain records the wildcard as an owner, or once the plan no longer uses that gateway; after 30 rounds it is given up and reported, and the quit, when the forwarder stops, gives it its last delete. Until then the route stays: it goes through the gateway it was learned through, so its traffic takes the path the old wildcard gave it (into the tunnel for a tunnel route). What is left on that path is a pass that starts the forwarder under a new plan in the moment between the check and the delete (a wildcard added while routes are live, which does not take the gate): it could answer from the route just before it goes. In VPN Only its traffic would then leave the tunnel until the restore (R18) or the next lookup puts the route back. A stray with no host route at its address in a readable table is forgotten without any delete: there is nothing to remove, and a delete then could only take a route installed since the read (a served wildcard's new one, say). Each stray keeps the gateway its route was learned through, and one whose route now goes through another gateway, or that another program's untagged host route replaced, is left alone (when the routing table cannot be read the strays wait and are tried each second; after 30 failed reads they are given up and reported, rather than deleted blind, and one an add still out protects stays reported until that add commits, since the add may fail; at quit, when no successor exists, every stray given up before gets a last delete; if the table cannot be read then, only the guarded delete, which re-reads it, goes ahead, and a stray that would go by destination is left to the next launch rather than deleted blind over a route another program may have installed): a successor installed it (a tunnel wildcard, say), and a delete by destination would take that route instead, which in VPN Only could send the successor's traffic outside the tunnel. A failed delete is tried again, the owners and gateway checked afresh, up to three times in all; then it is logged and left to the next launch's startup sweep. `vpnb routes.clear` reports the strays still waiting or with a delete out, and those given up. The gate is held for 32 addresses at a time, so a slow helper delays an apply by one call, not by a whole drain's worth of deletes; every delete call of a batch is sent before any reply is awaited, and at quit, which does not wait for that removal, the quit itself sends every stray still waiting at once and waits for the replies (`WildcardEngine.removeStraysForQuit`), after waiting for a tick whose drain reply is still out (bounded by the drain's deadline), since that reply hands its routes over as strays (a tick past its drain adds none and is not waited for), and for the stray worker's batch in flight, whose failures only the worker would try again; while shutting down the worker neither waits for the gate nor sleeps between tries. One that an entry the gate does not cover starts tracking while the delete is out (a learned wildcard route) gets the R18 restore. Since the drain renews the forwarder's lease, a forwarder Remove All finds still running is stopped and drained once more (not at quit, which keeps one round so a slow helper cannot double its wait, and skips the drain when nothing was believed served: the next launch's startup sweep takes out what the helper learned). If that stop fails too, the forwarder stops by itself when its lease runs out (120 s), and the routes it learns until then wait in the helper for the next drain (the next apply's first tick or the next Remove All); a reboot clears them. An apply that resumes the engine during the stop gets its list sent again, since its pass may have kept the old list as already sent. Receipts that keep each record until the app confirms it were tried and taken out: each fix opened a new way to strand a route or to delete one after a Remove All, against a limit that only sends traffic through the VPN, never outside it. The 30-second restore (`reconcileMissingRoutes`) is the fallback. A stopped forwarder keeps no route this way: its records only wait for a drain that may never come. Remove All and quit stop the forwarder after the first guarded release, so they release what that release kept once more after the stop.
- **R18. A listed route joining an address during a per-app delete:** teardown takes no route lock (L2), so an apply can start relying on one of our `/32`s (same address and gateway: indistinguishable in the kernel) while its guarded delete is out, and the delete then takes the route the listed entry needs. After every guarded delete (teardown, expiry, strays, the launch cleanup and the teardown sweep of in-flight adds) the app checks for a route that is not per-app at a deleted address and runs `reconcileMissingRoutes` at once (`RouteManager.restoreAfterAppDelete`); if an apply holds the route lock then, the 30-second restore puts the route back. An owner that commits only after the delete returned (its helper call overlapped the delete) gets the same restore when it commits: the address stays watched for 30 seconds (`checkJoinedOwners`). A restore whose add fails keeps the watch, and the gate's next release tries again; until a later release or the 30-second restore succeeds, the route can stay missing longer than one helper call, with its traffic in the VPN. No restore starts while Remove All runs: it would put back a route Remove All has just deleted and is about to forget. The watch outlives Remove All and its checks wait for its end, so a service apply that began during it and commits afterwards still gets its route back. Traffic to the address takes the VPN while its route is missing (these are routes around the VPN; a tunnel route a stray delete takes is R17's): usually one helper call, longer when a restore fails and waits for a retry.
- **R16. Delete by destination:** the helper re-reads the route just before each delete and deletes only our tagged host route through the expected gateway, but the routing socket deletes by destination. A privileged program that replaces the route between that read and the delete loses its route. The window is one route write; no unprivileged process can write the table.
- **R12. Energy:** 1 s tick only while a matched app runs with the VPN up; 5 s scan otherwise while active. Target < 1 ms for a tick's kernel reads; S5 measures the scan and the socket walk, not the whole tick.
- **R13. Matcher drift:** both methods call `AppMatcher.firstMatch`.
- **R14. Block ranges fail closed:** the Routes guard excludes the ranges of every enabled Block service rule, and of every enabled Block Country rule the GeoIP budget accepts (a country over the per-country limit is not blocked at all, so it is not excluded either), taken from the config whether or not their block install succeeded, and without applying Custom first-match. A range that an earlier Direct rule also claims therefore stays out of Routes (its traffic keeps the VPN). Chosen over deriving it from the compiled first-match result, which would again depend on what got installed.

### K.3 To verify live (mini with OpenVPN def1 + Proxifier, and the reporter)

| # | Question | Exact test | If it fails |
|---|---|---|---|
| S1 | Unprivileged reads of IINA/VLC sockets | As the user: `lsof -nP -iTCP -iUDP -a -p $(pgrep -x IINA)` and the same for `VLC` while streaming (lsof uses the same `proc_pidfdinfo`). Expect remote addresses. | The row shows "can't read its connections"; documented |
| S2 | Under Proxifier (IINA rule Direct): does IINA's socket show the real remote, and does Proxifier's re-dial follow a `/32`? | `lsof -nP -i -a -p $(pgrep -x IINA)` → note `<ip>`; `sudo route -n add -host <ip> 192.168.1.254`; `sudo lsof -nP -i@<ip>`: Proxifier's socket must have an en3 local address (192.168.1.x). Repeat with "Resolve hostnames through proxy" on and note whether the address is 198.18.x. | Empty or fake address → refused (no effect, no leak); `unaddressed` shows it; docs say "use Proxifier Direct + Routes cannot help" |
| S3 | An established utun-sourced flow when a `/32` appears | `curl --limit-rate 100k -o /dev/null https://<cdn>/<big>` through the VPN; `netstat -anp tcp \| grep <ip>` shows the utun local address; `sudo route -n add -host <ip> 192.168.1.254`; watch curl's byte counter keep moving, and a new `curl` show an en3 local address | If it stalls: docs say the first connection breaks once per server |
| S4 | Removing the `/32` under an en3-sourced flow | After S3's second curl: `sudo route -n delete -host <ip>`; curl must continue (expected through en3's scoped default) | If it breaks: raise `idleTTL` to 30 min and require no ESTABLISHED peer for `unownedCap` too |
| S5 | Sweep cost | `VPNB_LIVE_NETWORK=1 swift test --filter AppSocketSweepTests.testLiveSweepSeesOwnConnection`: median process scan and median socket walk of 20 same-user pids (the parts of a tick that touch the kernel; the tick's own bookkeeping is not timed) (also passed on macOS 27.2.1: 338 processes, median scan 0.55 ms) | Raise the scan interval to 10 s |
| S6 | Unbound root query to 127.0.0.54 and owner lookup | `dig @127.0.0.54 example.com` (works per the issue); `sudo lsof -nP -iUDP@127.0.0.54:53` names dnscrypt-proxy; `codesign -dv` on it shows its team (or none) | No listener found → precise skip text |
| S7 | Is 127.0.0.54 on en3's **scoped** resolver? | Reporter: full `scutil --dns`; the "DNS configuration (for scoped queries)" resolver with `if_index … (en3)` lists `nameserver[0] : 127.0.0.54` | If only the unscoped default has it: the wildcard stays skipped with the precise text; docs say add a plain IPv4 fallback or set DNS on the Ethernet service |
| S8 | Symptom (c) | Reporter: `vpnb app.list`, `profiles` / `activeProfileId` from `config.json`, and whether the log was filtered | Docs only |

### K.4 Ruled out

- **Enumeration in the helper, a lease, the PROTO2 tag or a root journal.** Root is needed only for daemons (`TunnelOwnership.swift:11-13`), and system-wide TCP use comes from unprivileged netstat (`WildcardRoutes.swift:630-644`). A lease would cut live streams after an app crash.
- **`addRoutesBatch` for per-app routes, or as an old-helper fallback** (`HelperTool.swift:132-174`, `:331-338`).
- **`flowEngine.enabled` as the Routes switch.** 6.6.2 would start the extension (`FlowEngineWiring.swift:16`).
- **Gating `isEnabled` on the method.** The switch could not save off (`FlowEngineManager.swift:234-235`).
- **Removing the extension automatically on a switch to Routes.** It asks for the password (`:211-217`). Remove Extension is offered instead.
- **Falling back silently to Routes when the extension is blocked.** The explicit button is used instead.
- **Bundle-member or parent-pid matching.**
- **A new `RuleServedBy` case.** Safe, but unnecessary.
- **New public `FlowEngineState` cases.** `servingState` maps instead.
- **`-ifscope` routes** (`docs/IMPROVEMENT-PLAN-2026-08.md:50-52`), **PF `route-to`/`rdr`** (`:53-55`; `docs/MULTI-ROUTE-DESIGN.md:155-158`), **per-app VPN** (MDM only).
- **IPv6 in RouteKernel.**
- **Keeping per-app routes over a VPN drop or a gateway change.** Collision with the VPN's server pin on reconnect, and a stale guard.
- **The unscoped default resolver's loopback as an upstream.** A local resolver ranked above a working plain-IPv4 fallback. Sending wildcard DNS to the VPN's DNS for `.physical`.
- **An unscoped fallback in the extension's `NameLookup`.** #300 chose fail-closed.
- **Changing the plain-domain resolver race** (`DNSResolver.swift:100-143`).
- **The coexistence guard and the safety net for Routes.** No flow divert, so neither applies; the direct-fail check covers the one way routes can hurt connectivity.
- **Bumping `schemaVersion`; a per-profile method; changing what a profile with no Apps list does** (`BypassAppsTests.swift:179-190`).
---

## L. Review amendments (binding; they override the sections above where they differ)

Independent review (different model) and live kernel probes, 2026-12-18.

**Live probe results (MacMini-1 macOS 26.7.4, MacMini-2 26.6.1):**
- Root and same-uid reads of `PROC_PIDFDSOCKETINFO` work; one pass over ~700 pids ≈ 1.1 ms, fd walk ≈ 2.5 ms. IPv4-mapped AF_INET6 sockets come back as IPv4 (`vflag=0x1`). `struct in_sockinfo` has no last-interface field (only `insi_v6.in6_ifindex`), so "direct vs viaVPN" must come from `insi_laddr` as B.3 says.
- S3 confirmed: an established flow sourced from interface A stays on A after a host route via B appears (1601 packets on A, 0 on B); a SYN_SENT socket's retransmits stay on its source interface. A NEW connection takes the new route at once (≈ 90 ms after the route appeared, behind a blackholing utun).
- RTM_CHANGE of a utun interface host route to a gateway route displayed the new gateway but broke new connections (`curl rc=7`); delete + add worked. Confirms: never CHANGE another program's route (C.2).
- RTF_PROTO1 and RTF_PROTO2 both show in `route -n get` and `netstat` (`UGHS1`, `UHLS2`).
- S2 (transparent-proxy socket visibility) is still open; test in the real-user round.

**Amendments:**
- **L1 (blocker) Never put per-app candidates in `pendingKernelAdds`.** `removeAllRoutes`/`cleanupOnQuit` sweep that set with the unguarded `deleteRoute`, which would delete another program's host route (OpenVPN's server pin) that `addAppRoutes` is about to refuse. Keep a separate `pendingAppKernelAdds: [String: String]` (ip → gateway) on RouteManager; `removeAllRoutes` and `cleanupOnQuit` sweep it only through the guarded `removeAppRoutes(ips, gateway:)`.
- **L2 (blocker) Engine epoch.** `AppRoutesEngine` keeps a monotonic `engineEpoch` bumped on every teardown, state change away from `.active`, gateway change, rule drop and switch/method change. The tick captures `engineEpoch`, `manager.routeEpoch` and the gateway before any await; after `addAppRoutes` returns, if any changed or `state != .active` or suspended, every newly installed address not held by `activeRoutes` is removed at once with `removeAppRoutes(installed, gateway: captured)`. A teardown that cannot take `acquireRouteOperation()` is retried (never dropped); the teardown itself does not need the route-operation lock because it only touches `app:` entries through the guarded call.
- **L3 (blocker) Block wildcards keep working.** `WildcardSpec.init?(dictionary:)` accepts `local == "1"` on a non-bare `block` spec (its excluded-name upstream); it still refuses `local` with `intoTunnel` and with a bare block. Fix test H accordingly.
- **L4 (major) Plain IPs go to `excludedHosts`.** `WildcardIPv4.parseCIDR` drops plain addresses, so `AppRoutesGuard.safetyGuard` splits: entries with "/" → `excludedRanges`, plain IPv4 → `excludedHosts` (Custom non-Direct `.ip` rules, non-local-gateway `activeRoutes` destinations).
- **L5 (major) Respect the reconnect settle gate.** Treat `manager.pendingReconnectApply != nil` (and any `reconnectSettleTask`/apply-kill hold-back) as `waitingForRoutes`; subscribe to it.
- **L6 (major) Missed display sites.** `MenuBarViews.swift` `RoutedBySource.make` (~:1413-1485) must show `app:<uuid>` routes as the app's name, not "Left from earlier"; `RouteManager.verifyRoutes` (~:5925) must name them; `declinedTeams` read at `StatusTab.swift:560`, `ClassicControl.swift:302`, AppsPage and RulesTab must come from `PerAppSwitch.declinedTeams` (the Routes engine's compiled policy under Routes). Add `var declinedTeams: [String] { get }` to `PerAppSwitch` (lane B fills, lane C consumes). Also add `func displayName(forSource:) -> String?` on `PerAppSwitch` (lane B) for these sites.
- **L7 (major) Unavailable extension.** `PerAppSwitch.setMethod(.systemExtension)` while Routes is on: when the extension is not available (`!PerAppRouting.switchEnabled(FlowEngineManager.shared.state)` / unsupported system), save `{method: systemExtension, routesEnabled:false, enabled:false}` and do not call `setEnabled(true)`.
- **L8 Drop the helper-side owner check** of the loopback resolver (D.4 item 2), `localRefuseTeams` and the `!local-vpn:`/`!local-none:` sentinels. Keep: scoped-interface-only loopback, port 53 only, never 53530, the in-flight cap of 4 identical queries, the 4 s budget. Reason: resolvers often bind 0.0.0.0:53 or are launchd-activated (false "none"), one-shot checks go stale, and root `SecStaticCode` on user-writable binaries widens the helper's attack surface for little gain.
- **L9 Decline list = the extension's.** Make `FlowDecider.systemIdentifiers` public and decline it; `AppProcessIdentities.Identity` distinguishes `unreadable` from unsigned, and an unreadable signature is declined.
- **L10 Faster checks.** Evaluate direct-fail on the 1 s tick once 20 s have passed since install; call `appRoutes.requestSync()` next to `wildcards.requestSync()` in `refreshStatus()` (~`RouteManager.swift:2407`) so a DNS change rebuilds the guard.

---

## M. Round 5 (6.7.1): connections another transparent proxy carries

**M1. Proxied TCP sockets.** On 6.7.0 the #297 reporter (Proxifier running, Routes on) saw `routes: 0 addresses for 1 running apps` with every count at 0: the reader saw no socket at all. Cause, proven live on macOS 26.7.4 with the NE spike's `NETransparentProxyProvider` claiming the test client's port-80 flows: a flow another transparent proxy claims is a flow-divert socket. `proc_pidfdinfo` reports it as `SOCKINFO_TCP` with `tcpsi_state` 0 (CLOSED), because `tcp_usr_connect` hands the socket to flow divert before the tcpcb leaves CLOSED (xnu-12377.121.6 `bsd/netinet/tcp_usrreq.c:660-665`). Its `soi_state` is `SOI_S_ISCONNECTING` (0x104 with NBIO) while the proxy dials and `SOI_S_ISCONNECTED` (0x102) once connected; its foreign address is the real server (`flow_divert_set_remote_endpoint`), and its local address comes from a route lookup (`in_pcbladdr`), so it follows the routing table: the spike's socket read `192.168.10.11:58157 -> 80.249.99.148:80` with no host route and `100.95.230.41:56647 -> 80.249.99.148:80` with a host route into `utun1`. A socket that is really closed reads `SOI_S_ISDISCONNECTED` (0x2130) and has vflag 0. B.3 dropped every CLOSED socket, so Proxifier hid all of them.

`classify` now reads a CLOSED TCP socket with `SOI_S_ISCONNECTED` or `SOI_S_ISCONNECTING`, and without `SOI_S_ISDISCONNECTED`, as ESTABLISHED or SYN_SENT, flagged `proxied`; every other rule (DNS ports, families, `unaddressed`, `direct` from the local address) applies unchanged. The proxy dials the server itself; with a Direct rule that dial follows the routing table, so the learned `/32` takes it around the VPN (the reporter said Proxifier's Direct follows the VPN, so it dials unscoped). The direct-path check (C.3, L10) fails towards the VPN, as the rest of the method does. A proxied socket still connecting counts as SYN_SENT: the spike opened the app's flow only once its own dial had connected (the socket stayed at 0x104 for 4 s against an unreachable server), so a carried dial stuck connecting on the physical interface is a direct path that does not get through. A proxied socket that is connected never counts as proof (`isEstablished` is false for it), because a proxy that opens the app's flow before its own dial would read as connected and could hide a real failure that another socket shows. Two consequences, both accepted: with a Proxifier proxy rule whose proxy server is slow, the app's socket stays connecting with the physical local address our `/32` picked, and the server goes back to the VPN for 30 minutes; the route did nothing for that app, and the VPN is the safe side. The watch is per address, as for the kernel's own sockets: when a second listed app reaches the same address through such a proxy rule, its slow dial can send the address back to the VPN for the first app too, also towards the VPN. With a proxy that opens the app's flow before its own dial, a failing direct path is not seen: each sighting keeps the route in use, so it stays while the app keeps trying, until Pause, the switch, the method, the VPN or the network changes it. No socket kind except TCP state 0 changes, and only the Routes engine reads `AppSocketSweep`, so the System extension method and every other route are unchanged.

Not covered: unconnected UDP sent through flow divert (`sendto`) has no foreign address and stays dropped; a proxy rule (not Direct) sends the app to the proxy server, and the route has no effect on that app (R3).

**M2. Diagnostics.** `AppRoutesRuleCount` and `AppRoutesStatus` add `processes`, `connections` and `proxied`. `vpnb engine.status` appends `processes P; connections C; through another proxy X` to the routes line, `vpnb app.list` appends `processes P  connections C (X through another proxy)` to a running app's row, and Diagnostics' Routes line carries the same counts. `processes` counts the matched processes, readable or not; `connections` counts the connections seen in the latest sweep. `connections 0` has several causes: an idle app, traffic in a helper process with another signing identifier, unconnected UDP, connections shorter than a sweep, or processes the reader cannot read (`unreadable`). The counts of a rule are dropped at the next scan once no process of it that the tick reads (one of the user's own) is left.
