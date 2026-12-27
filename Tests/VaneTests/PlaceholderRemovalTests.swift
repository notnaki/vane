import Foundation
import XCTest
@testable import vane
@testable import VaneImport

/// The empty Space a default profile is born with gives way to an Arc import: an Arc Space
/// sharing its name is imported rather than skipped, and the placeholder goes afterwards.
@MainActor final class PlaceholderRemovalTests: XCTestCase {
    private var saved: [Space] = []
    private var profileName = ""

    override func setUp() async throws {
        TestEnvironment.prepare()
        let manager = ProfileManager.shared
        saved = manager.spaces(for: ProfileManager.defaultID)
        profileName = try XCTUnwrap(manager.profiles.first { $0.id == ProfileManager.defaultID }?.name)
        XCTAssertTrue(manager.saveSpaces([], for: ProfileManager.defaultID))
    }

    override func tearDown() async throws {
        ProfileManager.shared.saveSpaces(saved, for: ProfileManager.defaultID)
    }

    private func scan(_ titles: [String]) -> ArcImport.Scan {
        let rows = [ArcRow.tab(url: URL(string: "https://example.test/\(UUID())")!, title: "Page")]
        let sidebar = ArcSidebar(spaces: titles.map {
            ArcSpace(id: UUID().uuidString, title: $0, profileDirectory: "Default",
                     theme: nil, pinned: [], today: rows)
        })
        return ArcImport.Scan(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("arc-placeholder-\(UUID())"),
            sidebar: sidebar, profiles: [], directories: ["Default"])
    }

    func testArcSpaceNamedLikeThePlaceholderIsImportedAndThePlaceholderGoes() async throws {
        let manager = ProfileManager.shared
        let placeholder = manager.createSpace(name: profileName, in: ProfileManager.defaultID)

        let counts = try await ArcImport.apply(scan([profileName, "Work"]))

        let spaces = manager.spaces(for: ProfileManager.defaultID)
        XCTAssertEqual(counts.spaces, 2)
        XCTAssertFalse(spaces.contains { $0.id == placeholder.id }, "The empty placeholder should be removed")
        XCTAssertEqual(spaces.map(\.name).sorted(), [profileName, "Work"].sorted())
        XCTAssertFalse(try XCTUnwrap(spaces.first { $0.name == profileName }).tabURLs.isEmpty,
                       "Arc's Space with the placeholder's name was skipped")
    }

    func testSpacesOfTwoArcProfilesKeepArcsOrder() async throws {
        let manager = ProfileManager.shared, before = Set(manager.profiles.map(\.id)), order = manager.spaceOrder
        defer {
            for profile in manager.profiles where !before.contains(profile.id) { _ = manager.delete(profile.id) }
            manager.saveSpaceOrder(order)
        }
        let page = try XCTUnwrap(URL(string: "https://example.test/\(UUID())"))
        let sidebar = ArcSidebar(spaces: [("Home", "Default"), ("Work", "Profile 1"), ("Play", "Default")].map {
            ArcSpace(id: UUID().uuidString, title: $0.0, profileDirectory: $0.1, theme: nil, pinned: [],
                     today: [.tab(url: page, title: "Page")])
        })
        _ = try await ArcImport.apply(ArcImport.Scan(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("arc-order-\(UUID())"), sidebar: sidebar,
            profiles: [ArcProfile(directory: "Profile 1", name: "Office \(UUID())")], directories: ["Default", "Profile 1"]))
        XCTAssertEqual(manager.allSpaces.filter { $0.tabURLs == [page] }.map(\.name), ["Home", "Work", "Play"])
    }

