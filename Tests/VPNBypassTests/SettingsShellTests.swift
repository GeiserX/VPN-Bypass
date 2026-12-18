// SettingsShellTests.swift
// The Settings window's shell (section 3.2 B and flow fix 1 of the 6.0 rework): a sidebar that
// lists every page in every mode, pages of another mode that open read-only, a resizable
// window that reopens on the last page, and one search field in the page header of list pages.

import AppKit
import SwiftUI
import XCTest
@testable import VPNBypassCore

@MainActor
final class SettingsShellTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var window: NSWindow?
    private var savedConfig: RouteManager.Config!
    private var savedLastPage: String?

    override func setUp() async throws {
        savedConfig = rm.config
        savedLastPage = UserDefaults.standard.string(forKey: SettingsSidebar.lastPageKey)
        SettingsPageRequest.shared.page = nil
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        rm.config = savedConfig
        UserDefaults.standard.set(savedLastPage, forKey: SettingsSidebar.lastPageKey)
        SettingsPageRequest.shared.page = nil
    }

    // MARK: - The sidebar model

    func testTheSidebarListsEveryPageInThreeGroupsAfterStatus() {
        XCTAssertEqual(SettingsSidebar.groups.map(\.pages), [
            [.status],
            [.domains, .services, .apps, .rules, .routes],
            [.lookups, .logs],
            [.general, .about],
        ])
        XCTAssertEqual(SettingsSidebar.groups.map { $0.title() }, [nil, "Routing", "Insight", "App"])
        XCTAssertEqual(Set(SettingsSidebar.pages), Set(SettingsView.SettingsTab.allCases), "a page is missing from the sidebar")
    }

    /// The sidebar never changes shape: a mode only decides which pages are read-only.
    func testEachModeGreysOnlyThePagesOfAnotherMode() {
        func readOnly(_ mode: RoutingMode) -> [SettingsView.SettingsTab] {
            SettingsSidebar.pages.filter { SettingsSidebar.isReadOnly($0, in: mode) }
        }
        XCTAssertEqual(readOnly(.bypass), [.rules, .routes])
        XCTAssertEqual(readOnly(.vpnOnly), [.services, .apps, .rules, .routes])
        XCTAssertEqual(readOnly(.custom), [.domains, .services, .apps])
    }

    func testAReadOnlyPageSaysWhichModeItAppliesInAndOffersThatMode() {
        XCTAssertEqual(SettingsSidebar.readOnlyLine(.rules, in: .bypass), "Rules apply in Custom mode. You are in Bypass.")
        XCTAssertEqual(SettingsSidebar.readOnlyLine(.routes, in: .vpnOnly), "Routes apply in Custom mode. You are in VPN Only.")
        XCTAssertEqual(SettingsSidebar.readOnlyLine(.services, in: .custom), "Services apply in Bypass mode. You are in Custom.")
        XCTAssertEqual(SettingsSidebar.readOnlyLine(.domains, in: .custom),
                       "Domains apply in Bypass and VPN Only modes. You are in Custom.")
        XCTAssertNil(SettingsSidebar.readOnlyLine(.rules, in: .custom))
        XCTAssertNil(SettingsSidebar.readOnlyLine(.lookups, in: .vpnOnly))
        XCTAssertEqual(SettingsSidebar.switchTarget(for: .rules), .custom)
        XCTAssertEqual(SettingsSidebar.switchTarget(for: .services), .bypass)
        XCTAssertEqual(SettingsSidebar.switchTarget(for: .domains), .bypass)
        XCTAssertNil(SettingsSidebar.switchTarget(for: .general))
    }

    func testTheShellsWordsAreTranslated() throws {
        for language in ["es", "fr"] {
            let bundle = try lproj(language)
            // Some names read the same ("Services" in French), so the entry is checked, not the text.
            for page in SettingsView.SettingsTab.allCases {
                let key = page.name(in: .main)
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: "\u{0}", table: nil), "\u{0}", "\(language) has no \"\(key)\"")
            }
            for group in SettingsSidebar.groups {
                if let title = group.title(in: bundle) {
                    XCTAssertNotEqual(title, group.title(), "\(language): \(group.kind)")
                }
            }
            for (page, mode) in [(SettingsView.SettingsTab.rules, RoutingMode.bypass), (.routes, .bypass), (.services, .custom), (.domains, .custom), (.apps, .custom)] {
                let line = try XCTUnwrap(SettingsSidebar.readOnlyLine(page, in: mode, bundle: bundle))
                XCTAssertNotEqual(line, SettingsSidebar.readOnlyLine(page, in: mode), "\(language): \(page)")
                XCTAssertTrue(line.contains(DropdownModePicker.label(mode, in: bundle)), "\(language): \(line)")
            }
            for key in ["Switch…", "Switch to %@…", "Read-only in this mode"] {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: nil, table: nil), key, "\(language) leaves \"\(key)\" in English")
            }
        }
    }

    func testTheWindowReopensOnTheLastPage() {
        XCTAssertEqual(SettingsSidebar.restoredPage(nil), .status)
        XCTAssertEqual(SettingsSidebar.restoredPage("rules"), .rules)
        XCTAssertEqual(SettingsSidebar.restoredPage("about"), .about)
        XCTAssertEqual(SettingsSidebar.restoredPage("no such page"), .status)
    }

    func testTheSearchMatchesNamesIgnoringCaseAndAccents() {
        XCTAssertTrue(SettingsSidebar.matches("en.wikipedia.org", search: ""))
        XCTAssertTrue(SettingsSidebar.matches("en.wikipedia.org", search: "  "))
        XCTAssertTrue(SettingsSidebar.matches("en.wikipedia.org", search: "WIKI"))
        XCTAssertTrue(SettingsSidebar.matches("Télégram", search: "telegram"))
        XCTAssertFalse(SettingsSidebar.matches("Telegram", search: "zoom"))
        XCTAssertEqual(SettingsView.SettingsTab.allCases.filter(SettingsSidebar.isSearchable),
                       [.domains, .services, .apps, .rules, .routes, .lookups, .logs])
    }

    /// The System Routes rows follow the Routes search like the listener routes do.
    func testTheRoutesSearchFiltersTheSystemRoutes() {
        XCTAssertTrue(RoutesTab.shownSystemRoutes(direct: "Direct", vpn: "GlobalProtect", search: "") == (true, true))
        XCTAssertTrue(RoutesTab.shownSystemRoutes(direct: "Direct", vpn: "GlobalProtect", search: "dir") == (true, false))
        XCTAssertTrue(RoutesTab.shownSystemRoutes(direct: "Direct", vpn: "GlobalProtect", search: "GLOBAL") == (false, true))
        XCTAssertTrue(RoutesTab.shownSystemRoutes(direct: "Direct", vpn: "GlobalProtect", search: "office-proxy") == (false, false))
    }

    // MARK: - The window

    func testTheWindowIsResizableDownTo720By480() {
        let window = SettingsWindowController.makeWindow()
        self.window = window
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 720, height: 480))
        XCTAssertEqual(window.contentMaxSize.width, CGFloat(Float.greatestFiniteMagnitude), accuracy: 1)
    }

    func testThePageNameIsTheWindowTitleAndTheLastPageComesBack() {
        UserDefaults.standard.set("routes", forKey: SettingsSidebar.lastPageKey)
        let window = open()
        XCTAssertEqual(window.title, "Routes")

        SettingsPageRequest.shared.page = .logs
        settle(window)
        XCTAssertEqual(window.title, "Logs")
        XCTAssertEqual(UserDefaults.standard.string(forKey: SettingsSidebar.lastPageKey), "logs")
    }

    /// Flow fix 1: switching mode left the user on another page, because the page they were on
    /// left the toolbar. Now the page stays, read-only.
    func testChangingModeKeepsThePageOpen() {
        var config = rm.config
        config.routingMode = .bypass
        rm.config = config
        SettingsPageRequest.shared.page = .services
        let window = open()
        XCTAssertEqual(window.title, "Services")

        config.routingMode = .custom
        rm.config = config
        settle(window)
        XCTAssertEqual(window.title, "Services", "the mode change moved the window off the page")
        XCTAssertTrue(hasElement(labelled: "Switch to Bypass…", in: window), "the read-only page has no Switch… button")

        config.routingMode = .bypass
        rm.config = config
        settle(window)
        XCTAssertFalse(hasElement(labelled: "Switch to Bypass…", in: window), "the page is still read-only in its own mode")
    }

    /// ⌘F puts the cursor in the page header's search on every list page, and a click on the
    /// field reaches it.
    func testCommandFSearchesEveryListPage() throws {
        var config = rm.config
        config.routingMode = .custom
        rm.config = config
        let window = open()
        for page in SettingsView.SettingsTab.allCases {
            SettingsPageRequest.shared.page = page
            settle(window)
            window.makeFirstResponder(nil)
            press("f", in: window)
            let editor = window.firstResponder as? NSTextView
            let field = editor?.delegate as? NSTextField
            if SettingsSidebar.isSearchable(page) {
                XCTAssertEqual(field?.placeholderString, "Search \(page.name)", "\(page): ⌘F left the cursor in \(String(describing: window.firstResponder))")
            } else {
                XCTAssertNil(editor, "\(page) is not a list page but ⌘F found a field")
            }
        }

        SettingsPageRequest.shared.page = .rules
        settle(window)
        let search = try XCTUnwrap(find(in: window.contentView!) { ($0 as? NSTextField)?.placeholderString == "Search Rules" })
        let center = search.convert(NSPoint(x: search.bounds.midX, y: search.bounds.midY), to: nil)
        XCTAssertLessThan(center.y, window.contentLayoutRect.maxY, "the search field is in the title bar row")
        window.makeFirstResponder(nil)
        click(center, in: window)
        let editor = window.firstResponder as? NSTextView
        XCTAssertTrue(editor?.delegate === search, "a click on the search left the cursor in \(String(describing: window.firstResponder))")
    }

    /// No page puts the cursor in the title bar search when it opens. On a page of another
    /// mode (Rules and Routes in Bypass) every control is disabled and nothing held the focus,
    /// so a key window gave it to the first field it found: the search. Now the sidebar list
    /// holds it when the window opens and after a page change, even one that takes the focus
    /// away from a field of the page before. (A window here never becomes key, so the test
    /// checks who holds the focus, not where AppKit would have moved it.)
    func testEveryPageOpensWithTheFocusOnTheSidebarNotTheSearch() throws {
        for mode in [RoutingMode.bypass, .vpnOnly, .custom] {
            var config = rm.config
            config.routingMode = mode
            rm.config = config
            for page in SettingsView.SettingsTab.allCases {
                UserDefaults.standard.set(page.rawValue, forKey: SettingsSidebar.lastPageKey)
                let window = open()
                XCTAssertFalse(searchHasFocus(in: window), "\(mode) \(page): the window opened with the cursor in the search")
                XCTAssertTrue(sidebarHasFocus(in: window), "\(mode) \(page): the window opened with the focus on \(String(describing: window.firstResponder))")
                discard(window)
            }
        }

        var config = rm.config
        config.routingMode = .bypass
        rm.config = config
        UserDefaults.standard.set(SettingsView.SettingsTab.domains.rawValue, forKey: SettingsSidebar.lastPageKey)
        let window = open()
        for page in [SettingsView.SettingsTab.rules, .routes] {
            SettingsPageRequest.shared.page = .domains
            settle(window)
            let input = try XCTUnwrap(find(in: window.contentView!) {
                guard let field = $0 as? NSTextField else { return false }
                return field.isEditable && field.placeholderString != "Search"
            } as? NSTextField, "the Domains page has no add field")
            window.makeFirstResponder(input)
            settle(window)
            XCTAssertTrue(window.firstResponder is NSTextView, "control: the add field did not take the focus")
            SettingsPageRequest.shared.page = page
            settle(window)
            XCTAssertFalse(searchHasFocus(in: window), "\(page): opening the page put the cursor in the search")
            XCTAssertTrue(sidebarHasFocus(in: window), "\(page): the focus went to \(String(describing: window.firstResponder))")
        }
    }

    /// The page scrolls in the window's one scroll view: Services and Logs each nested a second.
    func testNoPageNestsASecondScrollView() {
        var config = rm.config
        config.routingMode = .bypass
        for i in config.services.indices.prefix(8) { config.services[i].enabled = true }
        rm.config = config
        rm.log(.info, "A line for the Logs page")
        let window = open()
        for page in [SettingsView.SettingsTab.services, .logs] {
            SettingsPageRequest.shared.page = page
            settle(window)
            // The sidebar has its own; the page's are right of it.
            let pageScrolls = all(in: window.contentView!) {
                guard let scroll = $0 as? NSScrollView else { return false }
                return scroll.convert(scroll.bounds, to: nil).minX >= SettingsSidebarView.width
            }
            XCTAssertEqual(pageScrolls.count, 1, "\(page) has \(pageScrolls.count) scroll views")
        }
    }

    // MARK: - Helpers

    /// Takes a window this test opened apart, so its page requests and last-page saves stop
    /// before the next test opens its own.
    private func discard(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
    }

    /// The focus is on a view inside the sidebar, not a field.
    private func sidebarHasFocus(in window: NSWindow) -> Bool {
        guard let view = window.firstResponder as? NSView, !(view is NSText), view !== window.contentView else { return false }
        return view.convert(view.bounds, to: nil).maxX <= SettingsSidebarView.width + 1
    }

    private func searchHasFocus(in window: NSWindow) -> Bool {
        let editor = window.firstResponder as? NSTextView
        return (editor?.delegate as? NSTextField)?.placeholderString == "Search"
            || (window.firstResponder as? NSTextField)?.placeholderString == "Search"
    }

    private func open() -> NSWindow {
        let window = SettingsWindowController.makeWindow()
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        self.window = window
        settle(window)
        return window
    }

    private func settle(_ window: NSWindow) {
        for _ in 0..<8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    /// A real click, through the window's own event handling, as the title bar sees it. The
    /// mouse-up is queued first: a text field tracks the mouse until it comes.
    private func click(_ point: NSPoint, in window: NSWindow) {
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        window.sendEvent(event(.leftMouseDown))
        settle(window)
    }

    private func press(_ key: String, in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: key,
                                     charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
        _ = window.performKeyEquivalent(with: event)
        settle(window)
    }

    /// SwiftUI draws its buttons itself, so they are found the way VoiceOver finds them: with
    /// an accessibility client switched on, and each getter sent by name, since SwiftUI's nodes
    /// answer them without declaring the protocol to Swift (as in UnknownVPNRenderTests).
    private func hasElement(labelled label: String, in window: NSWindow) -> Bool {
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let wasClient = (NSApplication.shared.accessibilityAttributeValue(attribute) as? Bool) ?? false
        NSApplication.shared.accessibilitySetValue(true, forAttribute: attribute)
        defer { NSApplication.shared.accessibilitySetValue(wasClient, forAttribute: attribute) }
        settle(window)
        func find(_ element: Any, depth: Int) -> Bool {
            guard depth < 80, let element = element as? NSObject else { return false }
            func get(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
            }
            if (get("accessibilityLabel") as? String) == label { return true }
            return (get("accessibilityChildren") as? [Any] ?? []).contains { find($0, depth: depth + 1) }
        }
        return find(window, depth: 0)
    }

    private func all(in view: NSView, where match: (NSView) -> Bool) -> [NSView] {
        (match(view) ? [view] : []) + view.subviews.flatMap { all(in: $0, where: match) }
    }

    private func find(in view: NSView, where match: (NSView) -> Bool) -> NSView? {
        all(in: view, where: match).first
    }

    /// A language folder from the source tree; a test run has no app bundle to take it from.
    private func lproj(_ language: String) throws -> Bundle {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(Bundle(url: root.appendingPathComponent("Sources/VPNBypassCore/Resources/\(language).lproj")))
    }
}

