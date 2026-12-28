import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// XCTest's command-line host cannot acquire WindowServer key focus. Only that native
/// focus bit is controlled here; NSEvent matching, profile routing, text responders,
/// controller dispatch, and JavaScript listeners all run through production APIs.
@MainActor private final class ExtensionKeyboardWindow: NSWindow {
    var keyboardFocused = false
    override var isKeyWindow: Bool { keyboardFocused }
}

@MainActor final class ExtensionLifecycleTests: XCTestCase {
    private var profile: UUID!
    private var ownedProfiles = Set<UUID>()
    private var folder: URL!
    private var views: [WKWebView] = []
    private var stores: [TabStore] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        ownedProfiles.insert(profile)
        folder = Store.directory.appendingPathComponent("lifecycle-extension-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Lifecycle Fixture","version":"1.0","description":"Runtime integration fixture","permissions":["tabs"],"action":{"default_popup":"options.html"},"options_ui":{"page":"options.html"},"commands":{"fixture":{"suggested_key":{"mac":"Command+Shift+Y"},"description":"Fixture command"}}}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<title>Lifecycle fixture</title>".utf8).write(to: folder.appendingPathComponent("options.html"))
    }

    override func tearDown() async throws {
        views.forEach { $0.stopLoading() }; views.removeAll()
        ExtensionHost.forget(profile)
        windows.forEach { $0.orderOut(nil); $0.contentView = nil }
        for store in stores {
            if store.profileID != profile { ExtensionHost.forget(store.profileID) }
            store.window = nil
            TabStore.all.removeAll { $0 === store }
            store.everyTab.forEach { $0.tearDown() }
        }
        stores.removeAll(); windows.removeAll()
        ScopedPaths.remove(path: folder.path, from: ExtensionHost.key(for: profile))
        ExtensionConsent.remove(for: folder, profileID: profile)
        try? FileManager.default.removeItem(at: folder)
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    private func fixture() async throws -> (ExtensionHost, WKWebExtensionContext, WKWebView) {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: try XCTUnwrap(context.webViewConfiguration))
        views.append(web)
        web.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
        let deadline = ContinuousClock.now + .seconds(10)
        while web.isLoading || web.title != "Lifecycle fixture" {
            if ContinuousClock.now >= deadline { throw ExtensionHost.Failure("Timed out loading lifecycle fixture") }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await web.evaluateJavaScript("window.events = []; for (const type of ['onMoved','onHighlighted','onRemoved','onActivated']) browser.tabs[type].addListener((...args) => window.events.push({type,args}));")
        return (host, context, web)
    }

    private func browser() -> TabStore {
        let store = TabStore(profileID: profile, session: [])
        let window = ExtensionKeyboardWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: window.contentLayoutRect)
        store.window = window
        stores.append(store); windows.append(window)
        return store
    }

    private func anchoredPopup() async throws -> (ExtensionWindowPresentation, NSWindow, NSView) {
        let (_, context, _) = try await fixture()
        let store = browser()
        let parent = try XCTUnwrap(store.window)
        let button = AnchorView(frame: NSRect(x: 25, y: 30, width: 40, height: 28))
        button.placement = .below
        parent.contentView?.addSubview(button)
        let anchor = try XCTUnwrap(ExtensionHost.PopupAnchor(button, owner: parent))
        let action = try XCTUnwrap(context.action(for: nil))
        let popup = ExtensionWindowPresentation(web: WKWebView(), context: context, action: action,
                                                parentStore: store, parentTab: nil, title: "Test", anchor: anchor) { _ in }
        XCTAssertTrue(popup.usesActionAnchor)
        return (popup, parent, button)
    }

    private func click(_ button: NSView, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    private func key(_ value: String, code: UInt16, in window: NSWindow,
                     modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code))
    }

    func testAnchoredPopupConsumesRepeatClickAndCloses() async throws {
        let (popup, parent, button) = try await anchoredPopup()
        defer { popup.close() }
        XCTAssertTrue(popup.dismissAction(for: try click(button, in: parent)))
        XCTAssertTrue(popup.isClosed)
    }

    func testAnchoredPopupConsumesEscapeAndCloses() async throws {
        let (popup, parent, _) = try await anchoredPopup()
        defer { popup.close() }
        XCTAssertFalse(popup.dismissAction(for: try key("\u{1B}", code: 53, in: parent)))
        XCTAssertTrue(popup.dismissAction(for: try key("\u{1B}", code: 53, in: popup.window)))
        XCTAssertTrue(popup.isClosed)
    }

    func testAnchoredPopupStaysOpenWhileNativeSheetOwnsInput() async throws {
        let (popup, parent, button) = try await anchoredPopup()
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        defer { popup.close(); sheet.close() }
        popup.window.beginSheet(sheet, completionHandler: nil)
        defer { popup.window.endSheet(sheet) }
        XCTAssertTrue(popup.window.attachedSheet === sheet)
        XCTAssertFalse(popup.dismissAction(for: try click(button, in: parent)))
        XCTAssertFalse(popup.dismissAction(for: try key("\u{1B}", code: 53, in: popup.window)))
        XCTAssertFalse(popup.isClosed)
    }

    func testCloseShortcutsCloseAnchoredPopupRatherThanUnderlyingTabOrWindow() async throws {
        for modifiers: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
            let (popup, parent, _) = try await anchoredPopup()
            defer { popup.close() }
            let store = try XCTUnwrap(popup.parentStore)
            let tab = store.newBlankTab()
            XCTAssertTrue(Keybindings.handle(try key(modifiers.contains(.shift) ? "W" : "w",
                                                     code: 13, in: popup.window, modifiers: modifiers)))
            XCTAssertTrue(popup.isClosed)
            XCTAssertTrue(store.window === parent)
            XCTAssertTrue(store.tabs.contains { $0.id == tab.id })
        }
    }

    func testAnActionPopupClosesWhenAnotherTabComesForward() async throws {
        let (host, context, _) = try await fixture()
        let store = browser(), tab = store.newBlankTab()
        host.sync()
        let popup = ExtensionWindowPresentation(web: WKWebView(), context: context, action: try XCTUnwrap(context.action(for: nil)),
                                                parentStore: store, parentTab: tab, title: "Test") { _ in }
        host.actionWindows[ExtensionHost.ActionKey(context, tab)] = popup
        defer { popup.close(); host.actionWindows.removeAll() }
        _ = store.newBlankTab(focus: false)
        host.sync()
        XCTAssertFalse(popup.isClosed, "a tab opened behind it leaves it")
        _ = store.newBlankTab()
        host.sync()
        XCTAssertTrue(popup.isClosed)
    }

    /// Runs `change`, lets its events arrive, and returns them.
    private func events(_ web: WKWebView, _ host: ExtensionHost, after change: () -> Void) async throws -> [[String: Any]] {
        /// Until events have come (at most 10 s), then until they stop.
        func settle(expecting: Bool) async throws {
            var last = -1
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(200))
                let count = try await web.evaluateJavaScript("window.events.length") as? Int ?? 0
                if count == last, count > 0 || !expecting { return }
                last = count
            }
        }
        host.sync()
        try await settle(expecting: false)
        _ = try await web.evaluateJavaScript("window.events = []; 0")
        change()
        host.sync()
        try await settle(expecting: true)
        let json = try await web.evaluateJavaScript("JSON.stringify(window.events)") as? String
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(json).utf8)) as? [[String: Any]])
    }

    func testTabEventsNameOnlyWhatChanged() async throws {
        let (host, context, web) = try await fixture()
        // Without this WebKit asks for each tab's site, in an alert nobody answers here.
        context.setPermissionStatus(.grantedExplicitly, for: try XCTUnwrap(WKWebExtension.MatchPattern(string: "<all_urls>")))
        _ = try await web.evaluateJavaScript("browser.tabs.onUpdated.addListener((...args) => window.events.push({type:'onUpdated',args})); 0")
        let store = browser()
        _ = store.newBlankTab()
        let tabs = (0..<4).map { index -> vane.Tab in
            let tab = store.newBlankTab(focus: false)
            tab.park(url: URL(string: "https://events.invalid/\(index)")!, Parked(title: "Page \(index)"))
            return tab
        }
        func changes(_ events: [[String: Any]]) -> [Set<String>] {
            events.filter { $0["type"] as? String == "onUpdated" }
                .compactMap { ($0["args"] as? [Any])?.dropFirst().first as? [String: Any] }.map { Set($0.keys) }
        }
        let titled = try await events(web, host) {
            tabs[3].park(url: URL(string: "https://events.invalid/3")!, Parked(title: "(1) Page 3"))
        }
        XCTAssertEqual(changes(titled), [["title"]], "a new title is not a navigation")

        let pinned = try await events(web, host) { store.move(tabs[1].id, to: .pinned) }
        XCTAssertTrue(changes(pinned).contains(["pinned"]))
        XCTAssertEqual(pinned.filter { $0["type"] as? String == "onMoved" }.count, 1, "only the pinned tab moved")
        let counts = try await web.callAsyncJavaScript(
            "return [(await browser.tabs.query({pinned:true})).length, (await browser.tabs.query({pinned:false})).length]",
            arguments: [:], in: nil, contentWorld: .page) as? [Int]
        XCTAssertEqual(counts, [1, 4], "a pinned row must not pass for an ordinary tab")

        let closed = try await events(web, host) { store.close(tabs[0].id) }
        XCTAssertEqual(closed.compactMap { $0["type"] as? String }.filter { $0 != "onUpdated" }, ["onRemoved"],
                       "the tabs after a closed one have not moved")
    }

    func testMutingThroughTheTabsAPIDoesNotWakeASleepingTab() async throws {
        let (host, context, web) = try await fixture()
        // Without this WebKit asks for each tab's site, in an alert nobody answers here.
        context.setPermissionStatus(.grantedExplicitly, for: try XCTUnwrap(WKWebExtension.MatchPattern(string: "<all_urls>")))
        let store = browser()
        _ = store.newBlankTab()
        let tab = store.newBlankTab(focus: false)
        tab.park(url: URL(string: "https://events.invalid/quiet")!, Parked(title: "Quiet"))
        host.sync()
        let muted = try await web.callAsyncJavaScript(
            "const [tab] = await browser.tabs.query({title:'Quiet'}); await browser.tabs.update(tab.id, {muted:true}); return (await browser.tabs.get(tab.id)).mutedInfo.muted",
            arguments: [:], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(muted, true)
        XCTAssertTrue(TabAudio.isMuted(tab))
        XCTAssertNil(tab.existingWeb)
    }

    func testCommandEventReachesOnlyEnabledOriginatingProfileIncludingTextEntry() async throws {
        let (host, context, web) = try await fixture()
        let store = browser()
        _ = store.newBlankTab()
        let window = try XCTUnwrap(store.window)
        window.makeKeyAndOrderFront(nil)
        (window as? ExtensionKeyboardWindow)?.keyboardFocused = true
        _ = try await web.evaluateJavaScript("window.commands=[]; browser.commands.onCommand.addListener(name => window.commands.push(name));")
        let command = try XCTUnwrap(context.commands.first { $0.id == "fixture" })
        XCTAssertEqual(command.activationKey?.lowercased(), "y")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "Y", charactersIgnoringModifiers: "Y", isARepeat: false, keyCode: 16))
        XCTAssertTrue(ExtensionCommands.handle(event), "A registered extension shortcut must execute")
        try await compatibilityWait { try await web.evaluateJavaScript("window.commands.length") as? Int == 1 }
        let received = try await web.evaluateJavaScript("window.commands") as? [String]
        XCTAssertEqual(received, ["fixture"])
        let editor = NSTextView(frame: .zero)
        window.contentView?.addSubview(editor)
        window.makeFirstResponder(editor)
        XCTAssertTrue(ExtensionCommands.handle(event), "Modified extension commands must work in native login fields")
        try await compatibilityWait { try await web.evaluateJavaScript("window.commands.length") as? Int == 2 }
        let editorReceived = try await web.evaluateJavaScript("window.commands") as? [String]
        XCTAssertEqual(editorReceived, ["fixture", "fixture"])
        window.makeFirstResponder(window.contentView)
        let other = ExtensionKeyboardWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        windows.append(other)
        let otherEvent = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: other.windowNumber, context: nil, characters: "Y", charactersIgnoringModifiers: "Y", isARepeat: false, keyCode: 16))
        XCTAssertFalse(ExtensionCommands.handle(otherEvent), "A non-browser window cannot trigger commands in another window")
        (window as? ExtensionKeyboardWindow)?.keyboardFocused = false
        other.makeKeyAndOrderFront(nil)
        other.keyboardFocused = true
        XCTAssertFalse(ExtensionCommands.handle(event), "An event from an inactive browser must not act on the focused window")
        let otherProfile = UUID()
        ownedProfiles.insert(otherProfile)
        let otherStore = TabStore(profileID: otherProfile, session: [])
        otherStore.window = other
        _ = otherStore.newBlankTab()
        stores.append(otherStore)
        XCTAssertFalse(ExtensionCommands.handle(otherEvent), "A browser in another profile must not dispatch this profile’s extension command")
        other.keyboardFocused = false
        window.makeKeyAndOrderFront(nil)
        (window as? ExtensionKeyboardWindow)?.keyboardFocused = true
        try host.disable(folder.path)
        XCTAssertFalse(ExtensionCommands.handle(event), "Disabled contexts cannot receive commands")
    }

    func testOptionShortcutUsesWebKitMatchingWhileProtectingTextEntry() async throws {
        let (_, context, web) = try await fixture()
        let store = browser()
        _ = store.newBlankTab()
        let window = try XCTUnwrap(store.window as? ExtensionKeyboardWindow)
        window.keyboardFocused = true
        let command = try XCTUnwrap(context.commands.first { $0.id == "fixture" })
        command.activationKey = "k"
        command.modifierFlags = [.option, .shift]
        _ = try await web.evaluateJavaScript("window.commands=[]; browser.commands.onCommand.addListener(name => window.commands.push(name));")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.option, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "K", charactersIgnoringModifiers: "K", isARepeat: false, keyCode: 40))
        XCTAssertNotNil(context.command(for: event), "The public WebKit matcher accepts this shortcut")
        XCTAssertTrue(ExtensionCommands.handle(event))
        try await compatibilityWait { try await web.evaluateJavaScript("window.commands.length") as? Int == 1 }
        let received = try await web.evaluateJavaScript("window.commands") as? [String]
        XCTAssertEqual(received, ["fixture"])
        let field = NSTextView(frame: .zero)
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        XCTAssertFalse(ExtensionCommands.handle(event))
    }
}
