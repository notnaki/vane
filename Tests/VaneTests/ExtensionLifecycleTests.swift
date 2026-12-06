import AppKit
import WebKit
import XCTest
@testable import vane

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
        try Data(#"{"manifest_version":3,"name":"Lifecycle Fixture","version":"1.0","description":"Runtime integration fixture","permissions":["tabs"],"options_ui":{"page":"options.html"},"commands":{"fixture":{"suggested_key":{"mac":"Command+Shift+Y"},"description":"Fixture command"}}}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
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
        try await Task.sleep(for: .milliseconds(100))
        let received = try await web.evaluateJavaScript("window.commands") as? [String]
        XCTAssertEqual(received, ["fixture"])
        let editor = NSTextView(frame: .zero)
        window.contentView?.addSubview(editor)
        window.makeFirstResponder(editor)
        XCTAssertTrue(ExtensionCommands.handle(event), "Modified extension commands must work in native login fields")
        try await Task.sleep(for: .milliseconds(100))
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
        try await Task.sleep(for: .milliseconds(100))
        let received = try await web.evaluateJavaScript("window.commands") as? [String]
        XCTAssertEqual(received, ["fixture"])
        let field = NSTextView(frame: .zero)
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        XCTAssertFalse(ExtensionCommands.handle(event))
    }

    func testOptionsActionReusesWindowAndDisabledContextCannotOpenIt() async throws {
        let (host, context, _) = try await fixture()
        try await host.webExtensionController(host.controller, openOptionsPageFor: context)
        let first = try XCTUnwrap(NSApp.windows.first { $0.title == "Lifecycle Fixture" && $0.isVisible })
        try await host.webExtensionController(host.controller, openOptionsPageFor: context)
        XCTAssertEqual(NSApp.windows.filter { $0.title == "Lifecycle Fixture" && $0.isVisible }.count, 1)
        try host.disable(folder.path)
        XCTAssertFalse(first.isVisible)
        do {
            try await host.webExtensionController(host.controller, openOptionsPageFor: context)
            XCTFail("Disabled options contexts must reject requests")
        } catch { }
    }
}
