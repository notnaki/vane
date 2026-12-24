import XCTest
@testable import vane

@MainActor final class SpacePreparationTargetsTests: XCTestCase {
    func testCyclingPastEitherEndPreparesTheWrappedSpace() {
        let profile = UUID()
        let strip = (0..<3).map { Space(name: "S\($0)", profileID: profile) }
        func targets(_ index: Int) -> [String] {
            SwipeMonitor.preparationTargets(around: index, in: strip).map { "\($0.space.name)\($0.direction)" }
        }
        XCTAssertEqual(targets(0), ["S21", "S11"])
        XCTAssertEqual(targets(1), ["S0-1", "S21"])
        XCTAssertEqual(targets(2), ["S1-1", "S0-1"])
        XCTAssertEqual(SwipeMonitor.preparationTargets(around: 0, in: Array(strip.prefix(2))).map(\.space.name), ["S1"])
        XCTAssertTrue(SwipeMonitor.preparationTargets(around: 0, in: Array(strip.prefix(1))).isEmpty)
        // Wrapping into another profile is a hop, which never slides.
        let other = strip + [Space(name: "P", profileID: UUID())]
        XCTAssertEqual(SwipeMonitor.preparationTargets(around: 0, in: other).map(\.space.name), ["S1"])
        XCTAssertEqual(SwipeMonitor.preparationTargets(around: 3, in: other).map(\.space.name), ["S2"])
    }

    /// Any change retires the prepared neighbours at once, but only a side whose own rows
    /// changed is handed new rows: this Space's after a tab switch, one neighbour's after an edit
    /// there, neither after a change that shows in no row. While something is locked, every one.
    func testAChangeRedrawsOnlyTheSidesItShowsIn() async throws {
        try XCTSkipIf(Motion.spaceReduced, "system Reduce Motion is on: nothing slides, so nothing is prepared")
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Prepared").id
        let urls = (0..<12).map { URL(string: "https://prepared.test/\($0)")! }
        let spaces = (0..<3).map { Space(name: "Prepared \($0)", profileID: profile, tabURLs: $0 == 1 ? [] : urls) }
        XCTAssertTrue(manager.saveSpaces(spaces, for: profile))
        let store = TabStore(profileID: profile, space: spaces[1], session: [])
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        store.sidebarShown = true
        let tabs = (0..<3).map { _ in store.newBlankTab(focus: false) }
        store.current = tabs[0].id
        store.palette = nil
        let host = BrowserWindowHost(shown: ShownStore(store))
        window.contentView = host
        window.visibleForTesting = true
        let monitor = store.spaceGesture.monitor
        defer {
            window.contentView = nil; store.window = nil; window.close()
            monitor.remove(); store.librarySwipeMonitor.remove()
            TabStore.all.removeAll { $0 === store }
            let tabs = store.everyTab; store.dropStashes(); SharedTabs.release(tabs)
            _ = manager.delete(profile)
        }
        func prepared() async throws -> [UUID: ObjectIdentifier] {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline,
                  monitor.preparedSlides.count < 2 || !monitor.preparedSlides.values.allSatisfy(\.preparedPopulationReady) {
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(monitor.preparedSlides.count, 2)
            XCTAssertTrue(monitor.preparedSlides.values.allSatisfy(\.preparedPopulationReady))
            return monitor.preparedSlides.mapValues(ObjectIdentifier.init)
        }
        // For the Space before and the one after: the capture that the trees of this Space and of that one were given.
        func drawn() throws -> [[SpacePreviewList?]] {
            try [spaces[0], spaces[2]].map { try XCTUnwrap(monitor.preparedSlides[$0.id]).drawnPreviews }
        }
        let first = try await prepared(), start = try drawn()
        let kept = Array(monitor.preparedSlides.values)     // or a new one could take an old one's address
        store.current = tabs[1].id
        XCTAssertTrue(monitor.preparedSlides.isEmpty)
        let second = try await prepared(), switched = try drawn()
        XCTAssertEqual(first, second)
        for side in 0...1 {
            XCTAssertNotEqual(start[side][0], switched[side][0])
            XCTAssertEqual(start[side][1], switched[side][1])
        }

        var space = spaces[2]
        space.tabURLs.removeFirst()
        manager.updateSpace(space)
        XCTAssertTrue(monitor.preparedSlides.isEmpty)
        let third = try await prepared(), edited = try drawn()
        XCTAssertEqual(first, third)
        XCTAssertEqual(edited[0], switched[0])
        XCTAssertEqual(edited[1][0], switched[1][0])
        XCTAssertNotEqual(edited[1][1], switched[1][1])
        XCTAssertEqual(edited[1][1]?.rows.today.count, 11)

        manager.objectWillChange.send()
        XCTAssertTrue(monitor.preparedSlides.isEmpty)
        _ = try await prepared()
        XCTAssertEqual(try drawn(), edited)

        let folder = Folder(name: "Secret", requiresAuthentication: true)
        store.todayShape = Pins(entries: [.init(row: .tab(tabs[1].id.uuidString)), .init(row: .tab(tabs[2].id.uuidString)),
            .init(row: .folder(folder)), .init(row: .tab(tabs[0].id.uuidString), parent: folder.id)])
        XCTAssertTrue(monitor.preparedSlides.isEmpty)
        _ = try await prepared()
        let locked = try drawn()
        XCTAssertEqual(locked[0][0]?.rows.today.count, 3)
        manager.objectWillChange.send()
        _ = try await prepared()
        let again = try drawn()
        for side in 0...1 {
            XCTAssertNotEqual(locked[side][0], again[side][0])
            XCTAssertNotEqual(locked[side][1], again[side][1])
        }
        withExtendedLifetime(kept) {}
    }
}
