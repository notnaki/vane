import AppKit
import XCTest
@testable import vane

@MainActor final class StashedSpaceMetadataRaceTests: XCTestCase {
    private func fixture() async throws -> (TabStore, Space, vane.Tab, URL, [String: Parked]) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = UUID(), url = URL(string: "https://stash-metadata.invalid/page")!
        let hidden = Space(name: "Hidden", profileID: profile, tabURLs: [url], pinnedTabURLs: [], colorHex: "#224466")
        let visible = Space(name: "Visible", profileID: profile)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([hidden, visible], for: profile))
        Suspension.SpaceState.registerNewProfile(profileID: profile, in: Store.directory)
        let store = TabStore(profileID: profile, space: visible, session: [])
        let tab = vane.Tab(profileID: profile)
        tab.park(url: url, Parked(title: "Live hidden"))
        store.stashes[hidden.id] = Stash(tabs: [tab], pins: Pins(),
            todayShape: Pins(entries: [.init(row: .tab(tab.id.uuidString))]), splits: [], current: tab.id,
            fingerprint: store.fingerprint(of: hidden.id))
        let original = [url.absoluteString: Parked(title: "Persisted original", state: Data("old opaque state".utf8))]
        let saved = await Suspension.SpaceState.saveAsync(original, space: hidden.id, profileID: profile, in: Store.directory)
        XCTAssertTrue(saved)
        addTeardownBlock { @MainActor in
            store.dropStashes(); SharedTabs.release(store.tabs)
            TabStore.all.removeAll { $0 === store }; Store.forget(profile)
        }
        return (store, hidden, tab, url, original)
    }

    private func awaitStagedState(_ store: TabStore, hidden: Space, url: URL) async throws {
        let deadline = Date.now.addingTimeInterval(2)
        while Suspension.SpaceState.load(space: hidden.id, profileID: store.profileID, in: Store.directory)[url.absoluteString]?.title != "Live hidden" {
            if Date.now > deadline { throw NSError(domain: "StashStageTimeout", code: 1) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A tab archived, or gone elsewhere, while its Space was hidden must not come back with a
    /// tab moved into that Space.
    func testMovingATabIntoAHiddenSpaceSavesItsLiveTabsFirst() async throws {
        let (store, hidden, tab, url, _) = try await fixture()
        let later = URL(string: "https://stash-metadata.invalid/later")!
        tab.park(url: later, Parked(title: "Navigated while hidden"))
        let moving = vane.Tab(profileID: store.profileID)
        let page = URL(string: "https://stash-metadata.invalid/moved")!
        moving.park(url: page, Parked(title: "Moved"))
        store.tabs = [moving]
        store.syncShapes()

        await Spaces.moveAsync(moving.id, to: hidden.id, as: .today, from: store)

        let saved = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id })
        XCTAssertEqual(Set(saved.tabURLs), [later, page])
        XCTAssertFalse(saved.tabURLs.contains(url))
        XCTAssertTrue(store.tabs.isEmpty)
    }

    /// `vane open --space S --background`, and closing that page again.
    func testAPageOpenedInAHiddenSpaceLeavesTheWindowWhereItIs() async throws {
        let (store, hidden, tab, url, _) = try await fixture()
        let fresh = Space(name: "Fresh", profileID: store.profileID)
        let cold = Space(name: "Cold", profileID: store.profileID, tabURLs: [url], pinnedTabURLs: [], colorHex: "#224466")
        let all = ProfileManager.shared.spaces(for: store.profileID) + [fresh, cold]
        XCTAssertTrue(ProfileManager.shared.saveSpaces(all, for: store.profileID))
        func saved(_ id: UUID) -> [URL] { ProfileManager.shared.spaces(for: store.profileID).first { $0.id == id }?.tabURLs ?? [] }
        let shown = store.currentSpaceID, page = URL(string: "https://127.0.0.1:2/opened")!
        defer { ClosedTabs.forget(profileID: store.profileID) }

        let opened = try XCTUnwrap(store.openHidden(page, in: hidden))
        XCTAssertEqual(store.currentSpaceID, shown)
        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertEqual(store.stashes[hidden.id]?.tabs.map(\.id), [tab.id, opened.id])
        XCTAssertEqual(saved(hidden.id), [url, page])

        XCTAssertTrue(store.closeHidden(opened.id))
        XCTAssertEqual(store.stashes[hidden.id]?.tabs.map(\.id), [tab.id])
        XCTAssertEqual(saved(hidden.id), [url])

        XCTAssertNotNil(store.openHidden(page, in: fresh), "An empty Space needs no visit first")
        XCTAssertEqual(saved(fresh.id), [page])
        XCTAssertNil(store.openHidden(page, in: cold), "Its tabs are only on disk")
        XCTAssertEqual(saved(cold.id), [url])
    }

    /// Relaunch trusts a closed profile's session row over the Space's saved list, and dropped
    /// a tab moved in since.
    func testATabMovedToAClosedProfileOutlivesItsOldSessionRow() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let source = ProfileManager.shared.create(name: "Move source"), target = ProfileManager.shared.create(name: "Move target")
        let from = Space(name: "From", profileID: source.id), to = Space(name: "To", profileID: target.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([from], for: source.id))
        XCTAssertTrue(ProfileManager.shared.saveSpaces([to], for: target.id))
        for id in [source.id, target.id] { Suspension.SpaceState.registerNewProfile(profileID: id, in: Store.directory) }
        let row = try XCTUnwrap(Session.encode([[.init(url: "https://move.invalid/old")]], spaces: [to.id.uuidString]))
        let file = ProfileManager.sessionURL(for: target.id, in: Store.directory)
        XCTAssertTrue(RecoverySnapshots.write(row, to: file, valid: Session.readable))
        let store = TabStore(profileID: source.id, space: from, session: [])
        addTeardownBlock { @MainActor in
            store.dropStashes(); SharedTabs.release(store.tabs)
            TabStore.all.removeAll { $0 === store }
            for id in [source.id, target.id] { _ = ProfileManager.shared.delete(id) }
        }
        let page = URL(string: "https://move.invalid/page")!, tab = vane.Tab(profileID: source.id)
        tab.park(url: page, Parked(title: "Page"))
        store.tabs = [tab]
        store.syncShapes()
        TidyTitles.rename(page, in: source.id, to: "My name")

        await Spaces.moveAsync(tab.id, to: to.id, as: .pinned, from: store)

        XCTAssertEqual(ProfileManager.shared.spaces(for: target.id).first?.pinnedTabURLs, [page])
        XCTAssertTrue(Session.decode(try Data(contentsOf: file)).isEmpty, "The old row would win at launch")
        XCTAssertEqual(TidyTitles.override(for: page, in: target.id), "My name")
    }

    func testRenameAndAppearanceSurviveBlockedStashSave() async throws {
        let (store, hidden, _, url, _) = try await fixture()
        let entered = expectation(description: "persistence lane held"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionPersistence.shared.enqueue(file: Store.directory.appendingPathComponent(UUID().uuidString)) {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5); return true
        }
        await fulfillment(of: [entered], timeout: 2)
        let operation = Task { await store.saveStashedSpaceAsync(hidden.id) }
        try await awaitStagedState(store, hidden: hidden, url: url)
        var edited = hidden
        edited.name = "Renamed in another window"
        edited.colorHex = "#aabbcc"; edited.icon = "moon"; edited.appearance = "dark"
        edited.colors = ["#aabbcc", "#ddeeff"]; edited.tint = 0.7; edited.grain = 0.1
        XCTAssertTrue(ProfileManager.shared.updateSpace(edited))
        release.signal()
        let saved = await operation.value
        XCTAssertTrue(saved)
        let latest = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id })
        XCTAssertEqual(latest, edited)
        XCTAssertEqual(store.stashes[hidden.id]?.tabs.map(\.id).count, 1)
    }

    func testLayoutChangeRejectsStaleSaveAndRepairsOriginalSidecar() async throws {
        let (store, hidden, tab, url, original) = try await fixture()
        let entered = expectation(description: "persistence lane held"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionPersistence.shared.enqueue(file: Store.directory.appendingPathComponent(UUID().uuidString)) {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5); return true
        }
        await fulfillment(of: [entered], timeout: 2)
        let operation = Task { await store.saveStashedSpaceAsync(hidden.id) }
        try await awaitStagedState(store, hidden: hidden, url: url)
        var edited = hidden
        edited.layout = TabStore.workspaceLayout(tabs: [tab], pins: Pins(), today: try XCTUnwrap(store.stashes[hidden.id]).todayShape, splits: [], selected: tab.id, profile: store.profileID)
        XCTAssertTrue(ProfileManager.shared.updateSpace(edited))
        release.signal()
        let saved = await operation.value
        XCTAssertFalse(saved)
        XCTAssertEqual(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id }, edited)
        XCTAssertEqual(store.stashes[hidden.id]?.tabs.first?.id, tab.id)
        XCTAssertEqual(Suspension.SpaceState.load(space: hidden.id, profileID: store.profileID, in: Store.directory), original)
    }

    func testRejectedStashSavePreservesNewerPeerSidecar() async throws {
        let (store, hidden, tab, url, _) = try await fixture()
        let entered = expectation(description: "persistence lane held"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionPersistence.shared.enqueue(file: Store.directory.appendingPathComponent(UUID().uuidString)) {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5); return true
        }
        await fulfillment(of: [entered], timeout: 2)
        let operation = Task { await store.saveStashedSpaceAsync(hidden.id) }
        try await awaitStagedState(store, hidden: hidden, url: url)
        var edited = hidden
        edited.layout = TabStore.workspaceLayout(tabs: [tab], pins: Pins(), today: try XCTUnwrap(store.stashes[hidden.id]).todayShape, splits: [], selected: tab.id, profile: store.profileID)
        XCTAssertTrue(ProfileManager.shared.updateSpace(edited))
        let newer = [url.absoluteString: Parked(title: "Newer peer", state: Data("new opaque state".utf8))]
        XCTAssertTrue(Suspension.SpaceState.enqueueSave(newer, space: hidden.id, profileID: store.profileID, in: Store.directory))
        release.signal()
        let saved = await operation.value
        XCTAssertFalse(saved)
        let flushed = await SessionPersistence.shared.flush()
        XCTAssertTrue(flushed)
        XCTAssertEqual(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id }, edited)
        XCTAssertEqual(store.stashes[hidden.id]?.tabs.first?.id, tab.id)
        XCTAssertEqual(Suspension.SpaceState.load(space: hidden.id, profileID: store.profileID, in: Store.directory), newer)
    }
    func testHiddenTabNavigationRejectsStaleCaptureWithoutReleasingPage() async throws {
        let (store, hidden, tab, url, original) = try await fixture()
        let entered = expectation(description: "persistence lane held"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionPersistence.shared.enqueue(file: Store.directory.appendingPathComponent(UUID().uuidString)) {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5); return true
        }
        await fulfillment(of: [entered], timeout: 2)
        let operation = Task { await store.saveStashedSpaceAsync(hidden.id) }
        try await awaitStagedState(store, hidden: hidden, url: url)
        let destination = URL(string: "https://stash-metadata.invalid/new-page")!
        tab.park(url: destination, Parked(title: "Latest hidden page", state: Data("new navigation state".utf8)))
        release.signal()
        let saved = await operation.value
        XCTAssertFalse(saved)
        XCTAssertEqual(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id }, hidden)
        XCTAssertTrue(store.stashes[hidden.id]?.tabs.first === tab)
        XCTAssertEqual(tab.currentURL, destination)
        XCTAssertEqual(tab.snapshot.state, Data("new navigation state".utf8))
        XCTAssertEqual(Suspension.SpaceState.load(space: hidden.id, profileID: store.profileID, in: Store.directory), original)
    }

    func testSameAddressNewDocumentRejectsStaleOpaqueStateCapture() async throws {
        let (store, hidden, tab, url, original) = try await fixture()
        let entered = expectation(description: "persistence lane held"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionPersistence.shared.enqueue(file: Store.directory.appendingPathComponent(UUID().uuidString)) {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5); return true
        }
        await fulfillment(of: [entered], timeout: 2)
        let operation = Task { await store.saveStashedSpaceAsync(hidden.id) }
        try await awaitStagedState(store, hidden: hidden, url: url)
        tab.readingDocumentGeneration = UUID()
        release.signal()
        let saved = await operation.value
        XCTAssertFalse(saved)
        XCTAssertEqual(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == hidden.id }, hidden)
        XCTAssertTrue(store.stashes[hidden.id]?.tabs.first === tab)
        XCTAssertEqual(tab.currentURL, url)
        XCTAssertEqual(Suspension.SpaceState.load(space: hidden.id, profileID: store.profileID, in: Store.directory), original)
    }

}
