import XCTest
import WebKit
@testable import Vane

/// The two promises sync rests on: records go back to iCloud exactly as they came, and
/// records made here use the Mac's identities, so the Mac never sees a duplicate.
@MainActor final class LibraryTests: XCTestCase {
    func testUnknownFieldsRoundTripAndMacIdentities() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        let profile = UUID(), space = UUID()
        let macSpace = ICloudItem(category: .spaces, id: space.uuidString, profileID: profile, parentID: nil, fields: [
            "name": Data(#""Work""#.utf8), "position": Data("0".utf8), "tint": Data("0.4".utf8), "futureField": Data(#"{"a":1}"#.utf8)])
        try await library.apply([macSpace], deleted: [], enabled: library.categories)
        let captured = try await library.capture(library.categories)
        XCTAssertEqual(captured.first { $0.key == macSpace.key }, macSpace, "fields the app doesn't show must go back unchanged")
        XCTAssertEqual(library.spaces.first { $0.id == space }?.name, "Work")

        // ICloudLibraryAdapter: id = SHA-256 of "<profile UUID>|<url>", url as a JSON string.
        let url = URL(string: "https://example.com/a")!
        library.addFavourite(url, profile: profile)
        let favourite = try XCTUnwrap(library.items.values.first { $0.category == .favourites && $0.profileID == profile })
        XCTAssertEqual(favourite.id, ICloudIdentity.digest("\(profile)|https://example.com/a"))
        XCTAssertEqual(favourite.fields["url"], try JSONEncoder().encode("https://example.com/a"))

        // A theme edit writes what the Mac's Spaces.setThemeColors writes, and drops its exact palette.
        var themed = try XCTUnwrap(library.spaces.first { $0.id == space })
        themed.colors = ["#6CBAD9", "#F29BBB"]
        library.setTheme(themed)
        let edited = try XCTUnwrap(library.items[macSpace.key])
        XCTAssertEqual(edited.fields["colorHex"], try JSONEncoder().encode("#6CBAD9"))
        XCTAssertEqual(edited.fields["colors"], try JSONEncoder().encode(["#6CBAD9", "#F29BBB"]))
        XCTAssertNil(edited.fields["themePalette"])
        XCTAssertEqual(edited.fields["futureField"], macSpace.fields["futureField"])

        try await library.apply([], deleted: [macSpace], enabled: library.categories)
        XCTAssertNil(library.spaces.first { $0.id == space })
        library.remove(favourite.key)
    }

    /// Both lists are kept between redraws, so a change to the records has to reach them.
    func testBookmarksAndOpenTabsFollowTheRecords() async throws {
        let library = Library(deviceID: "device-\(UUID())"), profile = UUID()
        let bookmark = ICloudItem(category: .bookmarks, id: UUID().uuidString, profileID: profile, parentID: nil, fields: [
            "url": Data(#""https://example.com/kept""#.utf8), "title": Data(#""Kept""#.utf8)])
        let tab = RemoteTab(id: "mac|\(UUID())", deviceID: "mac-\(UUID())", deviceName: "Mac \(UUID())", profileID: profile,
                            spaceID: nil, url: URL(string: "https://example.com/open")!, title: "Open", position: 0, at: nil)
        let open = ICloudItem(category: .openTabs, id: tab.id, profileID: profile, parentID: nil, fields: try ICloudItem.encodedFields(tab))
        XCTAssertTrue(library.bookmarks(profile: profile).isEmpty)
        XCTAssertNil(library.remoteTabs.first { $0.device == tab.deviceName })
        try await library.apply([bookmark, open], deleted: [], enabled: library.categories)
        XCTAssertEqual(library.bookmarks(profile: profile).first?.links.map(\.title), ["Kept"])
        XCTAssertEqual(library.remoteTabs.first { $0.device == tab.deviceName }?.tabs, [tab])
        try await library.apply([], deleted: [bookmark, open], enabled: library.categories)
        XCTAssertTrue(library.bookmarks(profile: profile).isEmpty)
        XCTAssertNil(library.remoteTabs.first { $0.device == tab.deviceName })
    }

    /// Incognito tabs never reach iCloud, history or the saved session.
    func testIncognitoLeavesNothing() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        XCTAssertNil(library.publishingProfile(for: SpaceRow.incognito.id), "Incognito tabs must not be published as open tabs")
        let browser = Browser()
        let before = browser.history.count
        browser.switchSpace(SpaceRow.incognito.id)
        browser.open(URL(string: "https://example.com/secret")!)
        let tab = try XCTUnwrap(browser.selected)
        XCTAssertTrue(tab.isPrivate)
        tab.onChange()
        XCTAssertEqual(browser.history.count, before)
        browser.flush(wait: true)
        let saved = try JSONDecoder().decode([Tab.Saved].self, from: Data(contentsOf: Store.directory.appending(path: "tabs.json")))
        XCTAssertFalse(saved.contains { $0.id == tab.id })
        browser.close(tab)
    }

    /// A write that failed (a full disk) is made again at the next one, not forgotten.
    func testWhatDidNotReachTheDiskIsSavedLater() async throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        browser.open(URL(string: "https://example.com/unsaved-\(UUID())")!)
        let tab = try XCTUnwrap(browser.selected)
        defer { browser.close(tab); browser.flush(wait: true) }
        let file = Store.directory.appending(path: "tabs.json")
        try? FileManager.default.removeItem(at: file)
        // A folder in the file's place can't be written over.
        try FileManager.default.createDirectory(at: file.appending(path: "in the way"), withIntermediateDirectories: true)
        browser.flush(wait: true)
        try FileManager.default.removeItem(at: file)
        // The failure is noted on the main actor, ahead of this.
        await Task { @MainActor in }.value
        browser.flush(wait: true)
        let saved = try JSONDecoder().decode([Tab.Saved].self, from: Data(contentsOf: file))
        XCTAssertTrue(saved.contains { $0.id == tab.id })
    }

    /// Idle tabs move to the archive; the tab on screen and ones opened from a pinned tab stay.
    func testIdleTabsArchive() throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        let idle = URL(string: "https://example.com/idle-\(UUID())")!
        let pinned = URL(string: "https://example.com/pinned-\(UUID())")!
        browser.open(idle)
        let old = try XCTUnwrap(browser.selected)
        browser.open(pinned, home: pinned)
        let kept = try XCTUnwrap(browser.selected)
        browser.open(URL(string: "https://example.com/current")!)
        let current = try XCTUnwrap(browser.selected)
        // Tabs restored from earlier runs count as long idle too.
        browser.spaceTabs.forEach { $0.active = .distantPast }
        kept.active = Date(timeIntervalSinceNow: -100_000)
        XCTAssertEqual(browser.previous?.id, kept.id, "the most recently seen other tab")
        browser.archiveIdle()
        XCTAssertFalse(browser.tabs.contains { $0.id == old.id })
        XCTAssertTrue(browser.tabs.contains { $0.id == kept.id } && browser.tabs.contains { $0.id == current.id })
        let item = try XCTUnwrap(browser.archived.first { $0.url == idle })
        browser.unarchive(item)
        XCTAssertEqual(browser.selected?.url, idle)
        XCTAssertFalse(browser.archived.contains { $0.id == item.id })
        [kept, current].forEach(browser.close); browser.selected.map(browser.close)
    }

    /// A clock that was ahead for a while leaves no tab last seen in the future.
    func testATabSeenWhileTheClockWasAheadCountsFromNow() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        func tab(_ active: Date) -> Tab { Tab(.init(id: UUID(), spaceID: Local.space, url: url, title: "One", home: nil, active: active)) }
        XCTAssertLessThanOrEqual(tab(Date(timeIntervalSinceNow: 1_000_000)).active, .now)
        XCTAssertEqual(tab(.distantPast).active, .distantPast)
    }

    /// A Space deleted on another device takes no tabs out of reach; deleting one here leaves
    /// other devices' open tabs alone; this device's synced visits aren't listed twice.
    func testDeletedSpaceTabsAndOwnHistory() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        library.dropSynced(Set(ICloudCategory.allCases))  // what an earlier run left in this simulator
        let browser = Browser()
        library.onSpacesChanged = { browser.adoptTabs(keeping: Set(library.spaces.map(\.id)), fallback: library.spaces.first!.id) }
        let profile = UUID(), space = UUID()
        let macSpace = ICloudItem(category: .spaces, id: space.uuidString, profileID: profile, parentID: nil,
                                  fields: ["name": Data(#""Work""#.utf8), "position": Data("0".utf8)])
        let otherTab = ICloudItem(category: .openTabs, id: "other|\(profile)|\(UUID())", profileID: profile, parentID: space.uuidString, fields: [:])
        try await library.apply([macSpace, otherTab], deleted: [], enabled: library.categories)
        browser.switchSpace(space)
        browser.open(URL(string: "https://example.com/work")!)
        let tab = try XCTUnwrap(browser.selected)
        try await library.apply([], deleted: [macSpace], enabled: library.categories)
        XCTAssertTrue(library.spaces.contains { $0.id == tab.spaceID }, "the tab moved to a Space that's left")
        XCTAssertEqual(browser.spaceID, tab.spaceID)
        XCTAssertEqual(browser.selected?.id, tab.id, "the page on screen stays there")

        try await library.apply([macSpace], deleted: [], enabled: library.categories)
        library.deleteSpace(try XCTUnwrap(library.spaces.first { $0.id == space }))
        XCTAssertNotNil(library.items[otherTab.key], "another device's open tab is not ours to delete")

        library.syncHistory = true
        defer { library.syncHistory = false }
        library.addVisit(URL(string: "https://example.com/mine")!, title: "Mine", profile: profile)
        // A title cut in the middle of an emoji, as WebKit hands it over.
        let half: [unichar] = [0x61, 0xD83D]
        library.addVisit(URL(string: "https://example.com/half")!, title: NSString(characters: half, length: 2) as String, profile: profile)
        XCTAssertFalse(library.syncedHistory.contains { $0.url.path() == "/mine" }, "own visits are already in local history")
        // A text file has no title, and a Mac says so.
        let file = "https://example.com/\(UUID()).txt"
        try await library.apply([ICloudItem(category: .history, id: "mac|\(UUID())", profileID: profile, parentID: nil, fields: [
            "url": try JSONEncoder().encode(file), "title": try JSONEncoder().encode(""), "at": try JSONEncoder().encode(1.0),
        ])], deleted: [], enabled: library.categories)
        XCTAssertEqual(library.syncedHistory.first { $0.url.absoluteString == file }?.title, file)
        browser.close(tab)
    }

    /// Clearing synced history on one device takes out the visits made on this one too, and only those.
    func testAVisitDeletedOnAnotherDeviceLeavesThisOnesHistory() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        let browser = Browser()
        library.syncHistory = true
        defer { library.syncHistory = false }
        library.onVisitsDeleted = { browser.forget(published: $0) }
        func visit(_ name: String) throws -> Visit {
            browser.open(try XCTUnwrap(URL(string: "https://example.com/\(name)-\(UUID())")))
            let tab = try XCTUnwrap(browser.selected)
            tab.onChange()
            defer { browser.close(tab) }
            return try XCTUnwrap(browser.history.first { $0.url == tab.url })
        }
        let deleted = try visit("deleted"), kept = try visit("kept")
        let before = Set(library.items.keys)
        library.addVisit(deleted.url, title: deleted.title, profile: UUID(), at: deleted.at)
        let item = try XCTUnwrap(library.items.values.first { !before.contains($0.key) })
        library.addVisit(kept.url, title: kept.title, profile: UUID(), at: kept.at)
        try await library.apply([], deleted: [item], enabled: library.categories)
        XCTAssertFalse(browser.history.contains(deleted))
        XCTAssertTrue(browser.history.contains(kept))
        XCTAssertEqual(browser.closed.map(\.saved.url), [kept.url], "a deleted page is no closed tab to reopen")
        browser.forget(kept)
        XCTAssertTrue(browser.closed.isEmpty)
        library.clearSyncedHistory()
    }

    /// A device that takes a new identity gets its own published visits back as another device's.
    func testAVisitThatComesBackUnderAnotherIdentityIsListedOnce() throws {
        let browser = Browser()
        let url = try XCTUnwrap(URL(string: "https://example.com/twice-\(UUID())"))
        browser.open(url)
        let tab = try XCTUnwrap(browser.selected)
        tab.onChange()
        let visit = try XCTUnwrap(browser.history.first { $0.url == url })
        defer { browser.forget(visit); browser.close(tab) }
        browser.syncedHistory = { [Visit(url: url, title: visit.title, at: visit.at.addingTimeInterval(1)),
                                   Visit(url: url, title: "Elsewhere", at: visit.at.addingTimeInterval(-60))] }
        XCTAssertEqual(browser.allHistory.filter { $0.url == url }.count, 2, "once, and the visit made elsewhere")
    }

    /// A page in a locked folder of one Space and pinned plainly in another: the plain pin's tab stays on screen.
    func testAPlainPinsTabStaysWhenALockedFolderHasTheSamePage() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        defer { library.dropSynced(Set(ICloudCategory.allCases)) }
        let profile = UUID(), plain = UUID(), locked = UUID(), folder = UUID(), enc = JSONEncoder()
        let url = try XCTUnwrap(URL(string: "https://example.com/both"))
        let name = try enc.encode("Space"), address = try enc.encode(url)
        func record(_ category: ICloudCategory, _ id: UUID, in space: UUID?, _ fields: [String: Data]) -> ICloudItem {
            ICloudItem(category: category, id: id.uuidString, profileID: profile, parentID: space?.uuidString, fields: fields)
        }
        let records: [ICloudItem] = [
            record(.spaces, plain, in: nil, ["name": name]), record(.spaces, locked, in: nil, ["name": name]),
            record(.sidebarFolders, folder, in: locked, ["section": try enc.encode(1), "requiresAuthentication": try enc.encode(true)]),
            record(.pinnedTabs, UUID(), in: locked, ["url": address, "parentFolderID": try enc.encode(folder)]),
            record(.pinnedTabs, UUID(), in: plain, ["url": address]),
        ]
        try await library.apply(records, deleted: [], enabled: library.categories)
        let browser = Browser(), before = browser.spaceID
        browser.lockedHomes = { library.lockedHomes }
        browser.opensFreely = { url, space in library.opensFreely(url, space: space) }
        for (space, stays) in [(plain, true), (locked, false)] {
            browser.switchSpace(space)
            browser.open(url, home: url)
            let tab = try XCTUnwrap(browser.selected)
            browser.lockFolders()
            XCTAssertEqual(browser.selectedID == tab.id, stays)
            XCTAssertEqual(browser.spaceTabs.contains { $0.id == tab.id }, stays)
            browser.close(tab)
        }
        browser.switchSpace(before)
    }

    /// The search sheet's Incognito switch, on and off again, leaves you on the page you had.
    func testTheIncognitoSwitchReturnsToYourPage() throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        browser.open(URL(string: "https://example.com/first")!)
        let first = try XCTUnwrap(browser.selected)
        browser.open(URL(string: "https://example.com/last")!)
        let last = try XCTUnwrap(browser.selected)
        browser.select(first)
        browser.editing = .newTab
        browser.switchSpace(SpaceRow.incognito.id)
        browser.switchSpace(Local.space)
        XCTAssertEqual(browser.selectedID, first.id)
        [first, last].forEach(browser.close)
    }

