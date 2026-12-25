import XCTest
@testable import vane
@testable import VaneImport

/// The layout is Arc 1.176.1's, as crabrowser/cra measured it against a real export.
@MainActor final class ArcExportFileTests: XCTestCase {
    private let export = """
    # Work

    ## Favorites
    - https://mail.example.com/
    - https://news.example.com/story

    ## Projects
    - https://example.com/board

    ### Specs
    - https://example.com/spec

    #### Drafts
    - https://example.com/draft

    ## Empty

    ## Favorites
    - https://example.com/in-a-folder

    # Home

    ## Favorites
    - https://shop.example.com/

    """

    private func page(_ address: String, _ title: String = "") -> ArcRow { .tab(url: URL(string: address)!, title: title) }

    func testSpacesFoldersAndLooseTabsKeepTheirPlaces() {
        let spaces = ArcExportFile.parse(export).spaces
        XCTAssertEqual(spaces.map(\.title), ["Work", "Home"])
        XCTAssertEqual(spaces[0].pinned, [
            page("https://mail.example.com/"), page("https://news.example.com/story"),
            .folder(name: "Projects", rows: [
                page("https://example.com/board"),
                .folder(name: "Specs", rows: [page("https://example.com/spec"),
                                              .folder(name: "Drafts", rows: [page("https://example.com/draft")])])]),
            .folder(name: "Empty", rows: []),
            .folder(name: "Favorites", rows: [page("https://example.com/in-a-folder")])])
        XCTAssertEqual(spaces[1].pinned, [page("https://shop.example.com/")])
        XCTAssertTrue(spaces.allSatisfy { $0.today.isEmpty })
    }

    func testWindowsLineEndsUnnamedSpacesAndMarkdownLinks() {
        let spaces = ArcExportFile.parse("\u{FEFF}# \r\n\r\n## Favorites\r\n- [A [b] page](https://example.com/a_(b))\r\n").spaces
        XCTAssertEqual(spaces.map(\.title), ["Space"])
        XCTAssertEqual(spaces.first?.pinned, [page("https://example.com/a_(b)", "A [b] page")])
    }

    func testOnlyWebPagesComeIn() {
        let spaces = ArcExportFile.parse("""
        - https://example.com/before-any-space
        # Work
        ## Favorites
        - javascript:alert(1)
        - file:///etc/passwd
        - easel://board
        - some words
        - https://example.com/
        """).spaces
        XCTAssertEqual(spaces.map(\.pinned), [[page("https://example.com/")]])
    }

    /// The walks over the folders call themselves, so one nested thousands deep must end somewhere.
    func testDeepFoldersEndAtALimitAndKeepTheirTabs() {
        func depth(_ rows: [ArcRow]) -> Int {
            rows.map { if case .folder(_, let kids, _) = $0 { 1 + depth(kids) } else { 0 } }.max() ?? 0
        }
        let text = "# Work\n" + (2...100).map { String(repeating: "#", count: $0) + " F\n" }.joined() + "- https://example.com/deep\n"
        let rows = ArcExportFile.parse(text).spaces[0].pinned
        XCTAssertEqual(depth(rows), 31)
        XCTAssertEqual(ArcSidebar.flatten(rows).count, 1)
    }

    func testAnotherFileIsRefused() throws {
        TestEnvironment.prepare()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("# Shopping\n\n## Groceries\n- milk\n- eggs\n".utf8).write(to: file)
        XCTAssertThrowsError(try ArcExportFile.read(file))
        try Data(export.utf8).write(to: file)
        XCTAssertEqual(try ArcExportFile.read(file).spaces.count, 2)
    }

    func testImportingTwiceAddsEachSpaceOnce() async throws {
        TestEnvironment.prepare()
        let profile = ProfileManager.shared.create(name: "Export \(UUID())")
        defer { _ = ProfileManager.shared.delete(profile.id) }
        let sidebar = ArcExportFile.parse(export)
        let first = try await ArcExportFile.apply(sidebar, into: profile.id)
        XCTAssertEqual(first.spaces, 2)
        let second = try await ArcExportFile.apply(sidebar, into: profile.id)
        XCTAssertEqual([second.spaces, second.spacesSkipped], [0, 2])
        let work = try XCTUnwrap(ProfileManager.shared.spaces(for: profile.id).first { $0.name == "Work" })
        XCTAssertEqual(work.pinnedTabURLs?.count, 6)
        XCTAssertTrue(work.tabURLs.isEmpty)
    }

    /// A profile made for the import starts with an empty Space named after it.
    func testASpaceNamedLikeTheNewProfilesEmptyOneComesIn() async throws {
        TestEnvironment.prepare()
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Work \(UUID())")
        defer { _ = manager.delete(profile.id) }
        let empty = try XCTUnwrap(manager.ensureSpaces(for: profile).first)
        XCTAssertEqual(empty.name, profile.name)
        let sidebar = ArcExportFile.parse("# \(profile.name)\n- https://example.com/\n")
        let counts = try await ArcExportFile.apply(sidebar, into: profile.id)
        XCTAssertEqual([counts.spaces, counts.spacesSkipped], [1, 0])
        let spaces = manager.spaces(for: profile.id)
        XCTAssertEqual(spaces.map(\.name), [profile.name])
        XCTAssertNotEqual(spaces.first?.id, empty.id)
        XCTAssertEqual(spaces.first?.pinnedTabURLs?.count, 1)
    }
}