    func testUpdateReplacesTheSameNamedSpaceInPlace() async throws {
        let manager = ProfileManager.shared
        let first = manager.createSpace(name: "First", in: ProfileManager.defaultID)
        var work = manager.createSpace(name: "work", in: ProfileManager.defaultID)
        work.tabURLs = [try XCTUnwrap(URL(string: "https://example.test/old"))]
        XCTAssertTrue(manager.updateSpace(work))
        _ = manager.createSpace(name: "Last", in: ProfileManager.defaultID)
        let rule = AirTraffic.Rule(pattern: "example.test", destination: work.id.uuidString)
        let rules = AirTraffic.rules
        AirTraffic.rules = [rule]
        defer { AirTraffic.rules = rules }

        let skipped = try await ArcImport.apply(scan(["Work"]))
        XCTAssertEqual(skipped.spacesSkipped, 1, "a plain import still leaves it alone")

        let counts = try await ArcImport.apply(scan(["Work"]), update: true)

        let spaces = manager.spaces(for: ProfileManager.defaultID)
        XCTAssertEqual(counts.spacesUpdated, 1)
        XCTAssertEqual(counts.spaces, 0)
        XCTAssertEqual(spaces.map(\.name), ["First", "Work", "Last"], "replaced where it stood")
        XCTAssertEqual(spaces.first?.id, first.id)
        let replaced = spaces[1]
        XCTAssertNotEqual(replaced.id, work.id)
        XCTAssertEqual(replaced.tabURLs.map(\.path).count, 1)
        XCTAssertNotEqual(replaced.tabURLs.first?.path, "/old", "Arc's tabs, not Vane's")
        XCTAssertEqual(AirTraffic.rules.first?.destination, replaced.id.uuidString, "link rules follow the Space")
    }

    func testUpdateNeverReplacesASpaceThisRunCreated() async throws {
        let counts = try await ArcImport.apply(scan(["Space", "space"]), update: true)
        XCTAssertEqual(counts.spacesUpdated, 0)
        XCTAssertEqual(counts.spacesSkipped, 0)
        XCTAssertEqual(ProfileManager.shared.spaces(for: ProfileManager.defaultID).map(\.name), ["Space", "space"],
                       "two Arc Spaces sharing a name are two Spaces: neither one's tabs may be dropped")
        let again = try await ArcImport.apply(scan(["Space", "space"]))
        XCTAssertEqual(again.spacesSkipped, 2, "a second import still adds nothing")
    }

    func testAnotherBrowsersSameNamedSpacesAndRenamedTabsAllArrive() async throws {
        var sidebar = scan(["Space", "space"]).sidebar
        let page = try XCTUnwrap(URL(string: "https://example.test/renamed"))
        sidebar.spaces.append(ArcSpace(id: "named", title: "Named", profileDirectory: "Default", theme: nil, pinned: [],
                                       today: [.tab(url: page, title: "Page", customName: "Mine"), .tab(url: page, title: "Other")]))
        var counts = ArcImport.Counts()
        try await ArcImport.write(sidebar: sidebar, into: ProfileManager.defaultID, validate: { true }, counts: &counts)
        let spaces = ProfileManager.shared.spaces(for: ProfileManager.defaultID)
        XCTAssertEqual(spaces.map(\.name), ["Space", "space", "Named"])
        XCTAssertEqual(counts.spacesSkipped, 0)
        XCTAssertEqual(spaces.last?.layout?.tabs.map(\.customName), ["Mine", nil], "a rename is kept as one, and only it")
    }

    func testPlaceholderWithTabsIsKept() async throws {
        let manager = ProfileManager.shared
        var placeholder = manager.createSpace(name: profileName, in: ProfileManager.defaultID)
        placeholder.tabURLs = [try XCTUnwrap(URL(string: "https://example.test/keep"))]
        XCTAssertTrue(manager.updateSpace(placeholder))

        _ = try await ArcImport.apply(scan([profileName, "Work"]))

        let spaces = manager.spaces(for: ProfileManager.defaultID)
        XCTAssertTrue(spaces.contains { $0.id == placeholder.id }, "A Space holding tabs must not be deleted")
        XCTAssertEqual(spaces.filter { $0.name == profileName }.count, 1, "A real Space of the same name still wins")
    }

    func testPlaceholderWithAnEmptyFolderIsKept() async throws {
        let manager = ProfileManager.shared
        let placeholder = manager.createSpace(name: profileName, in: ProfileManager.defaultID)
        var shape = Pins()
        shape.entries = [Pins.Entry(row: .folder(Folder(name: "Keep")))]
        let key = TabStore.shapeKey(.pinned, space: placeholder.id, profileID: ProfileManager.defaultID)
        UserDefaults.vane.set(try JSONEncoder().encode(shape), forKey: key)
        defer { UserDefaults.vane.removeObject(forKey: key) }

        _ = try await ArcImport.apply(scan([profileName, "Work"]))

        XCTAssertTrue(manager.spaces(for: ProfileManager.defaultID).contains { $0.id == placeholder.id },
                      "A Space holding a folder is not a placeholder")
    }
}
