import AppKit
import SwiftUI
import XCTest
@testable import vane

/// Switching to or from Vane must not lay the browser window out again.
@MainActor final class WindowActivationTests: XCTestCase {
    /// Never ordered in; says it is key when told to.
    private final class Window: NSWindow {
        var key = false
        override var isKeyWindow: Bool { key }
        override var isMainWindow: Bool { key }
        // What SwiftUI reads the state from.
        @objc func hasKeyAppearance() -> Bool { key }
        @objc func hasMainAppearance() -> Bool { key }
        @objc(_hasKeyAppearance) func privateKeyAppearance() -> Bool { key }
        @MainActor func switchKey() {
            key.toggle()
            let names = key ? [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification]
                : [NSWindow.didResignKeyNotification, NSWindow.didResignMainNotification]
            for name in names { NotificationCenter.default.post(name: name, object: self) }
            contentView?.perform(NSSelectorFromString("_windowChangedKeyState"))
        }
    }
    private final class Seen { var states: [ControlActiveState] = [] }
    private struct Probe: View {
        let seen: Seen
        @Environment(\.controlActiveState) private var state
        var body: some View {
            let _ = seen.states.append(state)
            Color.clear
        }
    }

    /// Stands in for a native switch, which redraws on this.
    private final class Control: NSView {
        var heard = 0
        @objc(_windowChangedKeyState) func keyStateChanged() { heard += 1 }
    }
    private struct Native: NSViewRepresentable {
        let control: Control
        func makeNSView(context: Context) -> Control { control }
        func updateNSView(_ view: Control, context: Context) {}
    }

    override func setUp() async throws { TestEnvironment.prepare() }

    private func mount(_ view: NSView) -> Window {
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless],
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        settle(window)
        return window
    }
    private func settle(_ window: Window) {
        for _ in 0..<3 { window.layoutIfNeeded(); RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }

    func testACommandBringsItsWindowOutOfTheDock() {
        XCTAssertTrue(Windows.raises(hasKey: false, targetIsKey: false, keyIsAttached: false, targetInDock: true))
        XCTAssertFalse(Windows.raises(hasKey: false, targetIsKey: false, keyIsAttached: false))
        XCTAssertTrue(Windows.raises(hasKey: true, targetIsKey: false, keyIsAttached: false))
        XCTAssertFalse(Windows.raises(hasKey: true, targetIsKey: false, keyIsAttached: true))
    }

    func testIgnoringHostsAreNotLaidOutBySwitching() {
        // The control: SwiftUI still answers activation with a layout of the whole root. If
        // this fails, macOS stopped doing that and `WindowActivation` can go.
        let plain = Seen(), control = NSHostingView(rootView: Probe(seen: plain))
        let controlWindow = mount(control)
        controlWindow.switchKey()
        XCTAssertTrue(control.needsLayout)
        settle(controlWindow)
        XCTAssertEqual(plain.states.last, .key)

        let quiet = Seen(), host = BrowserHostingView(rootView: Probe(seen: quiet).drawnActive())
        WindowActivation.ignore(in: host)
        let window = mount(host)
        XCTAssertEqual(quiet.states.last, .key, "drawn active though its window is not")
        let drawn = quiet.states.count
        for _ in 0..<4 {
            window.switchKey()
            XCTAssertFalse(host.needsLayout)
            settle(window)
        }
        XCTAssertEqual(quiet.states.count, drawn)
    }

    func testNativeControlsBelowStillHearIt() {
        let control = Control()
        let host = BrowserHostingView(rootView: Native(control: control).drawnActive())
        WindowActivation.ignore(in: host)
        let window = mount(host)
        XCTAssertTrue(control.isDescendant(of: host))
        control.heard = 0
        window.switchKey()
        XCTAssertEqual(control.heard, 1)
        XCTAssertFalse(host.needsLayout)
    }

    func testOtherHostsOfTheSameContentStillHearIt() {
        let quiet = BrowserHostingView(rootView: Probe(seen: Seen()))
        WindowActivation.ignore(in: quiet)
        let plain = NSHostingView(rootView: Probe(seen: Seen()))
        WindowActivation.ignore(in: plain)  // refused: the class is everyone's
        let window = mount(plain)
        window.switchKey()
        XCTAssertTrue(plain.needsLayout)
    }

    func testReaderFollowsItsWindow() {
        final class Box { var values: [Bool] = [] }
        let box = Box()
        let reader = KeyWindowReader.Reader(frame: .zero)
        reader.changed = { box.values.append($0) }
        let window = mount(reader)
        XCTAssertEqual(box.values.last, false)
        window.switchKey()
        XCTAssertEqual(box.values.last, true)
        window.switchKey()
        XCTAssertEqual(box.values.last, false)
        window.contentView = nil
        let count = box.values.count
        window.switchKey()
        XCTAssertEqual(box.values.count, count)
    }
}
