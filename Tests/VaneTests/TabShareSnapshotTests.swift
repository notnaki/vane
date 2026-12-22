import AppKit
import SwiftUI
import XCTest
@testable import vane
@testable import VaneMedia

/// Renders the picker and the sharing bar to PNGs for a visual check, light and dark. The
/// window is never ordered in; it only says it is key, so controls draw as they do in the
/// window the picker really sits in. Runs only when VANE_TAB_SHARE_SNAPSHOT_DIR names a folder.
@MainActor final class TabShareSnapshotTests: XCTestCase {
    func testPickerAndBarSnapshots() throws {
        guard let folder = ProcessInfo.processInfo.environment["VANE_TAB_SHARE_SNAPSHOT_DIR"] else {
            throw XCTSkip("Set VANE_TAB_SHARE_SNAPSHOT_DIR to render the snapshots")
        }
        let profile = UUID()
        let requester = Tab(profileID: profile)
        requester.title = "Weekly sync – Google Meet"
        let tabs = ["Quarterly roadmap – Google Slides", "Vane – GitHub", "Release notes draft – Docs",
                    "Lo-fi beats to code to – YouTube", "Apple Developer Documentation"].map { title in
            let tab = Tab(profileID: profile)
            tab.title = title
            return tab
        }
        let request = TabShareService.Request(requester: requester, site: "meet.google.com", candidates: tabs,
                                              wantsAudio: true, preferCurrentTab: false)
        let session = TabShares.Session(source: tabs[0], requester: requester, site: "meet.google.com", audio: true,
                                        surfaceSwitching: true)
        TabShares.shared.add(session)
        defer { TabShares.shared.remove(session) }

        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (pane, label) in [(TabSharePicker.Pane.tab, "tab"), (.window, "window")] {
                let picker = TabSharePicker(request: request, pane: pane) { _ in }
                try render(picker.frame(width: 600, height: 390, alignment: .top).background(.regularMaterial),
                           size: NSSize(width: 600, height: 390), appearance: appearance,
                           to: "\(folder)/picker-\(label)-\(name).png")
            }
            for (tab, label) in [(tabs[0], "source"), (requester, "requester"), (tabs[1], "other")] {
                try render(TabShareBar(tab: tab).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                               .background(Color(nsColor: .textBackgroundColor)),
                           size: NSSize(width: 900, height: 90), appearance: appearance,
                           to: "\(folder)/bar-\(label)-\(name).png")
            }
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to path: String) throws {
        let window = KeyLookingWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}

/// Never ordered in and never made key: it only answers as the key window does.
private final class KeyLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}
