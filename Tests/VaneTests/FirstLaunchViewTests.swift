import AppKit
import SwiftUI
import Vision
import XCTest
@testable import vane
@testable import VaneWindows

@MainActor final class FirstLaunchViewTests: XCTestCase {
    func testSetupStartsWithoutChromeAndCompletesOnlyOnAnExplicitFinish() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { retire(store) }
        var completions = 0
        let setup = FirstLaunchSetup(store: store, finish: { completions += 1 })
        XCTAssertFalse(setup.showsSetupControls)
        setup.advance()
        XCTAssertTrue(setup.showsSetupControls)
        XCTAssertEqual(setup.step, .tabs)
        setup.back()
        XCTAssertFalse(setup.showsSetupControls)
        for _ in 1..<WelcomeStep.allCases.count { setup.advance() }
        XCTAssertEqual(setup.step, .ready)
        XCTAssertEqual(completions, 0)
        setup.advance()
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(store.tabs.isEmpty)
    }

    private func makeStore() -> TabStore {
        TabStore(space: Spaces.resolve(nil, for: ProfileManager.shared.active), session: [])
    }
    private func retire(_ store: TabStore) {
        TabStore.all.removeAll { $0 === store }
        SharedTabs.release(store.tabs)
    }
}
