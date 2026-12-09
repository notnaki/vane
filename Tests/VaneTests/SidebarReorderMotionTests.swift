import AppKit
import SwiftUI
import XCTest
@testable import vane

/// A reorder of rows in separate native owners is played once, by Core Animation. SwiftUI
/// also sliding the same rows doubled their travel, so they shot past their slots on drop.
@MainActor final class SidebarReorderMotionTests: XCTestCase {
    @Observable final class Model { var ids: [String] = []; var tick = 0 }

    struct Rows: View {
        let model: Model
        var body: some View {
            let _ = model.tick
            let rows = model.ids.map { SidebarRows.Row(visible: .init(entry: .init(row: .tab($0)), depth: 0), tab: nil) }
            ScrollView {
                NativeCachedSidebarBatchSectionRows(rows: rows, modelIDs: Set(model.ids)) { row, _, _ in
                    Text(row.id).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .nativeSidebarFlipMotion()
            .frame(width: 240, height: 300)
        }
    }

    func testReorderIsCarriedOnceNotAlsoSlidBySwiftUI() {
        let model = Model()
        model.ids = ["A"]
        let (hosting, window) = host(model)
        defer { window.orderOut(nil) }
        func run(_ seconds: TimeInterval) {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
        }
        run(0.5)
        // A tab arriving at the top starts an owner of its own, as new tabs do.
        Motion.list { model.ids = ["B", "A"] }
        run(0.8)
        let hosts = views(in: hosting).filter { String(describing: type(of: $0)).contains("NativeSidebarBatchHostingView") }
        XCTAssertEqual(hosts.count, 2, "each row in its own owner; reduced=\(Motion.reduced) saver=\(BatterySaver.shared.isActive) window=\(hosting.window != nil)")
        func rowOrigins() -> [CGFloat] {
            hosts.flatMap { views(in: $0).filter { $0 is NativeSidebarRowLayoutView } }
                .map { $0.convert(CGPoint.zero, to: nil).y }.sorted()
        }
        let rest = rowOrigins()
        XCTAssertEqual(rest.count, 2)

        Motion.list { model.ids = ["A", "B"] }
        run(0.03)
        // Mid-motion, SwiftUI has already laid both rows where they rest...
        XCTAssertEqual(rowOrigins(), rest, "SwiftUI must not slide rows that Core Animation carries")
        // ...and each owner's layer travels exactly one slot.
        let pitch = Look.rowHeight + Look.rowGap
        let travels = hosts.compactMap { host -> CGFloat? in
            let keys = host.layer?.animationKeys()?.filter { $0.hasPrefix("vane.sidebarFlip") } ?? []
            return keys.compactMap { (host.layer?.animation(forKey: $0) as? CABasicAnimation)?.fromValue as? CGFloat }.first
        }.sorted()
        XCTAssertEqual(travels, [-pitch, pitch])
        // An unanimated update during the motion must not hand the rows back to SwiftUI.
        model.tick += 1
        run(0.03)
        XCTAssertEqual(rowOrigins(), rest, "a refresh mid-motion must not revive SwiftUI's slide")
    }

    /// Rows sharing one owner travel unequally, so SwiftUI still slides them itself.
    func testRowsSharingAnOwnerStillSlideInSwiftUI() {
        let model = Model()
        model.ids = ["A", "B"]
        let (hosting, window) = host(model)
        defer { window.orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        func rowOrigins() -> [CGFloat] {
            views(in: hosting).filter { $0 is NativeSidebarRowLayoutView }.map { $0.convert(CGPoint.zero, to: nil).y }.sorted()
        }
        let rest = rowOrigins()
        Motion.list { model.ids = ["B", "A"] }
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertNotEqual(rowOrigins(), rest, "a shared owner's rows slide in SwiftUI")
    }

    /// Both tests need motion: CI runners can be in Battery Saver, which turns it off.
    override func setUpWithError() throws {
        TestEnvironment.prepare()
        let mode = BatterySaver.shared.mode
        BatterySaver.shared.setMode(.off)
        addTeardownBlock { @MainActor in BatterySaver.shared.setMode(mode) }
        try XCTSkipIf(Motion.reduced, "system Reduce Motion is on")
    }

    private func host(_ model: Model) -> (NSHostingView<Rows>, NSWindow) {
        let hosting = NSHostingView(rootView: Rows(model: model))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 240, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        return (hosting, window)
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
}
