import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class UIAnimationSettingsTests: XCTestCase {
    func testSliderStepsMapToSupportedSpeedsAndTheirDurations() {
        TestEnvironment.prepare()
        let key = UIAnimation.sidebar.key
        let old = UserDefaults.vane.object(forKey: key)
        defer {
            if let old { UserDefaults.vane.set(old, forKey: key) }
            else { UserDefaults.vane.removeObject(forKey: key) }
        }
        let stops: [(Double, Double)] = [
            (0, 0.25), (1, 0.5), (2, 0.75), (3, 1), (4, 1.5), (5, 2), (6, 3), (7, 4),
        ]
        for (step, speed) in stops {
            XCTAssertEqual(UIAnimation.step(for: speed), step)
            UserDefaults.vane.set(UIAnimation.speed(atStep: step), forKey: key)
            XCTAssertEqual(UIAnimation.sidebar.duration(1), 1 / speed, accuracy: 0.0001)
        }
        XCTAssertEqual(UIAnimation.speed(atStep: -1), 0.25)
        XCTAssertEqual(UIAnimation.speed(atStep: 8), 4)
        XCTAssertEqual(UIAnimation.speed(atStep: 3.8), 1.5)
        XCTAssertEqual(UIAnimation.speed(atStep: .nan), 1)
        XCTAssertEqual(UIAnimation.step(for: 99), 3)
    }

    func testInvalidStoredSpeedsFallBackToDefault() throws {
        let name = "vane-animation-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults.dropScratchSuite(name) }
        for invalid in [0.0, -1, 0.1, 100, .infinity, .nan] {
            defaults.set(invalid, forKey: UIAnimation.sidebar.key)
            XCTAssertEqual(UIAnimation.sidebar.speed(in: defaults), 1)
        }
        defaults.set("broken", forKey: UIAnimation.sidebar.key)
        XCTAssertEqual(UIAnimation.sidebar.speed(in: defaults), 1)
    }

    func testResetOneAndResetAllPreserveUnrelatedPreferences() throws {
        let name = "vane-animation-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults.dropScratchSuite(name) }
        defaults.set("https://example.com", forKey: "homepage")
        defaults.set(2.0, forKey: UIAnimation.sidebar.key)
        defaults.set(0.5, forKey: UIAnimation.surfaces.key)
        UIAnimation.sidebar.reset(in: defaults)
        XCTAssertEqual(UIAnimation.sidebar.speed(in: defaults), 1)
        XCTAssertEqual(UIAnimation.surfaces.speed(in: defaults), 0.5)
        UIAnimation.resetAll(in: defaults)
        XCTAssertNil(defaults.object(forKey: UIAnimation.surfaces.key))
        XCTAssertEqual(defaults.string(forKey: "homepage"), "https://example.com")
    }

    func testSlowClosingStillRemovesBulkTabsOnTheInputTurn() {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let key = UIAnimation.tabClosing.key
        let old = UserDefaults.vane.object(forKey: key)
        let store = TabStore(isPrivate: true, profileID: UUID(), session: [])
        store.sharingReady = false
        let tabs = (0..<12).map { index in
            let tab = vane.Tab(isPrivate: true, profileID: store.profileID)
            tab.park(url: URL(string: "https://example.test/animation/\(index)")!,
                     Parked(title: "Animation tab \(index)"))
            return tab
        }
        defer {
            if let old { UserDefaults.vane.set(old, forKey: key) }
            else { UserDefaults.vane.removeObject(forKey: key) }
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            tabs.forEach { $0.tearDown() }
            SharedTabs.release(tabs)
        }
        store.tabs = tabs
        store.syncShapes()
        store.current = nil
        UserDefaults.vane.set(0.25, forKey: key)
        XCTAssertEqual(store.archiveToday(tabs.map(\.id)), 12)
        XCTAssertTrue(store.tabs.isEmpty, "Slower fades must not delay Clear’s model mutation")
        XCTAssertTrue(tabs.allSatisfy(\.tornDown))
    }

}
