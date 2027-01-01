import Network
import SwiftUI
import XCTest
@testable import vane

/// Shift+Return in the search bar, from the key to the page: the tab the bar makes is the one
/// the answer has to open in.
@MainActor final class InstantLinksPaletteTests: XCTestCase {
    func testShiftReturnInANewTabOpensTheAnswerInThatTab() async throws {
        try await shiftReturnOpensTheAnswer(overAPage: false)
    }

    /// Closing over a page, the bar took itself for reopened and lost what was typed: an empty "New Tab".
    func testShiftReturnOverAPageLooksUpWhatWasTyped() async throws {
        try await shiftReturnOpensTheAnswer(overAPage: true)
    }

    private func shiftReturnOpensTheAnswer(overAPage: Bool) async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let answer = URL(string: "http://127.0.0.1:2/answer")!
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        var asked: [String] = []
        CommandsHooks.topResult = { query, _, _, _ in
            asked.append(query)
            try? await Task.sleep(for: .milliseconds(600))
            return answer
        }
        let store = TabStore(profileID: UUID(), session: [])
        let page = overAPage ? store.newBlankTab() : nil
        store.palette = .newTab
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: true)   // never ordered in
        window.isReleasedWhenClosed = false
        // As in the app: the sidebar under the bar, each in a host of its own.
        let root = NSView(frame: window.frame)
        let content = BrowserHostingView(rootView: BrowserWindow(presentsPalette: false)
            .environmentObject(store).environmentObject(ProfileManager.shared))
        content.store = store
        let overlay = NSHostingView(rootView: BrowserPaletteOverlay()
            .environmentObject(store).environmentObject(ProfileManager.shared))
        for host in [content, overlay] as [NSView] { host.frame = root.bounds; root.addSubview(host) }
        window.contentView = root
        defer {
            window.contentView = nil
            for tab in store.everyTab { tab.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        window.contentView?.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
        }
        func bar() -> NSTextField? { fields(overlay).first { $0.delegate is CommandField.Coordinator } }
        for _ in 0..<250 where bar() == nil { try await Task.sleep(for: .milliseconds(20)) }
        let field = try XCTUnwrap(bar())
        let coordinator = try XCTUnwrap(field.delegate as? CommandField.Coordinator)
        field.stringValue = "swift docs"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(coordinator.parent.onKey(.shiftEnter))
        let made = try XCTUnwrap(store.active)
        XCTAssertFalse(made === page)
        // Until the answer comes the tab says what it is doing, rather than sit there as "New Tab".
        XCTAssertTrue(made.loading)
        XCTAssertEqual(made.title, "swift docs")
        XCTAssertEqual(made.address, "swift docs")
        for _ in 0..<250 where made.currentURL == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(TidyTitles.realTitle(made.title, at: made.currentURL), "the search is not the page's name")
        XCTAssertEqual(asked, ["swift docs"])
        XCTAssertEqual(store.tabs.count, overAPage ? 2 : 1)
        XCTAssertEqual(made.currentURL, answer)
    }

    /// The first page of a list opens when it is known, and a tab still showing nothing takes it
    /// even if something loaded a blank document there meanwhile.
    func testTheFirstAnswerOpensAtOnceInATabStillShowingNothing() async throws {
        TestEnvironment.prepare()
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        var release = false
        CommandsHooks.topResult = { query, _, _, _ in
            if query == "second" { while !release { try? await Task.sleep(for: .milliseconds(10)) } }
            else { try? await Task.sleep(for: .milliseconds(300)) }
            return URL(string: "http://127.0.0.1:2/\(query)")
        }
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            release = true
            for tab in store.everyTab { tab.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        let tab = store.newBlankTab()
        store.goInstant("first, second", from: tab)
        tab.web.loadHTMLString("", baseURL: nil)
        for _ in 0..<250 where tab.currentURL?.path != "/first" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tab.currentURL?.path, "/first")
        XCTAssertEqual(store.tabs.count, 1, "the second is still being looked up")
        release = true
        for _ in 0..<250 where store.tabs.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.tabs.last?.currentURL?.path, "/second")
        XCTAssertEqual(store.current, tab.id)
    }

    /// Looking at another Space when the answer comes: the tab left behind still gets its page.
    func testTheAnswerFollowsItsTabThroughASpaceSwitch() async throws {
        TestEnvironment.prepare()
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        CommandsHooks.topResult = { _, _, _, _ in
            try? await Task.sleep(for: .milliseconds(300))
            return URL(string: "http://127.0.0.1:2/answer")
        }
        let profile = ProfileManager.shared.create(name: "Instant \(UUID())")
        let home = Space(name: "Home", profileID: profile.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([home], for: profile.id))
        let store = TabStore(profileID: profile.id, space: home, session: [])
        defer {
            for tab in store.everyTab { tab.tearDown() }
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            _ = ProfileManager.shared.delete(profile.id)
        }
        let tab = store.newBlankTab()
        store.goInstant("swift docs", from: tab)
        store.switchTo(space: ProfileManager.shared.createSpace(name: "Other", in: profile.id))
        XCTAssertFalse(store.tabs.contains { $0 === tab })
        for _ in 0..<150 where tab.currentURL == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tab.currentURL?.path, "/answer")
        XCTAssertFalse(store.tabs.contains { $0.currentURL?.path == "/answer" })
    }

    func testStopAfterTheFirstPageEndsTheRestOfTheList() async throws {
        TestEnvironment.prepare()
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        CommandsHooks.topResult = { query, _, _, _ in
            if query == "second" { try? await Task.sleep(for: .milliseconds(400)) }
            return URL(string: "http://127.0.0.1:2/\(query)")
        }
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            for tab in store.everyTab { tab.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        let tab = store.newBlankTab()
        store.goInstant("first, second", from: tab)
        for _ in 0..<150 where tab.currentURL == nil { try await Task.sleep(for: .milliseconds(5)) }
        tab.stop()
        XCTAssertFalse(tab.loading)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(store.tabs.count, 1)
    }

    /// A page the user opens in the tab meanwhile stays, an internal one included. A second
    /// Shift+Return that stops the first one's load still gets the tab.
    func testOnlyAPageOpenedMeanwhileKeepsTheTab() async throws {
        TestEnvironment.prepare()
        // Accepts connections and never answers: a page that stays on its way.
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { $0.start(queue: .main) }
        listener.start(queue: .main)
        defer { listener.cancel() }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let slow = URL(string: "http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)/slow")!
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        CommandsHooks.topResult = { query, _, _, _ in
            if query == "slow" { return slow }
            try? await Task.sleep(for: .milliseconds(300))
            return URL(string: "http://127.0.0.1:2/answer")
        }
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            for tab in store.everyTab { tab.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        func answered(_ tab: vane.Tab) async throws -> Bool {
            for _ in 0..<100 where !store.tabs.contains(where: { $0.currentURL?.path == "/answer" }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            return tab.currentURL?.path == "/answer"
        }
        let again = store.newBlankTab()
        store.goInstant("slow, other", from: again)
        for _ in 0..<100 where again.existingWeb?.url != slow { try await Task.sleep(for: .milliseconds(10)) }
        store.goInstant("swift docs", from: again)
        var took = try await answered(again)
        XCTAssertTrue(took)
        store.close(again.id)

        let headed = store.newBlankTab()
        headed.web.loadHTMLString("", baseURL: nil)
        for _ in 0..<100 where headed.currentURL == nil || headed.existingWeb?.isLoading == true { try await Task.sleep(for: .milliseconds(10)) }
        store.goInstant("swift docs", from: headed)
        headed.go(slow)
        took = try await answered(headed)
        XCTAssertFalse(took)
        XCTAssertEqual(headed.existingWeb?.url, slow)
        for tab in store.tabs { store.close(tab.id) }

        let settings = store.newBlankTab()
        store.goInstant("swift docs", from: settings)
        settings.routeVanePage(.extensions)
        took = try await answered(settings)
        XCTAssertFalse(took)
    }

    func testStopEndsTheLookup() async throws {
        TestEnvironment.prepare()
        let saved = CommandsHooks.topResult
        defer { CommandsHooks.topResult = saved }
        var answered = false
        CommandsHooks.topResult = { _, _, _, _ in
            try? await Task.sleep(for: .milliseconds(200))
            answered = true
            return URL(string: "http://127.0.0.1:2/answer")
        }
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            for tab in store.everyTab { tab.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        let tab = store.newBlankTab()
        store.goInstant("swift docs", from: tab)
        XCTAssertTrue(tab.loading)
        await Task.yield()
        store.goInstant(",", from: tab)                         // nothing to look up: it only ends the first
        XCTAssertFalse(tab.loading)
        store.goInstant("swift docs", from: tab)
        tab.stop()
        XCTAssertFalse(tab.loading)
        for _ in 0..<100 where !answered { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(tab.currentURL)
        XCTAssertEqual(store.tabs.count, 1)
    }
}
