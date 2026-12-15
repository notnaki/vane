import AppKit
import SwiftUI
import XCTest
@testable import vane

/// The sidebar's rows live in native owners of their own, so a change of Light or Dark Mode
/// has to be carried to them: a title drawn in the old mode's ink is unreadable on the new
/// ground.
@MainActor final class SidebarRowAppearanceTests: XCTestCase {
    @Observable final class Model { var theme = SpaceChromeTheme() }
    final class Seen { var scheme: [String: ColorScheme] = [:]; var theme: SpaceChromeTheme?; let source = NSObject() }

    struct Row: View {
        let id: String
        let seen: Seen
        @Environment(\.colorScheme) private var scheme
        @Environment(\.spaceChromeTheme) private var theme
        var body: some View {
            let _ = seen.scheme[id] = scheme
            let _ = seen.theme = theme
            HStack(spacing: 0) {
                Rectangle().fill(Look.ink(1))
                // A folder's chevron: a native layer of its own, in the ink it inherits.
                NativeSidebarDecoration(.turn(degrees: 0), reduced: true) { Rectangle() }
                    .foregroundStyle(Look.ink(1))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    struct Rows: View {
        let model: Model
        let seen: Seen
        var body: some View {
            let rows = ["A", "B"].map { SidebarRows.Row(visible: .init(entry: .init(row: .tab($0)), depth: 0), tab: nil) }
            ScrollView {
                NativeCachedSidebarBatchSectionRows(rows: rows, modelIDs: ["A", "B"],
                                                    stability: .init(source: seen.source)) { row, _, _ in
                    Row(id: row.id, seen: seen)
                }
            }
            .environment(\.spaceChromeTheme, model.theme)
            .frame(width: 240, height: 300)
        }
    }

    override func setUp() async throws { TestEnvironment.prepare() }

    func testRowsFollowTheWindowsAppearance() throws {
        let model = Model(), seen = Seen()
        let hosting = NSHostingView(rootView: Rows(model: model, seen: seen))
        hosting.frame = NSRect(x: 0, y: 0, width: 240, height: 300)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.appearance = NSAppearance(named: .aqua)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
        }
        /// The ink the first row is drawn in at `x`: 0 black, 1 white.
        func ink(at x: CGFloat) throws -> CGFloat {
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / hosting.bounds.width
            return try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: Int(10 * scale))?.usingColorSpace(.deviceGray)).whiteComponent
        }
        func check(_ scheme: ColorScheme, _ step: String) throws {
            settle()
            XCTAssertEqual(seen.scheme["A"], scheme, step)
            XCTAssertEqual(seen.scheme["B"], scheme, step)
            XCTAssertEqual(try ink(at: 60), scheme == .dark ? 1 : 0, accuracy: 0.1, "title, \(step)")
            XCTAssertEqual(try ink(at: 180), scheme == .dark ? 1 : 0, accuracy: 0.1, "chevron, \(step)")
        }

        try check(.light, "first drawn")
        window.appearance = NSAppearance(named: .darkAqua)
        try check(.dark, "first switch")
        window.appearance = NSAppearance(named: .aqua)
        try check(.light, "switched back")
        // A Space's theme edit changes the theme and the window in one turn.
        model.theme = SpaceChromeTheme(space: nil, fallback: "#FF0000")
        window.appearance = NSAppearance(named: .darkAqua)
        try check(.dark, "with a theme change")
        XCTAssertEqual(seen.theme, model.theme, "the rows wear the new theme")
        model.theme = SpaceChromeTheme(space: nil, fallback: "#00FF00")
        try check(.dark, "a theme change alone")
        XCTAssertEqual(seen.theme, model.theme, "the rows wear the new theme on its own")
    }
}
