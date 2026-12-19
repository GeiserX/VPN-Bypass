// AppRoutesRouteManagerTests.swift
// RouteManager's apply paths leave the Routes method's `app:<uuid>` routes alone, as they leave
// learned wildcard routes alone, and its per-app writes stay on the guarded helper calls
// (issue #297, design C.6 and L1).

import Darwin
import XCTest
@testable import VPNBypassCore

@MainActor
final class AppRoutesRouteManagerTests: XCTestCase {
    private let rm = RouteManager.shared
    private var saved: (config: Config, routes: [RouteManager.ActiveRoute], pending: Set<String>, pendingApp: [String: String],
                        helper: AppRoutesHelper, gw: String?)!
    private let gw = "192.168.1.254"
    private let ruleID = UUID().uuidString
    private var appSource: String { AppRouteSource.source(for: ruleID) }

    /// config.json as it was (a removed service and the Routes switch save it).
    private var savedFile: Data?

    private var sweepConfirmed = false

    override func setUp() async throws {
        savedFile = try? Data(contentsOf: rm.configURL)
        saved = (rm.config, rm.activeRoutes, rm.pendingKernelAdds, rm.pendingAppKernelAdds, rm.appRoutes.helper, rm.localGateway)
        var c = Config()
        c.manageHostsFile = false
        rm.config = c
        rm.localGateway = gw
        rm.pendingKernelAdds = []
        rm.pendingAppKernelAdds = [:]
        rm.setPauseStateForTests(nil)
        sweepConfirmed = rm.startupSweepConfirmed
        rm.setStartupSweepConfirmedForTests(true)
    }

    override func tearDown() async throws {
        rm.config = saved.config
        rm.activeRoutes = saved.routes
        rm.pendingKernelAdds = saved.pending
        rm.pendingAppKernelAdds = saved.pendingApp
        rm.appRoutes.helper = saved.helper
        rm.localGateway = saved.gw
        rm.removeRoutesBatchOverrideForTests = nil
        rm.addBlockRoutesBatchOverrideForTests = nil
        rm.updateHostsFileOverrideForTests = nil
        rm.setPauseStateForTests(nil)
        rm.setStartupSweepConfirmedForTests(sweepConfirmed)
        rm.startupSweepTableForTests = nil
        if let savedFile {
            try savedFile.write(to: rm.configURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: rm.configURL)
        }
    }

    private func route(_ dest: String, _ source: String, gateway: String? = nil) -> RouteManager.ActiveRoute {
        RouteManager.ActiveRoute(destination: dest, gateway: gateway ?? gw, source: source, timestamp: Date())
    }

    func testAnAppSourceNeedsAUUID() {
        XCTAssertFalse(AppRouteSource.isAppRoute("app:x"))
        XCTAssertFalse(AppRouteSource.isAppRoute("app:"))
        XCTAssertFalse(AppRouteSource.isAppRoute("example.com"))
        XCTAssertTrue(AppRouteSource.isAppRoute(appSource))
        XCTAssertEqual(AppRouteSource.ruleID(of: appSource), ruleID)
        XCTAssertFalse(RouteManager.isLearnedRoute(route("1.2.3.4", "app:x")), "a service named app:x stays a listed route")
    }

    func testLearnedRoutesAreWildcardAndAppRoutes() {
        XCTAssertTrue(RouteManager.isLearnedRoute(route("1.2.3.4", appSource)))
        XCTAssertTrue(RouteManager.isLearnedRoute(route("1.2.3.4", "*.example.com")))
        XCTAssertFalse(RouteManager.isLearnedRoute(route("1.2.3.4", "example.com")))
        rm.activeRoutes = [route("1.1.1.1", "example.com"), route("2.2.2.2", appSource), route("3.3.3.3", "*.cdn.example")]
        XCTAssertEqual(rm.listedRoutes.map(\.destination), ["1.1.1.1"])
    }

    func testReconcileNeverPutsBackAPerAppRoute() {
        let gateways = RouteManager.restorableGateways([route("2.2.2.2", appSource), route("1.1.1.1", "example.com"),
                                                        route("3.3.3.3", appSource), route("3.3.3.3", "other.example")])
        XCTAssertEqual(gateways, ["1.1.1.1": gw, "3.3.3.3": gw], "an address a listed entry shares is still restored for it")
    }

