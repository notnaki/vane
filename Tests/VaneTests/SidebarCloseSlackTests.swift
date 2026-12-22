import AppKit
import SwiftUI
import XCTest
@testable import vane

/// Closing a tab at the bottom of a scrolled sidebar must not shrink the content while
/// the pointer is still there, or the offset clamps and every row above jumps down.
@MainActor final class SidebarCloseSlackTests: XCTestCase {
    func testHoveredSidebarHoldsItsHeightUntilThePointerLeaves() {
        let viewport = SidebarViewportHeight()
        viewport.measure(800)
        XCTAssertEqual(viewport.held, 0, "nothing is held without the pointer")
        viewport.hover(true)
        XCTAssertEqual(viewport.held, 800)
        viewport.measure(760)
        XCTAssertEqual(viewport.held, 800, "a close keeps the slack")
        viewport.measure(840)
        XCTAssertEqual(viewport.held, 840, "a new tab still grows it")
        viewport.hover(false)
        XCTAssertEqual(viewport.held, 0)
    }

    @Observable final class Model { var ids = (0..<20).map { "tab\($0)" } }

    struct Sidebar: View {
        let model: Model
        var body: some View {
            let rows = model.ids.map { SidebarRows.Row(visible: .init(entry: .init(row: .tab($0)), depth: 0), tab: nil) }
            SpaceSectionsLayout(retainsRows: true) { EmptyView() } rows: {
                NativeCachedSidebarBatchSectionRows(rows: rows, modelIDs: Set(model.ids)) { row, _, _ in
                    Text(row.id).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(width: 240, height: 300)
        }
    }

    /// The layers' motion once carried a scroll clamp the held height had prevented: every
    /// row jumped up and slid back on each close, then snapped down as the pointer left.
    func testHeldCloseDoesNotCarryAClampAndLeavingSlidesToIt() throws {
        TestEnvironment.prepare()
        let mode = BatterySaver.shared.mode
        BatterySaver.shared.setMode(.off)
        defer { BatterySaver.shared.setMode(mode) }
        try XCTSkipIf(Motion.reduced, "system Reduce Motion is on")
        let model = Model()
        let hosting = NSHostingView(rootView: Sidebar(model: model))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 240, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        func settle(_ seconds: TimeInterval) {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
            hosting.layoutSubtreeIfNeeded()
        }
        settle(0.3)
        let scroll = try XCTUnwrap(SidebarSectionsViewport.scrollView(in: hosting))
        let marker = try XCTUnwrap(views(in: hosting).compactMap { $0 as? SidebarSectionsViewport.Marker }.first)
        let viewport = try XCTUnwrap(marker.viewport)
        let document = try XCTUnwrap(scroll.documentView)
        func clamps() -> [CGFloat] {
            (document.layer?.animationKeys() ?? []).filter { $0.hasPrefix("vane.sidebarFlip.clamp") }
                .compactMap { (document.layer?.animation(forKey: $0) as? CABasicAnimation)?.fromValue as? CGFloat }
        }
        viewport.hover(true)
        settle(0.05)
        let end = document.frame.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(end, 100)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: end))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(0.05)

        Motion.animate(Look.tabClose) { _ = model.ids.remove(at: 15) }
        settle(0.03)
        XCTAssertEqual(scroll.contentView.bounds.minY, end, accuracy: 0.5, "held: the offset stays")
        XCTAssertEqual(clamps(), [], "nothing clamped, so nothing above the tab may move")

        settle(0.3)
        viewport.hover(false)
        settle(0.03)
        let clamped = end - scroll.contentView.bounds.minY
        XCTAssertEqual(clamped, Look.rowHeight + Look.rowGap, accuracy: 0.5)
        XCTAssertEqual(clamps().count, 1)
        XCTAssertEqual(abs(clamps().first ?? 0), clamped, accuracy: 0.5, "leaving slides by what it clamps")
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
}