    /// Closed by you and by its own page at once, a tab is in Recently Closed once, and the late
    /// one doesn't close the tab that came back.
    func testATabClosesOnce() throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        browser.open(URL(string: "https://example.com/once")!)
        let tab = try XCTUnwrap(browser.selected)
        browser.close(tab)
        tab.onDownloadOnly()
        XCTAssertEqual(browser.closed.filter { $0.saved.id == tab.id }.count, 1)
        browser.reopenClosed()
        let back = try XCTUnwrap(browser.selected)
        XCTAssertEqual(back.id, tab.id)
        browser.close(tab)
        XCTAssertEqual(browser.selectedID, back.id)
        browser.close(back)
        // One that closes itself (a sign-in's window, a file's tab) is not what Reopen Closed Tab brings back.
        browser.open(URL(string: "https://example.com/window")!)
        try XCTUnwrap(browser.selected).onDownloadOnly()
        XCTAssertEqual(browser.closed.last?.saved.id, back.id)
    }

    /// Next and Previous Tab go round; a tab opened behind stays there, and Incognito again keeps the page.
    func testNextTabGoesRoundAndATabBehindStaysThere() throws {
        let browser = Browser(), space = UUID()
        let before = browser.spaceID
        browser.switchSpace(space)
        browser.open(URL(string: "https://example.com/a")!)
        let first = try XCTUnwrap(browser.selected)
        browser.open(URL(string: "https://127.0.0.1:1/")!, show: false)
        let second = try XCTUnwrap(browser.spaceTabs.last)
        XCTAssertEqual(browser.spaceTabs.count, 2)
        XCTAssertEqual(browser.selectedID, first.id)
        browser.selectNext(-1)
        XCTAssertEqual(browser.selectedID, second.id)
        browser.selectNext(1)
        XCTAssertEqual(browser.selectedID, first.id)
        browser.switchSpace(space)
        XCTAssertEqual(browser.selectedID, first.id)
        [first, second].forEach(browser.close)
        browser.switchSpace(before)
    }

    /// A page is pinned once, whatever folder holds it, and only a web page can be kept: a Mac
    /// refuses a sync with any other. One kept by an earlier version leaves iCloud.
    func testPinsAreWebPagesAndPinnedOnce() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        defer { library.dropSynced(Set(ICloudCategory.allCases)) }
        let profile = UUID(), space = UUID(), folder = UUID(), enc = JSONEncoder()
        let row = SpaceRow(id: space, profileID: profile, name: "Work", icon: nil, colorHex: nil)
        let url = URL(string: "https://example.com/foldered")!, blob = URL(string: "blob:https://example.com/1")!
        func pin(_ url: URL, in folder: UUID?) throws -> ICloudItem {
            ICloudItem(category: .pinnedTabs, id: UUID().uuidString, profileID: profile, parentID: space.uuidString,
                       fields: ["url": try enc.encode(url), "parentFolderID": try enc.encode(folder)])
        }
        func shelf(locked: Bool) throws -> ICloudItem {
            ICloudItem(category: .sidebarFolders, id: folder.uuidString, profileID: profile, parentID: space.uuidString,
                       fields: ["section": try enc.encode(1), "requiresAuthentication": try enc.encode(locked)])
        }
        func pins() -> Int { library.items.values.filter { $0.category == .pinnedTabs && $0.profileID == profile }.count }
        try await library.apply([try pin(url, in: folder), try shelf(locked: false)], deleted: [], enabled: library.categories)
        XCTAssertNotNil(library.pin(url, space: space))
        library.addPinned(url, title: "", space: row)
        library.addPinned(blob, title: "", space: row)
        library.addFavourite(blob, profile: profile)
        XCTAssertEqual(pins(), 1)
        XCTAssertTrue(library.favourites(profile: profile).isEmpty)
        try await library.apply([try shelf(locked: true)], deleted: [], enabled: library.categories)
        XCTAssertNil(library.pin(url, space: space))

        // A page opened from the locked folder stays out of the app switcher, in its Space only.
        let browser = Browser(), before = browser.spaceID
        browser.switchSpace(space)
        XCTAssertFalse(PrivacyCover.hides(browser, library))
        browser.open(url, home: url)
        XCTAssertTrue(PrivacyCover.hides(browser, library))
        browser.select(nil)
        XCTAssertTrue(PrivacyCover.hides(browser, library), "its picture is on the Spaces home")

        // Nor does it go to other devices, and it's behind its folder again once Vane left the screen.
        let foldered = try XCTUnwrap(browser.spaceTabs.last)
        XCTAssertTrue(browser.goesToOtherDevices(foldered))
        browser.lockedHomes = { library.lockedHomes }
        XCTAssertFalse(browser.goesToOtherDevices(foldered))
        browser.select(foldered)
        browser.lockFolders()
        XCTAssertNil(browser.selected)
        XCTAssertFalse(browser.spaceTabs.contains { $0.id == foldered.id })
        browser.open(url, home: url)
        XCTAssertTrue(browser.selected === foldered, "the folder opens the page it had")
        XCTAssertTrue(browser.spaceTabs.contains { $0.id == foldered.id })

        // A window its page opens goes where the page goes.
        let web = foldered.webView
        web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        _ = try await web.evaluateJavaScript("window.open('about:blank'); 0")
        let window = try XCTUnwrap(browser.selected)
        XCTAssertEqual(window.opener, foldered.id)
        window.url = URL(string: "https://window.example/")!
        XCTAssertFalse(browser.goesToOtherDevices(window))
        browser.lockFolders()
        XCTAssertNil(browser.selected)
        XCTAssertFalse(browser.spaceTabs.contains { $0.id == window.id })
        XCTAssertEqual(Tab(window.saved).folder, url, "after a relaunch too")
        browser.open(url, home: url)
        XCTAssertTrue(browser.spaceTabs.contains { $0.id == window.id })

        // Incognito's switch goes back to a page only while its folder is open.
        browser.editing = .newTab
        browser.switchSpace(SpaceRow.incognito.id)
        browser.lockFolders()
        browser.switchSpace(space)
        XCTAssertNotEqual(browser.selectedID, foldered.id)
        browser.editing = nil
        browser.open(url, home: url)
        browser.release(url)
        XCTAssertEqual(foldered.home, url, "the pin in the folder has it still")
        browser.close(foldered)
        browser.lockFolders()
        window.active = .distantPast
        browser.archiveIdle(playing: [])
        XCTAssertTrue(browser.tabs.contains { $0.id == window.id }, "nor to the Archive")
        browser.open(url, home: url)
        XCTAssertTrue(browser.spaceTabs.contains { $0.id == window.id }, "with a new page for the pin too")
        browser.select(window)
        XCTAssertTrue(PrivacyCover.hides(browser, library), "its window is on screen")
        browser.close(window)
        browser.lockFolders()
        XCTAssertFalse(browser.closed.contains { [foldered.id, window.id].contains($0.saved.id) })
        browser.closeTabs(in: space)
        XCTAssertFalse(PrivacyCover.hides(browser, library))
        browser.switchSpace(SpaceRow.incognito.id)
        XCTAssertTrue(PrivacyCover.hides(browser, library))
        browser.switchSpace(before)

        let old = try pin(blob, in: nil)
        try await library.apply([old], deleted: [], enabled: library.categories)
        let captured = try await library.capture(library.categories)
        XCTAssertFalse(captured.contains { $0.key == old.key })
        XCTAssertEqual(captured.filter { $0.category == .pinnedTabs && $0.profileID == profile }.count, 1)
    }

    /// A library that couldn't be read is never captured (what it lacks would be deleted
    /// everywhere), not even after a relaunch, until the journal's records are back.
    func testAnUnreadableLibraryIsNotCaptured() async throws {
        let file = Store.directory.appending(path: "library.json")
        try FileManager.default.createDirectory(at: Store.directory, withIntermediateDirectories: true)
        let saved = try? Data(contentsOf: file)
        defer {
            UserDefaults.standard.removeObject(forKey: "libraryLost")
            if let saved { try? saved.write(to: file) } else { try? FileManager.default.removeItem(at: file) }
        }
        try Data("{".utf8).write(to: file)
        _ = Library(deviceID: "device")
        let library = Library(deviceID: "device")
        do { _ = try await library.capture(library.categories); XCTFail("captured") } catch {}
        let space = ICloudItem(category: .spaces, id: UUID().uuidString, profileID: UUID(), parentID: nil, fields: ["name": Data(#""Work""#.utf8)])
        library.restore([space])
        let captured = try await library.capture(library.categories)
        XCTAssertEqual(captured, [space])
        XCTAssertFalse(Library(deviceID: "device").lost)
    }

    /// Nor is one that went missing beside the sync journal: nobody deleted what was in it.
    func testAMissingLibraryIsNotCaptured() async throws {
        let file = Library.file, journal = ICloudJournal.file(in: Store.directory)
        try FileManager.default.createDirectory(at: Store.directory, withIntermediateDirectories: true)
        let saved = [file, journal].map { ($0, try? Data(contentsOf: $0)) }
        defer {
            UserDefaults.standard.removeObject(forKey: "libraryLost")
            for (url, data) in saved { if let data { try? data.write(to: url) } else { try? FileManager.default.removeItem(at: url) } }
        }
        for (url, _) in saved { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(Library(deviceID: "device").lost, "a first launch")
        try Data("{}".utf8).write(to: journal)
        let library = Library(deviceID: "device")
        do { _ = try await library.capture(library.categories); XCTFail("captured") } catch {}
        XCTAssertNil(library.profileIDs)
    }

    /// The copy kept of a library that couldn't be read holds visits and synced records too.
    func testClearingDropsTheUnreadableLibraryCopy() throws {
        let copy = Library.file.appendingPathExtension("unreadable-1")
        try FileManager.default.createDirectory(at: Store.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        try Data("{".utf8).write(to: copy)
        Library(deviceID: "device-\(UUID())").dropSynced(Set(ICloudCategory.allCases))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try Data("{".utf8).write(to: copy)
        Browser().clearHistory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    /// One entry this version can't read costs that entry, not the list, and the file as it was is kept.
    func testAListKeepsWhatItCanRead() throws {
        let file = Store.directory.appending(path: "list-\(UUID()).json")
        try FileManager.default.createDirectory(at: Store.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file); Store.forgetUnreadable(file) }
        func copies() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: Store.directory.path).filter { $0.hasPrefix(file.lastPathComponent + ".unreadable-") }.count
        }
        XCTAssertEqual(Store.list(Visit.self, in: file), [])
        let visit = Visit(url: try XCTUnwrap(URL(string: "https://example.com")), title: "One", at: Date(timeIntervalSince1970: 1))
        let good = String(decoding: try JSONEncoder().encode(visit), as: UTF8.self)
        try Data("[\(good)]".utf8).write(to: file)
        XCTAssertEqual(Store.list(Visit.self, in: file), [visit])
        XCTAssertEqual(try copies(), 0)
        try Data("[{\"url\":5},\(good)]".utf8).write(to: file)
        XCTAssertEqual(Store.list(Visit.self, in: file), [visit])
        XCTAssertEqual(try copies(), 1)
        try Store.write(Data("[]".utf8), to: file)
        XCTAssertEqual(try Data(contentsOf: file), Data("[]".utf8))
    }

    /// A new icon or name leaves the Mac's exact colours, and a Space without one, alone.
    func testAThemeEditKeepsColoursItDidNotChange() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        defer { library.dropSynced(Set(ICloudCategory.allCases)) }
        let profile = UUID(), palette = Data(#"{"p3":1}"#.utf8)
        let coloured = ICloudItem(category: .spaces, id: UUID().uuidString, profileID: profile, parentID: nil, fields: [
            "name": Data(#""Work""#.utf8), "colors": Data(##"["#6CBAD9"]"##.utf8), "colorHex": Data(##""#6CBAD9""##.utf8), "themePalette": palette])
        let plain = ICloudItem(category: .spaces, id: UUID().uuidString, profileID: profile, parentID: nil, fields: ["name": Data(#""Plain""#.utf8)])
        try await library.apply([coloured, plain], deleted: [], enabled: library.categories)
        for item in [coloured, plain] {
            var row = try XCTUnwrap(library.spaces.first { $0.id.uuidString == item.id })
            if row.palette.isEmpty { row.colors = [SpaceRow.plainHex] }
            row.icon = "star"; row.name = " "
            library.setTheme(row)
            var expected = item.fields
            expected["icon"] = Data(#""star""#.utf8)
            XCTAssertEqual(library.items[item.key]?.fields, expected)
        }
    }

    /// The strip colour is the row's background, not text mixed into it.
    func testEdgeColourIgnoresText() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 2)).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 100, height: 2))
            UIColor.black.setFill(); context.fill(CGRect(x: 30, y: 0, width: 25, height: 2))
        }
        let color = try XCTUnwrap(Tab.average(image))
        var white: CGFloat = 0
        color.getWhite(&white, alpha: nil)
        XCTAssertEqual(white, 1, accuracy: 0.01)
    }

    /// Waits for WebKit to get somewhere, without the network.
    private func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done(), what)
    }

    /// A tab whose first load failed has no page to reload or save: both go back to its address.
    func testATabThatNeverLoadedReloadsItsAddress() async throws {
        // Nothing listens on port 1, so this fails at once.
        let url = URL(string: "https://127.0.0.1:1/")!
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: url, title: "Local"))
        let web = tab.webView
        try await wait("the load failed") { !web.isLoading && web.url == nil }
        XCTAssertNil(tab.interactionState)
        tab.reload()
        XCTAssertTrue(web.isLoading)
        XCTAssertEqual(web.url, url)
        tab.unload()
        XCTAssertNil(tab.restoreState)
        XCTAssertEqual(tab.webView.url, url, "put away before it loaded, it loads its address again")
    }

    /// The version in the App Store also saved the back list of such a tab, with no page in it.
    func testASavedBackListWithoutAPageLoadsTheAddress() throws {
        let id = UUID(), url = URL(string: "https://127.0.0.1:1/")!
        let empty = try XCTUnwrap(WKWebView().interactionState as? Data)
        try FileManager.default.createDirectory(at: Tab.statesFolder, withIntermediateDirectories: true)
        try empty.write(to: Tab.stateFile(id))
        let tab = Tab(.init(id: id, spaceID: Local.space, url: url, title: "Local"))
        XCTAssertEqual(tab.webView.url, url)
    }

    /// A page without a title goes by its host, not by the last page's title; a reload keeps its title.
    func testAnUntitledPageDoesNotKeepTheLastTitle() async throws {
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: URL(string: "about:blank")!, title: "Saved"))
        let web = tab.webView
        let a = URL(string: "https://a.example/")!, b = URL(string: "https://b.example/")!, c = URL(string: "https://b.example/c")!
        web.loadHTMLString("<title>One</title>One", baseURL: a)
        try await wait("the first page's title") { tab.title == "One" && !web.isLoading }
        web.loadHTMLString("Two", baseURL: b)
        try await wait("the second page") { tab.url == b && !web.isLoading }
        XCTAssertEqual(tab.title, "b.example")
        web.loadHTMLString("<title>Three</title>Three", baseURL: c)
        try await wait("the third page's title") { tab.title == "Three" }
        tab.commit(c, title: "")
        XCTAssertEqual(tab.title, "Three", "a reload")
        // Within one site the address changes before the page commits.
        tab.show(b)
        tab.commit(b, title: "")
        XCTAssertEqual(tab.title, "b.example")
    }

    /// A title arriving late renames the visit it belongs to; only a new address is a new visit.
    func testALateTitleIsNotAnotherVisit() throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        let a = URL(string: "https://example.com/a-\(UUID())")!, b = URL(string: "https://example.com/b-\(UUID())")!
        browser.open(a)
        let first = try XCTUnwrap(browser.selected)
        first.onChange()
        browser.open(b)
        let second = try XCTUnwrap(browser.selected)
        second.onChange()
        let at = try XCTUnwrap(browser.history.first { $0.url == a }).at
        first.title = "Late"
        first.onChange()
        XCTAssertEqual(browser.history.filter { $0.url == a }, [Visit(url: a, title: "Late", at: at)])
        XCTAssertEqual(browser.history.first?.url, b, "the row kept its place")
        first.show(b); first.show(a)
        XCTAssertEqual(browser.history.filter { $0.url == a }.count, 2, "coming back is a visit")
        for visit in browser.history where visit.url == a || visit.url == b { browser.forget(visit) }
        first.title = "Later"
        first.onChange()
        XCTAssertFalse(browser.history.contains { $0.url == a }, "a deleted visit stays deleted")
        [first, second].forEach(browser.close)
    }

    /// Japanese puts no spaces between its words: a long article is not a minute's read.
    func testReadingTimeCountsWordsWithoutSpaces() {
        let article = { (text: String) in Article(title: "", site: "", blocks: [.init(heading: false, text: text)]) }
        XCTAssertEqual(article(String(repeating: "word ", count: 700)).minutes, 3)
        XCTAssertGreaterThan(article(String(repeating: "今日はとても良い天気です。", count: 300)).minutes, 3)
        XCTAssertEqual(article("Short.").minutes, 1)
    }

    /// What you type finds each matching page once, newest first, however many there are.
    func testTypingFindsEachMatchingPageOnce() {
        let browser = Browser()
        let page = { (n: Int) in URL(string: "https://harbour-\(n).example/")! }
        browser.syncedHistory = { (0..<24).map { Visit(url: page($0 % 12), title: "Tides", at: Date(timeIntervalSince1970: Double(100 - $0))) } }
        XCTAssertEqual(browser.suggestions(for: "harbour-").map(\.url), (0..<8).map(page))
        XCTAssertEqual(browser.suggestions(for: "tides", limit: 200).map(\.url), (0..<12).map(page))
        XCTAssertEqual(browser.suggestions(for: "harbour-11").count, 1)
        XCTAssertEqual(browser.suggestions(for: "Tides ", limit: 200).count, 12, "the keyboard leaves a space after a word it finishes")
        XCTAssertEqual(browser.suggestions(for: "tides harbour-11").map(\.url), [page(11)])
        XCTAssertEqual(browser.suggestions(for: "tides quay"), [])
        XCTAssertEqual(browser.suggestions(for: " "), [])
        XCTAssertTrue(Browser.has(Browser.words("KADIN turkiye instagram"), page(1), "Türkiye'de kadın · Instagram"), "case and accents aside, in any region")
    }

    /// Eight newer pages of a site do not push its front page off the list.
    func testTypingASitesNameListsItsFrontPageFirst() {
        let browser = Browser()
        browser.clearHistory()  // what an earlier run left in this simulator
        let story = { (n: Int) in URL(string: "https://www.quayside.example/story/\(n)")! }
        let pages = (0..<9).map(story) + [URL(string: "https://www.quayside.example/")!]
        browser.syncedHistory = { pages.enumerated().map { Visit(url: $1, title: "News", at: Date(timeIntervalSince1970: Double(100 - $0))) } }
        XCTAssertEqual(browser.matches(for: "Quay").map(\.url), [pages[9]] + pages.prefix(7))
        XCTAssertEqual(browser.matches(for: "side").map(\.url), Array(pages.prefix(8)), "only a name that starts with it")
        XCTAssertEqual(browser.matches(for: "news").map(\.url), Array(pages.prefix(8)))
        XCTAssertEqual(browser.matches(for: "ex").map(\.url), Array(pages.prefix(8)), "not the ending of its address")
        let market = pages.prefix(9) + [URL(string: "https://www.pazar.com.tr/")!]
        browser.syncedHistory = { market.enumerated().map { Visit(url: $1, title: "Common news", at: Date(timeIntervalSince1970: Double(100 - $0))) } }
        XCTAssertEqual(browser.matches(for: "com").map(\.url), Array(pages.prefix(8)))
        XCTAssertEqual(browser.matches(for: "pazar").map(\.url), [market[9]])
        let list = URL(string: "https://notes.example/9")!
        browser.syncedHistory = { ((0..<9).map { Visit(url: story($0), title: "What to know and do", at: Date(timeIntervalSince1970: Double(100 - $0))) })
            + [Visit(url: list, title: "To do list", at: Date(timeIntervalSince1970: 1))] }
        XCTAssertEqual(browser.matches(for: "to do").first?.url, list, "the words together come before newer pages that have them apart")
    }

    /// An address nothing answered at is not a page you visited.
    func testAnAddressThatNeverOpenedIsNotHistory() async throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        let url = URL(string: "https://127.0.0.1:1/\(UUID())")!
        browser.open(url)
        let tab = try XCTUnwrap(browser.selected), web = tab.webView
        try await wait("the load failed") { !web.isLoading && web.url == nil }
        XCTAssertEqual(tab.url, url)
        XCTAssertFalse(browser.history.contains { $0.url == url })
        browser.close(tab)
    }

    /// window.open gives the page a window it can talk to, in a tab of its own, and closing it goes back.
    func testAScriptsWindowIsATabItCanTalkTo() async throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        browser.open(URL(string: "about:blank")!)
        let opener = try XCTUnwrap(browser.selected), web = opener.webView
        web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        web.loadHTMLString("<title>Shop</title>", baseURL: URL(string: "https://shop.example/")!)
        try await wait("the page") { opener.title == "Shop" && !web.isLoading }
        let talks = try await web.evaluateJavaScript("window.w = window.open(''); w !== null && w.opener === window")
        XCTAssertEqual(talks as? Bool, true)
        let popup = try XCTUnwrap(browser.selected)
        XCTAssertNotEqual(popup.id, opener.id)
        browser.unloadHidden()
        try await Task.sleep(for: .milliseconds(300))
        let reports = try await popup.webView.evaluateJavaScript("window.opener !== null")
        XCTAssertEqual(reports as? Bool, true, "low memory leaves the page behind its window")
        _ = try await web.evaluateJavaScript("w.close()")
        try await wait("back on the page") { browser.selected?.id == opener.id }
        XCTAssertFalse(browser.tabs.contains { $0.id == popup.id })
        // Nothing listens on port 1: until a page commits the window is blank, and says so.
        _ = try await web.evaluateJavaScript("window.w = window.open('https://127.0.0.1:1/'); 0")
        let blank = try XCTUnwrap(browser.selected)
        XCTAssertEqual(blank.url.absoluteString, "about:blank")
        try await wait("the load failed") { !blank.isLoading }
        XCTAssertEqual(blank.url.absoluteString, "about:blank")
        browser.close(blank)
        browser.close(opener)
    }

    func testAnAddressTooLongForALinkStaysOnItsPage() throws {
        let browser = Browser(), long = URL(string: "https://example.com/?" + String(repeating: "a", count: 100_000))!
        browser.open(URL(string: "https://example.com/short")!)
        let tab = try XCTUnwrap(browser.selected)
        defer { browser.close(tab) }
        for url in [long, URL(string: "https://example.com/next")!] { tab.url = url; tab.onChange() }
        XCTAssertFalse(browser.history.contains { $0.url == long })
        XCTAssertEqual(browser.history.first?.url.path(), "/next")
        tab.url = long
        XCTAssertFalse(browser.goesToOtherDevices(tab))
    }

    func testASiteIconIsReadAndDrawnSmall() async throws {
        func png(_ side: Int) -> Data {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
            return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { $0.fill(CGRect(x: 0, y: 0, width: side, height: side)) }
        }
        XCTAssertEqual(SiteIcons.image(from: png(512))?.size.width, 180)
        XCTAssertNotNil(SiteIcons.image(from: png(32)))
        XCTAssertNil(SiteIcons.image(from: png(4097)))
        XCTAssertNil(SiteIcons.image(from: Data("<html>".utf8)))

        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for (count, read) in [(1_000, 1_000), (1_001, 0)] {
            try Data(count: count).write(to: file)
            let found = try await SiteIcons.read(URLSession.shared.bytes(from: file).0, limit: 1_000)
            XCTAssertEqual(found.count, read)
        }
    }

    /// The page's own script is no part of setting its text size.
    func testTextSizeIsSetOutsideThePagesScript() async throws {
        let browser = Browser()
        browser.open(URL(string: "about:blank")!)
        let tab = try XCTUnwrap(browser.selected), web = tab.webView
        defer { browser.close(tab) }
        web.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        web.loadHTMLString("""
            <title>Text</title><script>const root = document.documentElement; let asked = false, changes = 0;
            Object.defineProperty(document, 'documentElement', {get() { asked = true; return root; }});
            new MutationObserver(() => changes++).observe(document, {attributes: true, childList: true, subtree: true});</script><span>Word</span>
            """, baseURL: URL(string: "https://text.example/")!)
        try await wait("the page") { tab.title == "Text" && !web.isLoading }
        let size = "[getComputedStyle(root).webkitTextSizeAdjust, asked, changes].join()"
        // How much of the page's width a word takes: an iPad's desktop page grows as a whole.
        let share = "document.querySelector('span').getBoundingClientRect().width / root.getBoundingClientRect().width"
        let small = try await web.evaluateJavaScript(share) as? Double
        _ = try await web.evaluateJavaScript("changes = 0")    // the page's own loading
        SitePrefs.applyZoom(1.5, to: web)
        let set = try await web.evaluateJavaScript(size)
        let desktop = try await web.evaluateJavaScript("navigator.platform === 'MacIntel'") as? Bool
        XCTAssertEqual(set as? String, desktop == true ? "none,false,0" : "150%,false,0")
        let large = try await web.evaluateJavaScript(share) as? Double
        XCTAssertEqual(try XCTUnwrap(large) / XCTUnwrap(small), 1.5, accuracy: 0.1)
        SitePrefs.applyZoom(1, to: web)
        let back = try await web.evaluateJavaScript(size)
        XCTAssertEqual(back as? String, "auto,false,0")
    }

    /// A pin removed on the Mac keeps its tab no longer; one still there does.
    func testATabOfARemovedPinIsNoLongerIts() throws {
        let browser = Browser()
        browser.switchSpace(Local.space)
        let kept = URL(string: "https://kept.example/")!, gone = URL(string: "https://gone.example/")!
        browser.open(kept, home: kept)
        let first = try XCTUnwrap(browser.selected)
        browser.open(gone, home: gone)
        let second = try XCTUnwrap(browser.selected)
        browser.archiveIdle()
        XCTAssertEqual(second.home, gone, "the library has not said yet")
        browser.homes = { [kept] }
        browser.archiveIdle()
        XCTAssertEqual(first.home, kept)
        XCTAssertNil(second.home)
        [first, second].forEach(browser.close)
    }

    /// Incognito ends with the app, and the Space you came from is where it opens.
    func testARelaunchFromIncognitoOpensTheSpaceYouCameFrom() {
        let browser = Browser(), space = UUID()
        browser.switchSpace(space)
        browser.switchSpace(SpaceRow.incognito.id)
        XCTAssertEqual(Browser().spaceID, space)
        browser.switchSpace(Local.space)
    }

    func testAFileThePageMadeHasNoNameYet() {
        XCTAssertEqual(Downloads.name(URL(string: "blob:https://a.example/3f0c1a52-1b2c")), "")
        XCTAssertEqual(Downloads.name(URL(string: "data:text/csv,Name%2CTotal")), "")
        XCTAssertEqual(Downloads.name(URL(string: "https://a.example/report.pdf")), "report.pdf")
    }

    /// A new pin or favourite goes last, past gaps and pins inside folders.
    func testNewPinsAndFavouritesGoLast() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        let profile = UUID(), space = UUID()
        func item(_ category: ICloudCategory, _ position: Int?, _ fields: [String: Data] = [:]) -> ICloudItem {
            ICloudItem(category: category, id: UUID().uuidString, profileID: profile, parentID: category == .pinnedTabs ? space.uuidString : nil,
                       fields: fields.merging(position.map { ["position": Data("\($0)".utf8)] } ?? [:]) { a, _ in a })
        }
        let foldered = item(.pinnedTabs, 7, ["parentFolderID": try JSONEncoder().encode(UUID())])
        let unplaced = item(.pinnedTabs, nil)
        let favourite = item(.favourites, 4)
        try await library.apply([foldered, unplaced, favourite], deleted: [], enabled: library.categories)
        let url = URL(string: "https://example.com/last")!
        library.addPinned(url, title: "Last", space: SpaceRow(id: space, profileID: profile, name: "Work", icon: nil, colorHex: nil))
        library.addFavourite(url, profile: profile)
        func added(_ category: ICloudCategory, not known: [ICloudItem]) -> ICloudItem? {
            library.items.values.first { $0.category == category && $0.profileID == profile && !known.contains($0) }
        }
        XCTAssertEqual(added(.pinnedTabs, not: [foldered, unplaced])?.fields["position"], Data("8".utf8))
        XCTAssertEqual(added(.favourites, not: [favourite])?.fields["position"], Data("5".utf8))
        library.dropSynced(Set(ICloudCategory.allCases))
    }

    /// What an Apple Account change drops (`Sync.run`): every synced record, history too while its switch is off.
    func testAnAccountChangeDropsHistoryWhileItIsOff() throws {
        let library = Library(deviceID: "device-\(UUID())")
        library.syncHistory = true
        library.addVisit(URL(string: "https://example.com/old-account")!, title: "Old", profile: UUID())
        library.syncHistory = false
        library.dropSynced(Set(ICloudCategory.allCases))
        XCTAssertFalse(library.items.values.contains { $0.category == .history })
        XCTAssertFalse(Library(deviceID: "relaunched").items.values.contains { $0.category == .history }, "on disk at once")
        XCTAssertTrue(library.items.values.allSatisfy { $0.profileID == Local.profile })
        XCTAssertFalse(library.spaces.isEmpty)
    }

    /// The Mac's first profile and this phone's own Spaces keep the store there has always been;
    /// every other profile has its own, the same one each time.
    func testEachProfileHasItsOwnWebsiteData() throws {
        XCTAssertNil(ProfileStores.identifier(for: nil))
        XCTAssertNil(ProfileStores.identifier(for: Local.profile))
        XCTAssertNil(ProfileStores.identifier(for: MacBackup.defaultProfile))
        let work = UUID(), school = UUID()
        XCTAssertEqual(ProfileStores.identifier(for: work), work)
        let zero = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        XCTAssertNotNil(ProfileStores.identifier(for: zero))
        XCTAssertNotEqual(ProfileStores.identifier(for: zero), zero, "WebKit refuses the all-zero id")

        XCTAssertFalse(ProfileStores.orphaned(work, profiles: [MacBackup.defaultProfile, work]))
        XCTAssertTrue(ProfileStores.orphaned(school, profiles: [MacBackup.defaultProfile, work]))
    }

    /// A profile counts while it or a Space of it is left, and is gone with the last of them.
    func testProfilesOfTheLibrary() async throws {
        let library = Library(deviceID: "device-\(UUID())")
        library.dropSynced(Set(ICloudCategory.allCases))
        let empty = UUID(), work = UUID()
        let named = ICloudItem(category: .profiles, id: empty.uuidString, profileID: empty, parentID: nil, fields: ["name": Data(#""Empty""#.utf8)])
        let space = ICloudItem(category: .spaces, id: UUID().uuidString, profileID: work, parentID: nil, fields: ["name": Data(#""Work""#.utf8)])
        try await library.apply([named, space], deleted: [], enabled: library.categories)
        XCTAssertTrue(try XCTUnwrap(library.profileIDs).isSuperset(of: [empty, work]))
        try await library.apply([], deleted: [named, space], enabled: library.categories)
        XCTAssertTrue(try XCTUnwrap(library.profileIDs).isDisjoint(with: [empty, work]))
    }

    /// A tab whose Space ends up in another profile gets that profile's store; Incognito's stays its own.
    func testATabFollowsItsProfile() {
        let work = UUID(), space = UUID(), before = ProfileStores.profile
        defer { ProfileStores.profile = before }
        ProfileStores.profile = { $0 == space ? work : nil }
        let tab = Tab(.init(id: UUID(), spaceID: space, url: URL(string: "about:blank")!, title: ""))
        XCTAssertEqual(tab.webView.configuration.websiteDataStore.identifier, work)
        tab.followProfile()
        XCTAssertEqual(tab.profileChanges, 0, "same profile: the page stays")
        tab.spaceID = Local.space
        tab.followProfile()
        XCTAssertEqual(tab.profileChanges, 1)
        XCTAssertTrue(tab.webView.configuration.websiteDataStore === WKWebsiteDataStore.default())

        let secret = Tab(.init(id: UUID(), spaceID: SpaceRow.incognito.id, url: URL(string: "about:blank")!, title: ""))
        XCTAssertFalse(secret.webView.configuration.websiteDataStore.isPersistent)
        secret.followProfile()
        XCTAssertEqual(secret.profileChanges, 0)
    }
}
