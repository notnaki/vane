import AppKit
import SwiftUI
import XCTest
@testable import vane

private final class MovesView: NSView {
    var moves = 0
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); moves += 1 }
}
private struct Native: NSViewRepresentable {
    let view: MovesView
    func makeNSView(context: Context) -> MovesView { view }
    func updateNSView(_ view: MovesView, context: Context) {}
}
private final class Blocked: ObservableObject { @Published var on = false }
private struct Root: View {
    @ObservedObject var blocked: Blocked
    let view: MovesView
    var body: some View { Native(view: view).frame(width: 50, height: 50).hitBlocked(blocked.on).frame(width: 200, height: 200) }
}

@MainActor final class HitBlockedTests: XCTestCase {
    /// `allowsHitTesting` moved native views out of the window and back on every flip.
    func testBlockingTakesHitsWithoutMovingNativeViews() {
        let view = MovesView(), blocked = Blocked()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Root(blocked: blocked, view: view))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let center = NSPoint(x: 100, y: 100), moves = view.moves
        XCTAssertTrue(host.hitTest(center) === view)
        blocked.on = true; host.layoutSubtreeIfNeeded()
        XCTAssertFalse(host.hitTest(center) === view)
        blocked.on = false; host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.hitTest(center) === view)
        XCTAssertEqual(view.moves, moves)
        window.contentView = nil
    }
}