    func testVPNOnlyBlocksLeavePerAppRoutesAlone() async {
        var c = rm.config
        c.routingMode = .vpnOnly
        c.blockListedWhenVPNDown = true
        rm.config = c
        var blocked: [String] = []
        rm.addBlockRoutesBatchOverrideForTests = { dests in
            blocked = dests
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("1.1.1.1", "example.com", gateway: "10.8.0.1"), route("2.2.2.2", appSource)]
        await rm.blockListedAddresses()
        XCTAssertEqual(blocked, ["1.1.1.1"])
        XCTAssertTrue(rm.activeRoutes.contains { $0.source == appSource })
        rm.blockedRoutes = []
    }

    func testTheHostsFileOrphanScanSkipsPerAppRoutes() async {
        var c = rm.config
        c.manageHostsFile = true
        c.domains = []
        c.services = []
        rm.config = c
        rm.activeRoutes = [route("151.101.1.1", appSource)]
        rm.setDNSCacheForTests([appSource: "151.101.1.1"])
        rm.setDNSDiskCacheForTests([appSource: ["151.101.1.1"]])
        var written: [(domain: String, ip: String)] = []
        rm.updateHostsFileOverrideForTests = { entries in
            written = entries
            return (true, nil)
        }
        _ = await rm.updateHostsFileForTests()
        XCTAssertFalse(written.contains { $0.domain == appSource })
        rm.setDNSCacheForTests([:])
        rm.setDNSDiskCacheForTests([:])
    }

    // MARK: - The guarded add and its pending set (L1)

    func testTheTrackedAddKeepsItsOwnPendingSet() async {
        let fake = FakeAppRoutesHelper()
        fake.others["151.101.1.2"] = gw
        var duringAdd: [String: String] = [:]
        fake.duringAdd = { [unowned self] in duringAdd = self.rm.pendingAppKernelAdds }
        let reply = await rm.addAppRoutesTracked(["151.101.1.1", "151.101.1.2"], gateway: gw, guard: WildcardSafetyGuard(), via: fake)
        XCTAssertEqual(duringAdd, ["151.101.1.1": gw, "151.101.1.2": gw])
        XCTAssertTrue(rm.pendingKernelAdds.isEmpty, "never in the set the unguarded delete sweeps")
        XCTAssertEqual(reply?.installed, ["151.101.1.1"])
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.1": gw], "the refused one left; the installed one waits for its caller")
    }

    func testTheTrackedAddRefusesWhilePaused() async {
        let fake = FakeAppRoutesHelper()
        rm.setPauseStateForTests(PauseState(length: .untilResume, since: Date(), mode: .bypass))
        let reply = await rm.addAppRoutesTracked(["151.101.1.1"], gateway: gw, guard: WildcardSafetyGuard(), via: fake)
        XCTAssertNil(reply)
        XCTAssertTrue(fake.adds.isEmpty)
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
    }

