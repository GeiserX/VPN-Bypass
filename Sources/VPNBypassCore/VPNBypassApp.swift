// VPNBypassApp.swift
// VPN Bypass - macOS Menu Bar App
// Automatically routes specific domains/services around VPN.

import SwiftUI
import Network

public struct VPNBypassApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var routeManager = RouteManager.shared
    @StateObject private var notificationManager = NotificationManager.shared
    @StateObject private var launchAtLoginManager = LaunchAtLoginManager.shared
    /// SettingsView reads it; the window from SettingsWindowController is the one users see.
    @StateObject private var modeSwitch = ModeSwitchRequest()
    @StateObject private var settingsUndo = SettingsUndo()

    public init() {}

    public var body: some Scene {
        MenuBarExtra {
            MenuContent()
                .environmentObject(routeManager)
                .environmentObject(notificationManager)
                .environmentObject(launchAtLoginManager)
        } label: {
            MenuBarLabel()
                .environmentObject(routeManager)
        }
        .menuBarExtraStyle(.window)
        
        Settings {
            SettingsView()
                .environmentObject(routeManager)
                .environmentObject(notificationManager)
                .environmentObject(launchAtLoginManager)
                .environmentObject(modeSwitch)
                .environmentObject(settingsUndo)
        }
        // The app menu's Settings… (shown while the Settings window makes the app a regular
        // app) opens the same window as the gear, with its sidebar and resizable frame, instead
        // of this scene's own window.
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { SettingsWindowController.shared.show() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    private var controlServer: ControlSocketServer?
    private var networkMonitor: NWPathMonitor?
    private(set) var refreshTimer: Timer?
    private(set) var watchdogTimer: Timer?
    /// Retained so the SIGTERM/SIGINT sources stay alive for the process lifetime.
    private var terminationSignalSources: [DispatchSourceSignal] = []
    private var lastPathStatus: NWPath.Status?
    private var lastInterfaceTypes: Set<NWInterface.InterfaceType> = []
    private var lastInterfaceNames: Set<String> = []
    /// The interface at the head of `availableInterfaces` — NWPath orders that list by
    /// preference, so this is the path traffic actually takes. Tracked separately because the
    /// three signals above are all SETS or scalars that stay identical when the primary flips
    /// between two connected NICs on one subnet, which is exactly when macOS drops the routes
    /// pinned to the old one (issue #94).
    private var lastPrimaryInterface: String?
    private var networkDebounceWorkItem: DispatchWorkItem?
    private var appStartTime = Date()
    /// The executable this process was launched from, to notice when an update replaces it.
    private var launchedExecutable: AppUpdateRelauncher.FileIdentity?
    private var isRelaunchingForUpdate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard FIRST. Two processes mutating the route table at
        // once is what tore down the GlobalProtect tunnel. If another instance
        // already holds the lock, exit immediately WITHOUT the normal terminate
        // path: applicationShouldTerminate runs cleanupOnQuit(), which would
        // remove the routes owned by the instance that is actually running.
        guard SingleInstanceGuard.acquire() else {
            NSLog("VPN Bypass: another instance is already running — exiting duplicate without touching routes.")
            exit(0)
        }

        launchedExecutable = Bundle.main.executablePath.flatMap(AppUpdateRelauncher.identity(ofFileAt:))

        // Hide dock icon (menu bar only)
        NSApp.setActivationPolicy(.accessory)
        
        // Initialize NotificationManager (it sets itself as delegate)
        _ = NotificationManager.shared
        
        // Pre-warm SettingsWindowController so first click is instant
        _ = SettingsWindowController.shared

        // Follow which app is in front, so the dropdown can offer the site open in the
        // browser the user just left.
        FrontTabWatcher.shared.start()

        // Start the scripting control socket (a user-only UNIX socket; userspace,
        // so it's independent of the privileged helper and starts unconditionally).
        // Only the instance that won the single-instance lock reaches here, so it
        // is the sole owner of the socket.
        controlServer = ControlSurface.makeServer()
        do {
            try controlServer?.start()
        } catch {
            RouteManager.shared.log(.warning, "Control socket unavailable: \(error)")
        }

        // Load config and apply routes on startup
        Task { @MainActor in
            RouteManager.shared.loadConfig()
            RouteManager.shared.refreshGeoDataIfNeeded()

            // The DNS Lookups page, when the user turned it on before (off by default). It
            // waits for the helper by itself, so it starts here, before the helper check.
            DNSLookupsMonitor.shared.followConfig()

            // Ensure helper is installed, running, and at the correct version
            // BEFORE any route application. This prevents the "Setting Up" hang
            // when the helper is outdated after a Homebrew upgrade.
            let helperReady = await HelperManager.shared.ensureHelperReady()
            if !helperReady {
                RouteManager.shared.log(.error, "Helper not ready: \(HelperManager.shared.helperState.statusText). Route application skipped.")
                // This is a FIRST-RUN-reachable state, and it used to be one log line nobody
                // saw: the menu showed a green ON while nothing was enforced. Tell the user.
                NotificationManager.shared.notifyEnforcementFailed(
                    reason: String(localized: "The privileged helper is not running — no routes are being enforced. Open Settings → Status to repair it.")
                )
                // Detect VPN state for display, but skip route mutations that
                // require the helper. This clears the "Setting Up..." spinner
                // instead of hanging on it forever when the helper is absent.
                await RouteManager.shared.detectVPNStateOnly()
                // The list rules' rows: their plan, and "Not blocked" with the helper's reason
                // rather than a count the helper never confirmed.
                RouteManager.shared.requestBlockedHostsSync()
                // This network's profile, which the startup apply below would have put in use,
                // so per-app routing's first push carries this network's app list.
                await RouteManager.shared.selectNetworkProfileBeforeStartupApply()
                FlowEngineManager.shared.start(observing: RouteManager.shared)
                RouteManager.shared.appRoutes.start(observing: RouteManager.shared)
                // Proxy-route listeners are userspace and don't need the helper —
                // start them regardless so multi-route works even if the helper is down.
                await RouteManager.shared.reconcileProxyListeners()
                return
            }

            // Small delay to let network interfaces settle
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds

            // Detect VPN and apply routes on startup
            await RouteManager.shared.detectAndApplyRoutesAsync()

            // Per-app routing, when the user turned it on (off by default). It starts once the
            // startup apply put this network's profile in use, so its first push never carries
            // the app list of the profile saved last. The kernel engine does not depend on it.
            FlowEngineManager.shared.start(observing: RouteManager.shared)
            // Per-app routing by the Routes method follows the same inputs.
            RouteManager.shared.appRoutes.start(observing: RouteManager.shared)

            // Start the auto DNS refresh timer
            RouteManager.shared.startDNSRefreshTimer()
        }
        
        // Start network monitoring for changes (after a delay to avoid duplicate startup)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            self.startNetworkMonitoring()
        }
        
        // Also check periodically (every 30 seconds) as backup
        startPeriodicRefresh()
        
        // Start watchdog timer (every 12 hours) to ensure long-term stability
        startWatchdog()

        installTerminationSignalHandler()
    }

    /// The app is opened again while it runs (Finder, Spotlight, Launchpad, `open`). It has no
    /// Dock icon, and the menu bar icon can be hidden by the notch or switched off in System
    /// Settings, so this is the way back in (flow fix 8): Settings opens on Status, which says
    /// when the icon cannot be seen. A Settings window already open only comes to the front.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            MenuBarIconVisibility.shared.refresh()
            let controller = SettingsWindowController.shared
            controller.show(page: AppReopen.page(settingsShown: controller.isShown))
        }
        return false
    }

    /// Run the same teardown on SIGTERM that a normal Quit runs.
    ///
    /// `applicationShouldTerminate` is only invoked for the Quit AppleEvent / `NSApp.terminate`.
    /// It is NOT invoked for SIGTERM, which `pkill`, `killall` and launchd send; the Homebrew
    /// cask's old preflight sent it (`pkill -x VPNBypass`) on every upgrade. Because
    /// `activeRoutes` lives only in memory and nothing reconciles against the kernel, an upgrade
    /// previously left the entire route set
    /// installed but *untracked*: the replacement binary started with an empty model, so no later
    /// cleanup could ever remove them. In VPN Only that strands the bypass-all
    /// catch-alls pointing at the local gateway — every subsequent connection silently leaves the
    /// tunnel while the app reports itself healthy. That is the most likely mechanism behind the
    /// "app is on but my public IP is my real one" reports.
    ///
    /// `signal(SIGTERM, SIG_IGN)` is required: the DispatchSource only observes the signal, it does
    /// not suppress the default terminate-immediately disposition.
    ///
    /// This does not cover `kill -9` or a crash — nothing in-process can. The durable fix is a
    /// helper-side journal swept at RunAtLoad, tracked separately.
    private func installTerminationSignalHandler() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                Task { @MainActor in
                    self.beginAppShutdown()
                    // Same safety deadline as the menu-quit path — this path previously had
                    // none, so a wedged helper XPC could hold the process open indefinitely.
                    let deadline = Self.quitDeadlineSeconds()
                    DispatchQueue.main.asyncAfter(deadline: .now() + deadline) {
                        RouteManager.shared.log(.warning, "Signal teardown exceeded \(Int(deadline))s — exiting")
                        exit(0)
                    }
                    // Per-app routing's scoped default route (R12) goes with the app.
                    await FlowEngineManager.shared.removeEgressRouteForQuit()
                    await RouteManager.shared.cleanupOnQuit()
                    exit(0)
                }
            }
            source.resume()
            terminationSignalSources.append(source)
        }
    }


    /// Shared first step of BOTH quit paths — menu quit and SIGTERM/SIGINT (the latter is
    /// what `pkill` or `killall` delivers, and it previously performed none of these stops,
    /// so timers and monitors kept firing route work during teardown).
    @MainActor private func beginAppShutdown() {
        controlServer?.stop()
        networkMonitor?.cancel()
        refreshTimer?.invalidate()
        watchdogTimer?.invalidate()
        networkDebounceWorkItem?.cancel()
        RouteManager.shared.stopDNSRefreshTimer()
        RouteManager.shared.beginShutdown()
    }

    /// The teardown budget. Scales with tracked routes — but a quit that lands MID-APPLY
    /// reads a still-empty model while hundreds of routes are installing; that under-sized
    /// the budget to 8s once while 319 routes landed, so an in-flight apply floors it.
    @MainActor static func quitDeadlineSeconds() -> Double {
        if RouteManager.shared.isApplyingRoutes { return 60.0 }
        let trackedRouteCount = RouteManager.shared.activeRoutes.count
        return min(60.0, 8.0 + Double(trackedRouteCount) * 0.15)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Hide all UI immediately so quit feels instant
        NSApp.windows.forEach { $0.orderOut(nil) }

        // applicationShouldTerminate is delivered on the main thread.
        MainActor.assumeIsolated { beginAppShutdown() }

        // Clean up routes and hosts file on quit, then allow termination.
        //
        // The safety deadline has to scale with the work, not sit at a flat 8s. Teardown removes
        // one route per `/sbin/route` subprocess, and a normal config here installs 300+; at the
        // measured per-route cost that ran well past 8s, so the app replied "go ahead" and was
        // killed mid-teardown. Everything past the cut-off stayed installed — and because route
        // ownership lives only in this process's memory, the next launch started with an empty
        // model and could never remove it. In VPN Only the survivors can include the catch-alls,
        // whose own batch budget (10.5s) already exceeded the old cap on its own.
        //
        // Catch-alls are torn down first (see removeAllRoutes), so the most leak-relevant work is
        // done early; this budget is about not abandoning the remainder.
        let quitDeadline = MainActor.assumeIsolated { Self.quitDeadlineSeconds() }
        var didReply = false
        DispatchQueue.main.asyncAfter(deadline: .now() + quitDeadline) {
            guard !didReply else { return }
            didReply = true
            RouteManager.shared.log(.warning, "Quit teardown exceeded \(Int(quitDeadline))s — some routes may remain installed")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            // Per-app routing's scoped default route (R12) goes with the app.
            await FlowEngineManager.shared.removeEgressRouteForQuit()
            await RouteManager.shared.cleanupOnQuit()
            guard !didReply else { return }
            didReply = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    
    // MARK: - Network Monitoring
    
    private func startNetworkMonitoring() {
        networkMonitor = NWPathMonitor()
        
        networkMonitor?.pathUpdateHandler = { [weak self] path in
            // All access to networkDebounceWorkItem must happen on the main thread
            DispatchQueue.main.async {
                guard let self = self else { return }
                
                self.networkDebounceWorkItem?.cancel()
                
                let workItem = DispatchWorkItem { [weak self] in
                    self?.handleNetworkChange(path)
                }
                
                self.networkDebounceWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
            }
        }
        
        networkMonitor?.start(queue: DispatchQueue(label: "NetworkMonitor"))
    }
    
    private func handleNetworkChange(_ path: NWPath) {
        let statusChanged = path.status != lastPathStatus
        let interfaceTypes = Set(path.availableInterfaces.map { $0.type })
        let interfaceNames = Set(path.availableInterfaces.map { $0.name })
        let typesChanged = interfaceTypes != lastInterfaceTypes
        let namesChanged = interfaceNames != lastInterfaceNames
        let primaryInterface = path.availableInterfaces.first?.name
        let primaryChanged = primaryInterface != lastPrimaryInterface

        let isSignificantChange = statusChanged || typesChanged || namesChanged || primaryChanged
        
        if isSignificantChange {
            lastPathStatus = path.status
            lastInterfaceTypes = interfaceTypes
            lastInterfaceNames = interfaceNames
            lastPrimaryInterface = primaryInterface
            
            Task { @MainActor in
                let statusStr = path.status == .satisfied ? "connected" : "disconnected"
                let interfaceStr = interfaceNames.sorted().joined(separator: ", ")
                RouteManager.shared.log(.info, "Network change detected: \(statusStr) via \(interfaceStr)")
                RouteManager.shared.noteNetworkChange()
                FlowEngineManager.shared.networkChanged(available: path.status == .satisfied)
                
                RouteManager.shared.refreshStatus()
            }
        }
    }
    
    func startPeriodicRefresh() {
        refreshTimer = Timer.scheduledInCommonModes(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                RouteManager.shared.refreshStatus()
                self?.relaunchIfUpdatedOnDisk()
            }
        }
    }

    /// Restart into the new copy once an update has replaced this app's bundle (see
    /// AppUpdateRelauncher). Quitting goes through the normal path, so the routes this process
    /// installed are removed before the new copy starts and applies its own.
    @MainActor private func relaunchIfUpdatedOnDisk() {
        guard !isRelaunchingForUpdate, let launched = launchedExecutable,
              let executablePath = Bundle.main.executablePath else { return }
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else { return }

        let state = AppUpdateRelauncher.state(launched: launched, executablePath: executablePath) {
            AppUpdateRelauncher.bundleSignatureIsValid(atPath: bundlePath)
        }
        guard state == .replaced else { return }

        do {
            try AppUpdateRelauncher.restart(bundlePath: bundlePath)
        } catch {
            RouteManager.shared.log(.warning, "VPN Bypass was updated on disk, but the restart could not be scheduled: \(error.localizedDescription)")
            return
        }
        isRelaunchingForUpdate = true
        RouteManager.shared.log(.info, "VPN Bypass was updated on disk. Restarting to run the new version...")
    }
    
    // MARK: - Watchdog (Long-term Stability)
    
    /// Watchdog timer runs every 12 hours to ensure app stays healthy during long uptimes
    func startWatchdog() {
        let twelveHours: TimeInterval = 12 * 60 * 60  // 43200 seconds
        
        watchdogTimer = Timer.scheduledInCommonModes(withTimeInterval: twelveHours, repeats: true) { [weak self] _ in
            self?.runWatchdog()
        }
    }
    
    private func runWatchdog() {
        Task { @MainActor in
            let uptime = Date().timeIntervalSince(appStartTime)
            let uptimeHours = Int(uptime / 3600)
            let uptimeDays = uptimeHours / 24
            let remainingHours = uptimeHours % 24
            
            let uptimeStr = uptimeDays > 0 ? "\(uptimeDays)d \(remainingHours)h" : "\(uptimeHours)h"
            
            RouteManager.shared.log(.info, "🐕 Watchdog: App uptime \(uptimeStr), restarting network monitor...")
            RouteManager.shared.refreshGeoDataIfNeeded()
            
            // Restart network monitor to prevent stale state
            restartNetworkMonitor()
            
            // Force a fresh VPN detection
            await RouteManager.shared.checkVPNStatus()
            
            // Log current state
            let vpnStatus = RouteManager.shared.isVPNConnected ? "connected via \(RouteManager.shared.vpnInterface ?? "?")" : "not connected"
            let routeCount = RouteManager.shared.uniqueRouteCount
            RouteManager.shared.log(.info, "🐕 Watchdog complete: VPN \(vpnStatus), \(routeCount) active routes")
        }
    }
    
    private func restartNetworkMonitor() {
        // Cancel existing monitor
        networkMonitor?.cancel()
        networkMonitor = nil
        
        // Reset state
        lastPathStatus = nil
        lastPrimaryInterface = nil
        lastInterfaceTypes = []
        lastInterfaceNames = []
        networkDebounceWorkItem?.cancel()
        networkDebounceWorkItem = nil
        
        // Small delay then restart
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.startNetworkMonitoring()
        }
    }
}

