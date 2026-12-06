import AppKit
import XCTest
@testable import vane

@MainActor final class BrowserWindowTitleTests: XCTestCase {
    private var windows: [NSWindow] = []
    private var profiles: [UUID] = []
    private var server: CompatibilityServer!
    private var oldHTTPS = false
    private var oldPageTitlePreference: Any?

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        oldHTTPS = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        oldPageTitlePreference = UserDefaults.vane.object(forKey: "pageTitlesInWindows")
        UserDefaults.vane.removeObject(forKey: "pageTitlesInWindows")
        server = try CompatibilityServer()
        try await compatibilityWait { self.server.port != nil }
    }

    override func tearDown() async throws {
        for window in windows {
            window.close()
            window.contentView = nil
        }
        windows = []
        try await NativeFixtureProfileCleanup.release(Set(profiles))
        for id in profiles { _ = ProfileManager.shared.delete(id) }
        profiles = []
        server.stop()
        server = nil
        HTTPSOnly.enabled = oldHTTPS
        UserDefaults.vane.set(oldPageTitlePreference, forKey: "pageTitlesInWindows")
    }

    private func profile(_ name: String) -> Profile {
        let made = ProfileManager.shared.create(name: name)
        profiles.append(made.id)
        return made
    }

    private func browser(profile: Profile? = nil, isPrivate: Bool = false) throws -> TabStore {
        let made = Windows.open(isPrivate: isPrivate, profile: profile, focus: false, session: [])
        windows.append(try XCTUnwrap(made.window))
        return made
    }

    private func load(_ path: String, in tab: Tab) async throws {
        let url = try server.url(path)
        tab.navigate(to: url)
        // WebKit clears isLoading before didFinish republishes the title. Admit
        // Vane's owned navigation completion before tests mutate the model title.
        try await compatibilityWait { !tab.web.isLoading && !tab.loading && tab.web.url == url && tab.title == "Page \(path)" }
    }

    private func title(_ expected: String, in store: TabStore,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        // Pump SwiftUI updates before asserting the externally visible AppKit title.
        try await Task.sleep(for: .milliseconds(20))
        let deadline = Date.now.addingTimeInterval(2)
        while store.window?.title != expected, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.window?.title, expected, file: file, line: line)
    }

    func testBlankAndEmptyTitlesUseGenericWindowTitleWithoutExposingURL() async throws {
        let store = try browser(profile: profile("Work"))
        try await title("Vane — Work", in: store)
        let tab = store.newBlankTab()
        tab.title = "New Tab"
        try await title("Vane — Work", in: store)
        try await load("/secret?token=hidden", in: tab)
        tab.title = "  \n  "
        try await title("Vane — Work", in: store)
    }

    func testLittleWindowKeepsPageTitleAndPrivateLittleWindowStaysGeneric() async throws {
        let regular = LittleArc.open(nil, profileID: profile("Little").id)
        windows.append(try XCTUnwrap(regular.window))
        let tab = regular.newBlankTab()
        regular.palette = nil
        try await load("/little", in: tab)
        try await title("Page /little", in: regular)
        let secret = LittleArc.open(nil, isPrivate: true)
        windows.append(try XCTUnwrap(secret.window))
        let privateTab = secret.newBlankTab()
        secret.palette = nil
        try await load("/little-private", in: privateTab)
        try await title("Little Vane — Incognito", in: secret)
        privateTab.title = "Private little account"
        try await title("Little Vane — Incognito", in: secret)
    }

    func testOptOutImmediatelyRemovesPageTitlesAndStaysOffAcrossTabChanges() async throws {
        let store = try browser(profile: profile("Work"))
        let first = store.newBlankTab()
        try await load("/login", in: first)
        try await title("Page /login — Vane — Work", in: store)
        UserDefaults.vane.set(false, forKey: "pageTitlesInWindows")
        try await title("Vane — Work", in: store)
        let second = store.newBlankTab()
        try await load("/account", in: second)
        try await title("Vane — Work", in: store)
        UserDefaults.vane.set(true, forKey: "pageTitlesInWindows")
        try await title("Page /account — Vane — Work", in: store)
    }

    func testPrivateWindowNeverPublishesPageTitleOrURL() async throws {
        let store = try browser(isPrivate: true)
        let tab = store.newBlankTab()
        try await load("/private", in: tab)
        try await title("Vane — Incognito", in: store)
        _ = try await tab.web.evaluateJavaScript("document.title = 'Private account'")
        try await compatibilityWait { tab.title == "Private account" }
        try await title("Vane — Incognito", in: store)
        store.close(tab.id)
        try await title("Vane — Incognito", in: store)
    }
}
