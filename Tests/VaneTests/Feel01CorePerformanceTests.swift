import AppKit
import Combine
import XCTest
@testable import vane

@MainActor final class Feel01CorePerformanceTests: XCTestCase {
    func testManualFlushDoesNotLoseSubsequentUpdatesBeforeQueuedFlushRuns() async throws {
        TestEnvironment.prepare()
        let profile = UUID()
        let space = Space(name: "Coalescing fixture", profileID: profile)
        let first = TabStore(profileID: profile, space: space, session: [])
        let second = TabStore(profileID: profile, space: space, session: [])
        defer {
            let tabs = first.everyTab + second.everyTab
            TabStore.all.removeAll { $0 === first || $0 === second }
            SharedTabs.flush()
            SharedTabs.release(tabs)
            Store.forget(profile)
            ExtensionHost.forget(profile)
        }
        let one = first.newBlankTab(focus: false), two = first.newBlankTab(focus: false)
        SharedTabs.flush()
        XCTAssertEqual(second.tabs.map(\.id), [one.id, two.id])
        let three = first.newBlankTab(focus: false)
        let deadline = ContinuousClock.now + .seconds(3)
        while second.tabs.count != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(second.tabs.map(\.id), [one.id, two.id, three.id])
        XCTAssertFalse(first.sharedUpdateQueued)
        XCTAssertTrue(second.tabs.allSatisfy { $0.existingWeb == nil })
    }

}
