import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import vane

/// Opt-in (VANE_UI_PERFORMANCE=1): frame gaps and page resizes while ⌘S slides a
/// text-heavy page. Prints numbers for A/B runs; asserts only that the slide lands.
@MainActor final class SidebarToggleMotionTests: XCTestCase {
    private final class Probe: NSObject {
        var stamps: [CFTimeInterval] = []
        var widths: [CGFloat] = []
        weak var web: WKWebView?
        @MainActor @objc func tick(_ link: CADisplayLink) {
            stamps.append(CACurrentMediaTime())
            if let web { widths.append(web.frame.width) }
        }
    }

    func testSidebarToggleMotion() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VANE_UI_PERFORMANCE"] == "1")
        try XCTSkipIf(Motion.reduced, "Measures full motion")
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Sidebar toggle motion").id
        addTeardownBlock { @MainActor in
            try await NativeFixtureProfileCleanup.release([profile])
            _ = manager.delete(profile)
        }
        let space = Space(name: "Motion", profileID: profile)
        XCTAssertTrue(manager.saveSpaces([space], for: profile))
        let store = TabStore(profileID: profile, space: space, session: [])
        store.sharingReady = false
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                                styleMask: [.titled, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        store.sidebarShown = true
        let tab = store.newBlankTab(loading: URL(string: "about:blank"))
        store.palette = nil
        let host = BrowserWindowHost(shown: ShownStore(store))
        window.contentView = host
        window.level = .floating
        window.orderFrontRegardless()
        SharedTabs.refreshPresentation()
        defer {
            window.orderOut(nil); window.contentView = nil; store.window = nil; window.close()
            store.spaceGesture.monitor.remove(); store.librarySwipeMonitor.remove()
            let tabs = store.tabs
            store.dropStashes(); TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs); tabs.forEach { $0.tearDown() }
        }
        try await compatibilityWait {
            host.layoutSubtreeIfNeeded()
            return window.occlusionState.contains(.visible) && tab.web.window === window && tab.web.bounds.width > 100
        }
        let paragraph = String(repeating: "Reflowing words wrap differently at every width. ", count: 40)
        let body = (0..<400).map { "<p style='display:flex;gap:4px'><span>\($0)</span><span>\(paragraph)</span></p>" }.joined()
        tab.web.loadHTMLString("<html><body style='font:15px -apple-system'>\(body)</body></html>", baseURL: nil)
        try await compatibilityWait { !tab.web.isLoading }
        try await Task.sleep(for: .milliseconds(500))

        let probe = Probe()
        probe.web = tab.web
        let link = window.displayLink(target: probe, selector: #selector(Probe.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let interval = max(1.0 / 240, window.screen.map { 1.0 / Double(max(1, $0.maximumFramesPerSecond)) } ?? 1.0 / 60)
        var gaps: [Double] = [], dropped = 0, resizes = 0
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(150))
            probe.stamps.removeAll(); probe.widths.removeAll()
            store.toggleSidebar()
            try await Task.sleep(for: .milliseconds(450))
            let deltas = zip(probe.stamps.dropFirst(), probe.stamps).map { $0 - $1 }
            gaps.append(contentsOf: deltas)
            dropped += deltas.reduce(0) { $0 + max(0, Int(($1 / interval).rounded()) - 1) }
            resizes += zip(probe.widths.dropFirst(), probe.widths).filter { abs($0 - $1) > 0.5 }.count
        }
        let sorted = gaps.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
        print("SIDEBAR_TOGGLE_MOTION hz=\(Int((1 / interval).rounded())) toggles=10 frames=\(gaps.count) dropped=\(dropped) over33ms=\(gaps.filter { $0 > 0.033 }.count) p95ms=\(String(format: "%.1f", p95 * 1000)) maxms=\(String(format: "%.1f", (sorted.last ?? 0) * 1000)) pageResizes=\(resizes)")
        XCTAssertTrue(store.sidebarShown, "An even number of toggles lands open")
    }
}
