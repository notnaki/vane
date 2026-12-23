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
        let folder = try snapshotFolder()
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

    /// The yellow line round the shared page with the bar on and off, under a window's title-bar
    /// safe area as the card really sits, and round the shared tab's rows.
    func testOutlineSnapshots() throws {
        let folder = try snapshotFolder()
        let profile = UUID()
        let store = TabStore(profileID: profile, space: Space(name: "Outline snapshots", profileID: profile), session: [])
        defer { TabStore.all.removeAll { $0 === store } }
        let tabs = ["Quarterly roadmap – Google Slides", "Vane – GitHub"].map { title in
            let tab = Tab(profileID: profile)
            tab.title = title
            return tab
        }
        let session = TabShares.Session(source: tabs[0], requester: tabs[1], site: "meet.google.com", audio: true)
        TabShares.shared.add(session)
        defer { TabShares.shared.remove(session); tabs[0].developer = false }

        func card() -> some View {
            DeveloperFrame(tab: tabs[0]) { TabShareBar(tab: tabs[0]); Color.white }
                .modifier(TabShareOutline(on: true))
                .clipShape(.rect(cornerRadius: Look.pageRadius))
                .padding(12)
                .background(Color(white: 0.1))
                .ignoresSafeArea()
        }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let size = NSSize(width: 600, height: 160)
            tabs[0].developer = false
            try render(card(), size: size, appearance: appearance, titled: true, to: "\(folder)/outline-\(name).png")
            tabs[0].developer = true
            try render(card(), size: size, appearance: appearance, titled: true, to: "\(folder)/outline-developer-\(name).png")
            tabs[0].developer = false
            let split = try XCTUnwrap(Split(tabs: tabs.map(\.id)))
            let rows = VStack(spacing: Look.rowGap) {
                ForEach([true, false], id: \.self) { selected in
                    ForEach(tabs, id: \.id) { tab in
                        SidebarTabPresentation(store: store, tab: tab, returnHovering: .constant(false), pr: nil, action: {},
                                               selected: selected && tab === tabs[0], ticked: false, previewing: true, renaming: false)
                    }
                    PaneStrip(store: store, split: split, panes: tabs, selected: selected, ticked: false)
                }
            }
            try render(rows.padding(8).background(Color(white: name == "dark" ? 0.2 : 0.9)),
                       size: NSSize(width: 260, height: 260), appearance: appearance, to: "\(folder)/rows-\(name).png")
        }
    }

    func testCallPopoutSnapshot() throws {
        let folder = try snapshotFolder()
        for width in [CGFloat(420), 720] {
            let panel = CallPopoutWindow(frame: NSRect(x: 0, y: 0, width: width, height: 560), back: {}, dismiss: {})
            defer { panel.close() }
            panel.appearance = NSAppearance(named: .darkAqua)
            let content = try XCTUnwrap(panel.contentView)
            content.layoutSubtreeIfNeeded()
            print("POPOUT", width, panel.frame, content.frame)
            try write(content, to: "\(folder)/popout-\(Int(width)).png")
        }
    }

    private func snapshotFolder() throws -> String {
        guard let folder = ProcessInfo.processInfo.environment["VANE_TAB_SHARE_SNAPSHOT_DIR"] else {
            throw XCTSkip("Set VANE_TAB_SHARE_SNAPSHOT_DIR to render the snapshots")
        }
        return folder
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name,
                                 titled: Bool = false, to path: String) throws {
        let window = KeyLookingWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: titled ? [.titled, .fullSizeContentView] : .borderless,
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
        try write(host, to: path)
    }

    private func write(_ host: NSView, to path: String) throws {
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
