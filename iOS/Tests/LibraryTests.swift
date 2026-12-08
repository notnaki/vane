import XCTest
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
        tab.onChange(); tab.onLoaded()
        XCTAssertEqual(browser.history.count, before)
        browser.flush(wait: true)
        let saved = try JSONDecoder().decode([Tab.Saved].self, from: Data(contentsOf: Store.directory.appending(path: "tabs.json")))
        XCTAssertFalse(saved.contains { $0.id == tab.id })
        browser.close(tab)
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

    /// A Space deleted on another device takes no tabs out of reach; deleting one here leaves
    /// other devices' open tabs alone; this device's synced visits aren't listed twice.
    func testDeletedSpaceTabsAndOwnHistory() async throws {
        let library = Library(deviceID: "device-\(UUID())")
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

        try await library.apply([macSpace], deleted: [], enabled: library.categories)
        library.deleteSpace(try XCTUnwrap(library.spaces.first { $0.id == space }))
        XCTAssertNotNil(library.items[otherTab.key], "another device's open tab is not ours to delete")

        library.syncHistory = true
        defer { library.syncHistory = false }
        library.addVisit(URL(string: "https://example.com/mine")!, title: "Mine", profile: profile)
        XCTAssertFalse(library.syncedHistory.contains { $0.url.path() == "/mine" }, "own visits are already in local history")
        browser.close(tab)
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
}
