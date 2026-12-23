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

    /// A tab switch retires the prepared neighbours. They are refreshed, not built again; a
    /// neighbour whose own rows changed is, when its list is lazy.
    func testATabSwitchRefreshesThePreparedNeighbours() async throws {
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
        let first = try await prepared()
        let kept = Array(monitor.preparedSlides.values)     // or a new one could take an old one's address
        store.current = tabs[1].id
        let second = try await prepared()
        XCTAssertEqual(first, second)

        var edited = spaces[2]
        edited.tabURLs.removeFirst()
        manager.updateSpace(edited)
        let third = try await prepared()
        XCTAssertEqual(first[spaces[0].id], third[spaces[0].id])
        XCTAssertNotEqual(first[edited.id], third[edited.id])
        withExtendedLifetime(kept) {}
    }
}