// MARK: - Reopen and the hidden menu bar icon

/// What reopening the running app shows.
enum AppReopen {
    /// Status, unless the Settings window is already open, which keeps its page.
    static func page(settingsShown: Bool) -> SettingsView.SettingsTab? {
        settingsShown ? nil : .status
    }
}

/// Whether the menu bar icon can be seen. macOS lets users switch third-party menu bar items
/// off (System Settings > Menu Bar), and the notch hides items that do not fit, and the app
/// has no other way in. Read from the status item's window: its occlusion state says whether
/// any of it is on screen. Read on reopen and whenever that window's occlusion changes.
@MainActor
final class MenuBarIconVisibility: ObservableObject {
    static let shared = MenuBarIconVisibility()

    /// The System Settings pane that lists menu bar items (Menu Bar on macOS 26 and later,
    /// Control Center before).
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!

    /// Set from `refresh()`; the doc screenshots set it directly.
    @Published var isHidden = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow, Self.isStatusItemWindow(window) else { return }
            MainActor.assumeIsolated { MenuBarIconVisibility.shared.refresh() }
        }
    }

    func refresh() {
        let windows = NSApp.windows.filter(Self.isStatusItemWindow)
        isHidden = Self.isHidden(statusWindowsVisible: windows.map { $0.occlusionState.contains(.visible) },
                                 menuBarVisible: NSMenu.menuBarVisible() && !Self.menuBarAutoHides())
    }

    /// System Settings > Menu Bar > "Automatically hide and show the menu bar" set to Always:
    /// the bar, and every icon in it, is off screen until the pointer reaches the top edge, so
    /// an occluded status window there says nothing about the icon.
    static func menuBarAutoHides(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "_HIHideMenuBar")
    }

    /// The window AppKit puts a status item's button in.
    nonisolated static func isStatusItemWindow(_ window: NSWindow) -> Bool {
        String(describing: type(of: window)) == "NSStatusBarWindow"
    }

    /// Hidden when no part of the icon is on screen while the menu bar itself is: no status
    /// window at all (the item is switched off), or none of them visible (behind the notch).
    /// A menu bar that hides itself (full screen, or set to hide) proves nothing either way.
    static func isHidden(statusWindowsVisible: [Bool], menuBarVisible: Bool) -> Bool {
        guard menuBarVisible else { return false }
        return !statusWindowsVisible.contains(true)
    }

    nonisolated static let isUnderTests = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    func openSettings() {
        NSWorkspace.shared.open(Self.settingsURL)
    }
}

