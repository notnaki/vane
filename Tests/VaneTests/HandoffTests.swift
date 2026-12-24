import AppKit
import XCTest
@testable import vane

@MainActor final class HandoffTests: XCTestCase {
    private func store(isPrivate: Bool = false) -> TabStore {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = UUID(), space = Space(name: "Handoff fixture", profileID: profile)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile))
        let store = TabStore(isPrivate: isPrivate, profileID: profile, space: space, session: [])
        addTeardownBlock { @MainActor in
            let tabs = store.everyTab
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
            TabStore.forgetShape(space: space.id, profileID: profile)
            Store.forget(profile)
            try? FileManager.default.removeItem(at: ProfileManager.spacesURL(for: profile, in: Store.directory))
        }
        return store
    }

    private func tab(_ url: String, in store: TabStore) -> vane.Tab {
        let tab = store.newBlankTab(focus: false, as: .today)
        tab.park(url: URL(string: url)!, Parked(title: "Page"))
        return tab
    }

    func testOnlyAnOrdinaryWebPageIsOffered() {
        let store = store()
        func offered(_ url: String) -> String? { Handoff.page(in: store, tab: tab(url, in: store))?.absoluteString }
        XCTAssertEqual(offered("https://example.test/a?b=c#d"), "https://example.test/a?b=c#d")
        XCTAssertEqual(offered("https://name:secret@example.test/a"), "https://example.test/a")
        XCTAssertNil(offered("file:///tmp/page.html"))
        XCTAssertNil(offered("about:blank"))
        XCTAssertNil(Handoff.page(in: store, tab: nil))
        let secret = self.store(isPrivate: true)
        XCTAssertNil(Handoff.page(in: secret, tab: tab("https://example.test/", in: secret)))
    }

    func testATabInALockedFolderIsNotOfferedEvenWhileUnlocked() {
        let store = store(), page = tab("https://example.test/", in: store)
        let folder = Folder(name: "Notes")
        store.todayShape = Pins(entries: [.init(row: .folder(folder)),
                                          .init(row: .tab(page.id.uuidString), parent: folder.id)])
        XCTAssertNotNil(Handoff.page(in: store, tab: page))
        store.todayShape.edit(folder: folder.id) { $0.requiresAuthentication = true }
        XCTAssertNil(Handoff.page(in: store, tab: page))
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        store.unlockFolder(folder.id)
        XCTAssertFalse(store.isTabLocked(page.id))
        XCTAssertNil(Handoff.page(in: store, tab: page))
    }

    func testAWindowOffersItsPageAndStops() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        Handoff.offer(URL(string: "https://example.test/"), from: window)
        let first = window.userActivity
        XCTAssertEqual(first?.activityType, NSUserActivityTypeBrowsingWeb)
        XCTAssertEqual(first?.webpageURL?.absoluteString, "https://example.test/")
        Handoff.offer(URL(string: "https://example.test/"), from: window)
        XCTAssertTrue(window.userActivity === first)
        Handoff.offer(nil, from: window)
        XCTAssertNil(window.userActivity)
    }

    func testAPageFromAnotherDeviceOpensLikeALinkFromAnotherApp() {
        TestEnvironment.prepare()
        var opened: [URL] = []
        let lifecycle = AppLifecycle(openURLs: { opened += $0 })
        let page = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        XCTAssertFalse(lifecycle.application(NSApplication.shared, continue: page) { _ in })
        page.webpageURL = URL(string: "https://example.test/")
        XCTAssertTrue(lifecycle.application(NSApplication.shared, continue: page) { _ in })
        let other = NSUserActivity(activityType: "test.other")
        other.webpageURL = URL(string: "https://example.test/")
        XCTAssertFalse(lifecycle.application(NSApplication.shared, continue: other) { _ in })
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/"])
    }
}