    func testRemoveAllRoutesSweepsPendingPerAppAddsOnlyThroughTheGuardedDelete() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["151.101.1.9": gw, "2.2.2.2": gw]
        fake.others = ["185.10.10.10": gw]   // a VPN client's server pin the add was refused on
        rm.appRoutes.helper = fake
        let savedTable = rm.appRoutes.kernelTable
        defer { rm.appRoutes.kernelTable = savedTable }
        rm.appRoutes.kernelTable = { fake.table }
        var unguarded: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            unguarded += dests
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("1.1.1.1", "example.com"), route("2.2.2.2", appSource)]
        rm.pendingAppKernelAdds = ["151.101.1.9": gw, "185.10.10.10": gw]
        await rm.removeAllRoutes()
        XCTAssertEqual(Set(unguarded), ["1.1.1.1"], "a per-app route never goes to the generic batch (K-R7)")
        XCTAssertFalse(unguarded.contains("185.10.10.10"), "another program's route is never swept unguarded")
        XCTAssertEqual(Set(fake.removedIPs), ["2.2.2.2", "151.101.1.9", "185.10.10.10"])
        XCTAssertNil(fake.ours["2.2.2.2"])
        XCTAssertNil(fake.ours["151.101.1.9"])
        XCTAssertEqual(fake.others["185.10.10.10"], gw, "the guarded delete kept the other program's route")
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    func testThePendingSweepLeavesAnAddressAnotherEntryHolds() async {
        let fake = FakeAppRoutesHelper()
        rm.appRoutes.helper = fake
        rm.activeRoutes = [route("151.101.1.9", "example.com")]
        rm.pendingAppKernelAdds = ["151.101.1.9": gw]
        await rm.sweepPendingAppKernelAdds()
        XCTAssertTrue(fake.removes.isEmpty)
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
    }

    func testAKeptAddressStillOursInTheKernelStaysPending() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["151.101.1.9": gw]
        fake.stuck = ["151.101.1.9"]
        let savedTable = rm.appRoutes.kernelTable
        defer { rm.appRoutes.kernelTable = savedTable }
        rm.appRoutes.kernelTable = { fake.table }
        rm.appRoutes.helper = fake
        rm.pendingAppKernelAdds = ["151.101.1.9": gw]
        await rm.sweepPendingAppKernelAdds()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.9": gw], "a failed delete keeps the tracking")
        fake.stuck = []
        await rm.sweepPendingAppKernelAdds()
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
        XCTAssertNil(fake.ours["151.101.1.9"])
    }

    func testANoAnswerKeepsThePendingAddForTheNextSweep() async {
        let fake = FakeAppRoutesHelper()
        fake.answerRemoves = false
        rm.appRoutes.helper = fake
        rm.pendingAppKernelAdds = ["151.101.1.9": gw]
        await rm.sweepPendingAppKernelAdds()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.9": gw])
    }

    func testRemoveAllRoutesKeepsAPerAppEntryWhoseGuardedDeleteFailed() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        fake.answerRemoves = false
        rm.appRoutes.helper = fake
        var unguarded: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            unguarded += dests
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("1.1.1.1", "example.com"), route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertEqual(unguarded, ["1.1.1.1"])
        XCTAssertEqual(rm.activeRoutes.map(\.destination), ["2.2.2.2"], "the entry stays with its route for the retry")
        XCTAssertEqual(fake.ours["2.2.2.2"], gw)
    }

    func testRemoveAllRoutesLeavesAListedRouteOnASharedAddressToTheGenericBatch() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        var unguarded: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            unguarded += dests
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("2.2.2.2", "example.com"), route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertEqual(unguarded, ["2.2.2.2"], "the listed entry's batch takes the shared route")
        XCTAssertTrue(fake.removes.isEmpty, "the per-app entry needs no delete of its own")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    func testRemoveAllRoutesTakesPerAppRoutesAfterTheCatchAllsAndBeforeTheRest() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        var order: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            order.append(dests.contains("0.0.0.0/1") ? "catchAlls" : "rest(\(fake.ours["2.2.2.2"] == nil ? "app gone" : "app still there"))")
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("0.0.0.0/1", "bypass-all"), route("1.1.1.1", "example.com"), route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertEqual(order, ["catchAlls", "rest(app gone)"], "a capped quit reaches the per-app routes before the long batch")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    func testRemoveAllRoutesWithOnlyPerAppRoutesStillRemovesThem() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        var unguarded: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in unguarded += dests; return (dests.count, 0, [], nil) }
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertTrue(unguarded.isEmpty)
        XCTAssertNil(fake.ours["2.2.2.2"])
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    /// The guarded release needs no route-operation lock (design L2): a quit has set the shutdown
    /// flag, which refuses the lock, and it must still take every per-app route out.
    func testQuitRemovesPerAppRoutesThroughTheGuardedDelete() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        var unguarded: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in unguarded += dests; return (dests.count, 0, [], nil) }
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        defer { rm.resetShutdownStateForTests() }
        await rm.cleanupOnQuit()
        XCTAssertTrue(unguarded.isEmpty)
        XCTAssertNil(fake.ours["2.2.2.2"], "a quit left a per-app route in the kernel")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    /// Remove All runs while an apply may hold the route-operation lock; the per-app release must
    /// not wait for it or give up.
    func testRemoveAllRoutesRemovesPerAppRoutesWhileAnApplyHoldsTheLock() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.removeRoutesBatchOverrideForTests = { dests in (dests.count, 0, [], nil) }
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        defer { rm.releaseRouteOperationForTests() }
        await rm.removeAllRoutes()
        XCTAssertNil(fake.ours["2.2.2.2"], "Remove All left a per-app route while an apply held the lock")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    /// The first guarded release keeps a route a wildcard answered with until the app drains the
    /// record; once Remove All has stopped the forwarder, the route goes (a quit left it before).
    func testRemoveAllRoutesReleasesAPerAppRouteAWildcardHeldAfterTheForwarderStops() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        fake.keepOnce = ["2.2.2.2"]
        rm.appRoutes.helper = fake
        let savedTable = rm.appRoutes.kernelTable
        defer { rm.appRoutes.kernelTable = savedTable }
        // A kept address still ours in the table is a failed delete, and keeps its entry.
        rm.appRoutes.kernelTable = { fake.table }
        rm.removeRoutesBatchOverrideForTests = { dests in (dests.count, 0, [], nil) }
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertNil(fake.ours["2.2.2.2"], "Remove All left the per-app route a wildcard had held")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
        XCTAssertEqual(fake.removes.count, 2)
        XCTAssertEqual(rm.lastRouteChange?.failedCount, 0, "the second release's removal is not reported as left")
    }

    func testRemoveAllRoutesSuspendsTheRoutesMethodBeforeItsFirstAwait() async {
        let fake = FakeAppRoutesHelper()
        rm.appRoutes.helper = fake
        var suspendedAtFirstBatch: Bool?
        rm.removeRoutesBatchOverrideForTests = { [rm] dests in
            if suspendedAtFirstBatch == nil { suspendedAtFirstBatch = rm.appRoutes.suspended }
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [route("0.0.0.0/1", "bypass-all"), route("1.1.1.1", "example.com")]
        await rm.removeAllRoutes()
        XCTAssertEqual(suspendedAtFirstBatch, true)
    }

    func testAVPNDropLeavesPerAppRoutesToTheEngine() {
        let routes = [route("1.1.1.1", "example.com", gateway: "10.8.0.1"), route("2.2.2.2", appSource, gateway: "192.168.9.1")]
        XCTAssertEqual(RouteManager.vpnBoundDestinations(activeRoutes: routes, localGateway: nil, catchAlls: []), ["1.1.1.1"],
                       "never the generic batch for an app: route, whatever its gateway")
    }

    func testRemovingAServiceNamedLikeAPerAppSourceRemovesItsRouteAndLeavesThePerAppRoute() async {
        var generic: [String] = []
        rm.removeRouteOverrideForTests = { dest in generic.append(dest); return true }
        defer { rm.removeRouteOverrideForTests = nil }
        rm.config.routingMode = .bypass
        let service = ServiceEntry(id: "custom_collide", name: appSource, enabled: true,
                                   domains: ["example.com"], ipRanges: [], isCustom: true)
        XCTAssertFalse(AppRouteSource.isAppRoute(service.name), "the name never reads as a per-app source")
        XCTAssertEqual(service.name, "app: " + ruleID)
        rm.config.services.append(service)
        rm.activeRoutes = [route("1.1.1.1", service.name), route("2.2.2.2", appSource)]
        rm.removeCustomService("custom_collide")
        for _ in 0..<200 where rm.config.services.contains(where: { $0.id == "custom_collide" }) || !rm.tryAcquireRouteOperationForTests() {
            await Task.yield()
        }
        rm.releaseRouteOperationForTests()
        XCTAssertEqual(generic, ["1.1.1.1"], "the service's own route is removed")
        XCTAssertEqual(rm.activeRoutes.map(\.destination), ["2.2.2.2"], "the real per-app row stays for the guarded engine")
    }

    func testAServiceNamedLikeAPerAppSourceIsRenamedOnLoadAndEdit() throws {
        let json = #"{"id":"custom_x","name":"\#(appSource)","enabled":true,"domains":[],"ipRanges":["52.1.2.0/24"],"isCustom":true}"#
        var decoded = try JSONDecoder().decode(ServiceEntry.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.name, "app: " + ruleID, "a saved or imported file is covered too")
        decoded.name = appSource
        XCTAssertEqual(decoded.name, "app: " + ruleID)
        decoded.name = "app:x"
        XCTAssertEqual(decoded.name, "app:x", "any other name is left as it is")
        XCTAssertEqual(AppRouteSource.unreserved("Netflix"), "Netflix")
    }

    // MARK: - Remove All's result counts the guarded deletes (F14)

    func testRemovingOnlyPerAppRoutesIsAnOperationWithAResult() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.removeRoutesBatchOverrideForTests = { dests in (dests.count, 0, [], nil) }
        rm.lastRouteChange = nil
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertEqual(rm.lastRouteChange?.kind, .removedAll)
        XCTAssertEqual(rm.lastRouteChange?.failedCount, 0)
    }

    func testAFailedGuardedDeleteIsInTheRemoveAllResult() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        fake.answerRemoves = false
        rm.appRoutes.helper = fake
        rm.removeRoutesBatchOverrideForTests = { dests in (dests.count, 0, [], nil) }
        rm.activeRoutes = [route("1.1.1.1", "example.com"), route("2.2.2.2", appSource)]
        await rm.removeAllRoutes()
        XCTAssertEqual(rm.lastRouteChange?.kind, .removedAll)
        XCTAssertEqual(rm.lastRouteChange?.failedCount, 1, "the generic batch succeeded; the per-app delete did not")
        XCTAssertEqual(rm.lastRouteChange?.failures.map(\.target), ["2.2.2.2"])
        XCTAssertEqual(rm.lastRouteChange?.failures.first?.kind, .notRemoved)
        XCTAssertEqual(rm.activeRoutes.map(\.destination), ["2.2.2.2"])
    }

    // MARK: - engine.off under Routes waits for the teardown (F27, ARCH1)

    func testTurningRoutesOffWaitsForTheGuardedTeardown() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 5)
        XCTAssertEqual(outcome, .init(remaining: 0, inFlight: 0, settled: true))
        XCTAssertNil(fake.ours["2.2.2.2"], "removed before the answer said so")
        XCTAssertFalse(rm.config.flowEngine.routesEnabled)
    }

    func testTurningRoutesOffReportsARouteItCouldNotRemove() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        fake.answerRemoves = false
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        rm.pendingAppKernelAdds = ["151.101.1.9": gw]
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 2)
        XCTAssertFalse(outcome.settled)
        XCTAssertEqual(outcome.remaining, 1, "kept for the retry, and said so")
        XCTAssertEqual(outcome.inFlight, 1, "an add whose removal is not confirmed")
        XCTAssertFalse(ControlSurface.routesOffMessage(outcome).contains("were removed"))
    }

    /// Through the control surface: `engine.off` answers only after the guarded teardown removed
    /// the route, and says so.
    func testEngineOffThroughTheControlSurfaceRemovesBeforeItAnswers() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        let response = await ControlSurface.engine("engine.off")
        XCTAssertEqual(response?.ok, true)
        XCTAssertEqual(response?.result?.message, "per-app routing (routes) is off; its routes were removed (an address a listed or wildcard entry also uses keeps its route for that entry)")
        XCTAssertNil(fake.ours["2.2.2.2"])
    }

    /// Another command turns Routes on again while `engine.off` waits: the reply must not describe
    /// a teardown that no longer is the state.
    func testEngineOffSaysSoWhenAnotherCommandChangesPerAppRoutingDuringTheWait() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        // `engine.on` from another client while the guarded delete waits for the helper.
        fake.duringRemove = { PerAppSwitch.shared.setOn(true) }
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 3)
        XCTAssertTrue(outcome.superseded)
        XCTAssertFalse(ControlSurface.routesOffMessage(outcome).contains("is off;"))
        PerAppSwitch.shared.setOn(false)
        await rm.appRoutes.syncForTests()
    }

    /// On, then off again at once, from another client: the end state matches ours, but the
    /// answer is about that other change, so `engine.off` must still say superseded.
    func testEngineOffSaysSoWhenAnotherCommandTurnsPerAppRoutingOnAndOffAgainDuringTheWait() async {
        let fake = FakeAppRoutesHelper()
        fake.ours = ["2.2.2.2": gw]
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = [route("2.2.2.2", appSource)]
        fake.duringRemove = {
            PerAppSwitch.shared.setOn(true)
            PerAppSwitch.shared.setOn(false)
        }
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 3)
        XCTAssertTrue(outcome.superseded)
        await rm.appRoutes.syncForTests()
    }

    /// "app:<uuid>" is stored as "app: <uuid>": a second service spelled the first way clashes with
    /// the first instead of sharing its route source.
    func testAServiceNameIsCheckedInItsStoredForm() {
        let id = UUID().uuidString
        rm.config.services = [ServiceEntry(id: "custom_a", name: "app:\(id)", enabled: true, domains: [], ipRanges: [], isCustom: true)]
        XCTAssertEqual(rm.config.services[0].name, "app: \(id)")
        XCTAssertNotNil(rm.customServiceNameClash("app:\(id)"))
        XCTAssertNotNil(rm.addCustomService(name: "app:\(id)", domains: [], ipRanges: []))
        XCTAssertEqual(rm.config.services.count, 1)
    }

    /// After a crash, the last run's route is only in app-routes.json until the launch cleanup
    /// runs; with the helper not ready it cannot. `engine.off` must not call that clean.
    func testEngineOffIsNotCleanWhileTheLastRunsRoutesAreNotCleanedUp() async {
        let fake = FakeAppRoutesHelper()
        fake.isReadyForAppRoutes = false
        rm.appRoutes.helper = fake
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = []
        let wasHandled = rm.appRoutes.launchLedgerHandled
        rm.appRoutes.recordLastRunForTests("9.9.9.10", rule: ruleID, at: Date())
        defer { rm.appRoutes.restoreLaunchLedgerForTests(handled: wasHandled, forgetting: [("9.9.9.10", ruleID)]) }
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 1)
        XCTAssertFalse(outcome.settled)
        XCTAssertEqual(outcome.lastRun, 1)
        XCTAssertTrue(ControlSurface.routesOffMessage(outcome).contains("1 routes from the last run"))

        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        let response = await ControlSurface.engine("engine.off")
        XCTAssertEqual(response?.ok, false, "a script must see the cleanup is not confirmed")
        XCTAssertEqual(response?.error?.code, "cleanup_pending")
        XCTAssertNotNil(response?.result?.engine)
    }

    /// After a crash before the ledger save, a route the last run installed has no record
    /// anywhere; only the startup sweep finds it. Until that sweep is confirmed, `engine.off`
    /// must not call the cleanup done.
    func testEngineOffIsNotCleanUntilTheStartupSweepIsConfirmed() async {
        rm.setStartupSweepConfirmedForTests(false)
        rm.appRoutes.helper = FakeAppRoutesHelper()
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        rm.activeRoutes = []
        let outcome = await PerAppSwitch.shared.turnRoutesOffAndWait(timeout: 1)
        XCTAssertFalse(outcome.settled)
        XCTAssertTrue(outcome.sweepPending)
        XCTAssertTrue(ControlSurface.routesOffMessage(outcome).contains("not confirmed"))

        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        let response = await ControlSurface.engine("engine.off")
        XCTAssertEqual(response?.ok, false)
        XCTAssertEqual(response?.error?.code, "cleanup_pending")
    }

    func testTheStartupSweepIsConfirmedOnlyWhenItsRemovalsSucceed() async {
        let leftover = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("9.9.9.11")!, prefix: nil,
                                               gatewayAddress: WildcardIPv4.parse(gw), gatewayInterfaceIndex: nil,
                                               flags: Int32(RTF_UP | RTF_STATIC | RTF_HOST | RTF_GATEWAY | RTF_PROTO1))
        rm.startupSweepTableForTests = { [leftover] }

        rm.setStartupSweepConfirmedForTests(false)
        rm.resetStartupSweepForTests()
        rm.removeRoutesBatchOverrideForTests = { dests in (0, dests.count, dests, "helper not ready") }
        await rm.startupSweepIfNeeded(desired: [])
        XCTAssertFalse(rm.startupSweepConfirmed)

        rm.resetStartupSweepForTests()
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in removed += dests; return (dests.count, 0, [], nil) }
        await rm.startupSweepIfNeeded(desired: [])
        XCTAssertEqual(removed, ["9.9.9.11"])
        XCTAssertTrue(rm.startupSweepConfirmed)

        rm.setStartupSweepConfirmedForTests(false)
        rm.resetStartupSweepForTests()
        rm.startupSweepTableForTests = { [] }
        await rm.startupSweepIfNeeded(desired: [])
        XCTAssertTrue(rm.startupSweepConfirmed, "nothing left over is a confirmed sweep")
    }
}