/// The line at the top of Status while the menu bar icon cannot be seen, with the System
/// Settings pane that turns it back on.
struct MenuBarIconHiddenNote: View {
    @ObservedObject private var visibility = MenuBarIconVisibility.shared

    var body: some View {
        if visibility.isHidden { note }
    }

    /// Status can open without a reopen (a notification, the dropdown's Show), so it reads the
    /// icon when it appears too. Not under tests, which have no status item and set `isHidden`
    /// themselves.
    static func refreshOnAppear() {
        if !MenuBarIconVisibility.isUnderTests { MenuBarIconVisibility.shared.refresh() }
    }

    private var note: some View {
            HStack(alignment: .center, spacing: Theme.Space.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(Theme.attention)
                    .accessibilityHidden(true)
                Text("The menu bar icon is not visible. It may be switched off in System Settings, or hidden by the notch.")
                    .font(Theme.Font.body)
                    .foregroundColor(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.s)
                Button(String(localized: "Open Menu Bar Settings…")) { visibility.openSettings() }
                    .accessibilityLabel(String(localized: "Open Menu Bar Settings…"))
            }
            .padding(Theme.Space.m)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.group).fill(Theme.bgCard))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).strokeBorder(Theme.border, lineWidth: 0.5))
            .accessibilityElement(children: .contain)
    }
}
