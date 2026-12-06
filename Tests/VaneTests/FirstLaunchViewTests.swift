import AppKit
import SwiftUI
import Vision
import XCTest
@testable import vane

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

    func testChoicesAndTheProductionThemeEditorPersistSettings() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { retire(store) }
        let engine = Search.current
        defer { Search.current = engine }
        var completions = 0
        let setup = FirstLaunchSetup(store: store, finish: { completions += 1 })
        setup.chooseColor("#7AA982")
        XCTAssertEqual(store.currentSpace?.colorHex, "#7AA982")
        XCTAssertEqual(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == store.currentSpaceID }?.colorHex, "#7AA982")
        setup.chooseEngine(Search.builtIn.first { $0.id == "duckduckgo" }!)
        XCTAssertEqual(Search.current.id, "duckduckgo")
        var edited = try! XCTUnwrap(store.currentSpace)
        Spaces.setPalette([ThemeColor(red: 0.2, green: 0.4, blue: 0.8), ThemeColor(red: 0.7, green: 0.3, blue: 0.6)], on: &edited)
        edited.tint = 0.7
        edited.grain = 0.3
        setup.applySpace(edited)
        XCTAssertEqual(Spaces.palette(of: store.currentSpace!).count, 2)
        XCTAssertEqual(store.currentSpace?.tint, 0.7)
        XCTAssertEqual(store.currentSpace?.grain, 0.3)
        XCTAssertEqual(completions, 0)
    }

    private func makeStore() -> TabStore {
        TabStore(space: Spaces.resolve(nil, for: ProfileManager.shared.active), session: [])
    }
    private func retire(_ store: TabStore) {
        TabStore.all.removeAll { $0 === store }
        SharedTabs.release(store.tabs)
    }
}