/// #297: opening Settings from the dropdown left the screen's menu bar on the previous app's
/// menus. An app that is already active as an accessory must give up activation (to the Dock) and
/// take it back once it is regular; any other start activates at once.
final class SettingsActivationTests: XCTestCase {
    func testAnAccessoryThatIsAlreadyActiveHandsOffThroughTheDock() {
        XCTAssertEqual(SettingsActivation.plan(wasRegular: false, isActive: true), .throughDock)
    }

    func testEveryOtherStartActivatesAtOnce() {
        XCTAssertEqual(SettingsActivation.plan(wasRegular: false, isActive: false), .direct,
                       "an inactive accessory gets the menu bar when it activates after turning regular")
        XCTAssertEqual(SettingsActivation.plan(wasRegular: true, isActive: true), .direct,
                       "an open window already has the menu bar")
        XCTAssertEqual(SettingsActivation.plan(wasRegular: true, isActive: false), .direct)
        XCTAssertEqual(SettingsActivation.dockBundleID, "com.apple.dock")
        XCTAssertLessThan(SettingsActivation.handBackDelay, 0.2, "the window is on screen; only the menus wait")
    }

    func testTheHandBackLeavesAnAppTheUserPickedInFront() {
        let own = "com.geiserx.vpn-bypass"
        XCTAssertTrue(SettingsActivation.mayTakeBack(frontmost: .app(id: "com.apple.dock"), own: own))
        XCTAssertTrue(SettingsActivation.mayTakeBack(frontmost: .app(id: own), own: own))
        XCTAssertTrue(SettingsActivation.mayTakeBack(frontmost: .none, own: own), "nothing in front: take it")
        XCTAssertFalse(SettingsActivation.mayTakeBack(frontmost: .app(id: "com.apple.Safari"), own: own))
        XCTAssertFalse(SettingsActivation.mayTakeBack(frontmost: .app(id: nil), own: own),
                       "an app without a bundle identifier the user picked keeps the front")
    }
}
