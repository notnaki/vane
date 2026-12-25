import XCTest
@testable import vane
@testable import VaneLiveFolders

final class LiveFolderPresentationTests: XCTestCase {
    private let url = "https://github.com/notnaki/vane/pull/195"

    func testSearchAuthorAppearsWithoutAnOpenBadge() throws {
        let data = Data(#"{"items":[{"html_url":"https://github.com/notnaki/vane/pull/195","title":"Show rounded placeholders","number":195,"draft":false,"user":{"login":"notnaki"}}]}"#.utf8)
        let prs = try XCTUnwrap(GitHub.decode(data))
        let row = try XCTUnwrap(GitHub.presentation(prs, goodbyes: [], previous: [:], details: [:])[url])
        XCTAssertEqual(row.subtitle, "notnaki")
        XCTAssertEqual(row.state, .open)
    }

    func testASearchCutShortIsKnown() {
        XCTAssertTrue(GitHub.incomplete(Data(#"{"total_count":2,"incomplete_results":true,"items":[]}"#.utf8)))
        XCTAssertFalse(GitHub.incomplete(Data(#"{"total_count":0,"incomplete_results":false,"items":[]}"#.utf8)))
        XCTAssertFalse(GitHub.incomplete(Data("<html>".utf8)))
    }

    func testOnlyPullRequestPagesBecomeRows() throws {
        let data = Data(#"{"items":[{"html_url":"javascript:alert(1)","title":"x","number":1},{"html_url":"https://evil.example/a/b/pull/2","title":"y","number":2},{"html_url":"https://github.com/notnaki/vane/pull/195","title":"z","number":195}]}"#.utf8)
        XCTAssertEqual(try XCTUnwrap(GitHub.decode(data)).map(\.url), [url])
    }

    func testMergedAndUnmergedClosedPRsAreDistinct() throws {
        let merged = try XCTUnwrap(GitHub.detail(Data(#"{"state":"closed","merged":true,"merged_at":"2026-10-02T08:00:00Z","user":{"login":"notnaki"}}"#.utf8)))
        let closed = try XCTUnwrap(GitHub.detail(Data(#"{"state":"closed","merged":false,"merged_at":null,"user":{"login":"notnaki"}}"#.utf8)))
        XCTAssertEqual(merged.subtitle, "notnaki · Merged")
        XCTAssertEqual(closed.subtitle, "notnaki · Closed")
        XCTAssertEqual(GitHub.detail(Data(#"{"state":"closed","merged_at":"2026-10-02T08:00:00Z"}"#.utf8))?.state, .merged)
        XCTAssertNil(GitHub.detail(Data(#"{"message":"Not Found"}"#.utf8)))
        XCTAssertNil(GitHub.detail(Data(#"{"state":"bogus"}"#.utf8)))
    }

    func testDisappearanceDoesNotProveAMergeAndKeepsAuthor() throws {
        let previous = [url: GitHub.Row(author: "notnaki", state: .open)]
        let unknown = try XCTUnwrap(GitHub.presentation([], goodbyes: [url], previous: previous, details: [:])[url])
        XCTAssertEqual(unknown.subtitle, "notnaki")
        XCTAssertEqual(unknown.state, .unavailable)
        let stillOpen = GitHub.Row(author: "notnaki", state: .open)
        XCTAssertEqual(GitHub.presentation([], goodbyes: [url], previous: previous, details: [url: stillOpen])[url]?.subtitle, "notnaki")
        let merged = GitHub.Row(author: "", state: .merged)
        let confirmed = try XCTUnwrap(GitHub.presentation([], goodbyes: [url], previous: previous, details: [url: merged])[url])
        XCTAssertEqual(confirmed.subtitle, "notnaki · Merged")
        XCTAssertEqual(GitHub.presentation([], goodbyes: [url], previous: [url: confirmed], details: [:])[url], confirmed)
    }

    func testBrowsedPRKeepsMetadataDuringGoodbyeAndReopensCleanly() throws {
        let browsed = url + "/files"
        let rows = GitHub.presentation([], goodbyes: [browsed], previous: [url: .init(author: "notnaki", state: .open)], details: [browsed: .init(author: "notnaki", state: .merged)])
        XCTAssertEqual(rows[browsed]?.subtitle, "notnaki · Merged")
        let reopened = GitHub.PR(url: url, title: "Reopened", draft: true, repo: "notnaki/vane", number: 195, author: "notnaki")
        let fresh = GitHub.presentation([reopened], goodbyes: [], previous: rows, details: [:])
        XCTAssertNil(fresh[browsed])
        XCTAssertEqual(fresh[url]?.state, .draft)
        XCTAssertEqual(fresh[url]?.subtitle, "notnaki")
        XCTAssertTrue(GitHub.presentation([], goodbyes: [], previous: rows, details: [:]).isEmpty)
    }

    func testHeldClosedPRIsRecheckedBecauseItCanReopenAndMerge() {
        let closed = [url: GitHub.Row(author: "notnaki", state: .closed)]
        XCTAssertEqual(GitHub.detailRows(have: [url], found: [], previous: closed), [url])
        let merged = [url: GitHub.Row(author: "notnaki", state: .merged)]
        XCTAssertTrue(GitHub.detailRows(have: [url], found: [], previous: merged).isEmpty)
        XCTAssertTrue(GitHub.detailRows(have: [url + "/files"], found: [url], previous: closed).isEmpty)
    }

    func testDetailRequestsUseOnlyTrustedPRPaths() {
        XCTAssertEqual(GitHub.detailURL(url + "/files")?.absoluteString, "https://api.github.com/repos/notnaki/vane/pulls/195")
        // Issues folders: an issue page is a trusted path too.
        XCTAssertEqual(GitHub.detailURL("https://github.com/notnaki/vane/issues/195")?.absoluteString,
                       "https://api.github.com/repos/notnaki/vane/issues/195")
        for bad in ["https://evil.test/notnaki/vane/pull/195", "http://github.com/notnaki/vane/pull/195", "https://github.com@evil.test/notnaki/vane/pull/195", "https://user@github.com/notnaki/vane/pull/195", "https://github.com/notnaki/vane/pull/0", "https://github.com/notnaki/vane/issues/0", "https://github.com/notnaki/vane/commits/195"] {
            XCTAssertNil(GitHub.detailURL(bad), bad)
        }
    }
}


@MainActor final class LiveFolderArrivalTests: XCTestCase {
    func testCollapsedFolderShowsOnlyArrivalsUntilOpened() throws {
        try withFixture { store, live, folder in
            receive([1], live: live, folder: folder)
            store.pins.toggle(folder: folder.id)
            XCTAssertTrue(store.pins.folder(folder.id)!.collapsed)
            receive([2, 1], live: live, folder: folder)
            let arrival = try XCTUnwrap(store.tabs.first { store.rowURL($0.id.uuidString)?.hasSuffix("/2") == true })
            XCTAssertEqual(store.pins.visible.map(\.id), [folder.id.uuidString, arrival.id.uuidString])
            XCTAssertEqual(store.pins.visible.map(\.depth), [0, 1])
            XCTAssertTrue(store.pins.folder(folder.id)!.collapsed)
            receive([3, 2, 1], live: live, folder: folder)
            XCTAssertEqual(store.pins.visible.count, 3, "Unopened arrivals accumulate")
            receive([3, 2, 1], live: live, folder: folder)
            XCTAssertEqual(store.pins.visible.count, 3, "An unchanged refresh preserves previews")
            store.pins.toggle(folder: folder.id)
            XCTAssertEqual(store.pins.visible.count, 4)
            store.pins.toggle(folder: folder.id)
            XCTAssertEqual(store.pins.visible.map(\.id), [folder.id.uuidString])
        }
    }

    func testRefreshWaitsForAFoldOrUnfoldToSettle() throws {
        try withFixture { store, live, folder in
            receive([1, 2], live: live, folder: folder)
            XCTAssertEqual(store.pins.children(of: folder.id).count, 2)
            // Mid-disclosure: a refresh that drops a row must not land yet.
            store.folderDisclosureSettles = ProcessInfo.processInfo.systemUptime + 0.2
            receive([1], live: live, folder: folder)
            XCTAssertNil(live.rows[folder.id]?.values.first { $0.state != .open },
                         "Rows and labels hold still while the folder animates")
            let settled = expectation(description: "applied after settling")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { settled.fulfill() }
            wait(for: [settled], timeout: 2)
            XCTAssertEqual(live.rows[folder.id]?.values.filter { $0.state == .unavailable }.count, 1,
                           "The same answer lands once the disclosure has settled")
        }
    }

    func testArrivalSurvivesSaveMappingButNeverLeaksThroughLocksOrAncestors() throws {
        try withFixture { store, live, folder in
            store.pins.toggle(folder: folder.id)
            receive([1], live: live, folder: folder)
            let saved = store.pins.mapped(store.rowURL)
            let restored = try JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(restored.visible.map(\.id), [folder.id.uuidString, "https://github.com/fixture/project/pull/1"])
            let adopted = TabStore.adopted(restored, opened: [
                (url: "https://github.com/fixture/project/pull/1", id: "restored-tab")
            ])
            XCTAssertEqual(adopted.children(of: folder.id), ["restored-tab"])
            XCTAssertEqual(adopted.visible.map(\.id), [folder.id.uuidString, "restored-tab"])
            store.pins.edit(folder: folder.id) { $0.requiresAuthentication = true }
            XCTAssertEqual(store.pins.visible.count, 1)
            XCTAssertEqual(store.pins.visible(unlocked: [folder.id]).count, 2)
            store.pins.edit(folder: folder.id) { $0.requiresAuthentication = false }
            var outer = Folder(name: "Outer")
            outer.collapsed = true
            store.pins.entries.insert(.init(row: .folder(outer)), at: 0)
            store.pins.entries[1].parent = outer.id
            XCTAssertEqual(store.pins.visible.map(\.id), [outer.id.uuidString])
        }
    }

    func testArrivalAdoptsAManualRowOnTheSameURLAndRefreshClosesTwins() throws {
        try withFixture { store, live, folder in
            let url = URL(string: "https://github.com/fixture/project/pull/1")!
            let manual = store.newBlankTab(focus: false, as: .pinned)
            manual.park(url: url, Parked(title: "Manually pinned"))
            store.syncShapes()
            store.pins.move(manual.id.uuidString, into: folder.id)
            store.pins.toggle(folder: folder.id)
            receive([1], live: live, folder: folder)
            XCTAssertEqual(store.pins.children(of: folder.id), [manual.id.uuidString],
                           "The search's pull request takes over the row already on it, no twin")
            XCTAssertEqual(store.pins.visible.map(\.id), [folder.id.uuidString, manual.id.uuidString])
            // A twin from elsewhere (a sync merge, a restore) goes on the next refresh.
            let twin = store.newBlankTab(focus: false, as: .pinned)
            twin.park(url: url, Parked(title: "Twin"))
            store.syncShapes()
            store.pins.move(twin.id.uuidString, into: folder.id)
            XCTAssertEqual(store.pins.children(of: folder.id).count, 2)
            receive([1], live: live, folder: folder)
            XCTAssertEqual(store.pins.children(of: folder.id), [manual.id.uuidString])
        }
    }

    func testRefreshKeepsAClosedPullRequestAnotherWindowIsReading() throws {
        try withFixture { store, live, folder in
            receive([1], live: live, folder: folder)
            let row = try XCTUnwrap(store.tabs.first)
            let peer = TabStore(profileID: store.profileID, space: store.currentSpace, session: [])
            peer.sharingReady = false
            defer { TabStore.all.removeAll { $0 === peer } }
            peer.tabs = [row]
            peer.current = row.id
            store.current = nil
            for _ in 0..<5 { receive([], live: live, folder: folder) }
            XCTAssertTrue(store.tabs.contains { $0 === row })
            peer.current = nil
            MediaState.shared.asking.remove(row.id)  // the page has said that it plays no video
            for _ in 0..<5 { receive([], live: live, folder: folder) }
            XCTAssertFalse(store.tabs.contains { $0 === row }, "gone once nobody is reading it")
        }
    }

    func testARowNobodyOpenedIsNotAClosedTab() throws {
        try withFixture { store, live, folder in
            receive([1, 2], live: live, folder: folder)
            let read = try XCTUnwrap(store.tabs.first { store.rowURL($0.id.uuidString)?.hasSuffix("/2") == true })
            read.park(url: URL(string: "https://github.com/fixture/project/pull/2")!, Parked(title: "PR 2", state: Data([1])))
            for _ in 0..<2 { receive([], live: live, folder: folder) }
            XCTAssertTrue(store.tabs.isEmpty)
            XCTAssertEqual(ClosedTabs.stack.filter { $0.profileID == store.profileID }.map(\.url.lastPathComponent), ["2"])
            ClosedTabs.forget(profileID: store.profileID)
        }
    }

    func testRefreshKeepsAClosedPullRequestInACall() throws {
        try withFixture { store, live, folder in
            receive([1], live: live, folder: folder)
            let row = try XCTUnwrap(store.tabs.first)
            row.inMeetCall = true
            for _ in 0..<4 { receive([], live: live, folder: folder) }
            XCTAssertTrue(store.tabs.contains { $0 === row })
            row.inMeetCall = false
            for _ in 0..<2 { receive([], live: live, folder: folder) }
            XCTAssertFalse(store.tabs.contains { $0 === row })
        }
    }

    func testALockedFolderTakesItsClosedRowsOnceUnlocked() throws {
        try withFixture { store, live, folder in
            store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
            receive([1, 2], live: live, folder: folder)
            store.pins.edit(folder: folder.id) { $0.requiresAuthentication = true }
            XCTAssertTrue(store.isFolderLocked(folder.id))
            for _ in 0..<4 { receive([2], live: live, folder: folder) }
            XCTAssertEqual(store.pins.children(of: folder.id).count, 2)
            store.folderAuthentication.unlock(folder.id, profile: store.profileID, reason: "") { _ in }
            store.folderDisclosureSettles = 0
            for _ in 0..<2 { receive([2], live: live, folder: folder) }
            XCTAssertEqual(store.pins.children(of: folder.id).compactMap(store.rowURL),
                           ["https://github.com/fixture/project/pull/2"])
        }
    }

    private func receive(_ numbers: [Int], live: LiveFolders, folder: Folder) {
        live.receive(.success(numbers.map {
            GitHub.PR(url: "https://github.com/fixture/project/pull/\($0)", title: "PR \($0)",
                      draft: false, repo: "fixture/project", number: $0, author: "fixture")
        }), for: folder.id, token: "fixture-token")
    }

    private func withFixture(_ body: (TabStore, LiveFolders, Folder) throws -> Void) throws {
        TestEnvironment.prepare()
        let profile = UUID()
        let space = Space(name: "Work", profileID: profile)
        let store = TabStore(profileID: profile, space: space, session: [])
        let live = LiveFolders(profileID: profile,
            readCredential: { .found(account: "fixture", password: "fixture-token") })
        defer {
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            LiveFolders.forget(profile)
            Store.forget(profile)
        }
        let folder = Folder(name: "Pull Requests", live: .github(GitHubQuery()))
        store.pins = Pins(entries: [.init(row: .folder(folder))])
        try body(store, live, folder)
    }

    /// A refresh renames the rows the folder made (rows saved before that was recorded
    /// included), and never one the user dragged in.
    @MainActor func testRefreshRenamesOnlyTheRowsTheFolderMade() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        let url = "https://github.com/notnaki/vane/pull/195", mine = "https://github.com/notnaki/vane/pull/2"
        let made = store.newBlankTab(focus: false, as: .pinned), dragged = store.newBlankTab(focus: false, as: .pinned)
        made.park(url: URL(string: url)!, Parked(title: "Old name"))
        dragged.park(url: URL(string: mine)!, Parked(title: "My page"))
        let folder = Folder(name: "PRs", live: .github(GitHubQuery()), owned: [url, mine])
        store.pins = Pins(entries: [.init(row: .folder(folder)),
                                   .init(row: .tab(made.id.uuidString), parent: folder.id),
                                   .init(row: .tab(dragged.id.uuidString), parent: folder.id)])
        var plan = GitHub.Plan()
        plan.order = [url, mine]
        plan.titles = [url: "Old name", mine: "Source name"]
        store.applyLive(plan, to: folder.id)
        plan.titles = [url: "New name", mine: "Source name 2"]
        store.applyLive(plan, to: folder.id)
        XCTAssertEqual(made.title, "New name")
        XCTAssertEqual(dragged.title, "My page")
    }
}
