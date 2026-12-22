import AppKit
import ObjectiveC
import SwiftUI

/// Keeps app and window switches from laying the browser window out again.
///
/// SwiftUI answers a window gaining or losing key by re-issuing its whole environment to every
/// hosting view, whether or not a value changed, and each mounted view that reads any of it
/// updates. In the browser window that is every row of the sidebar, of the prepared swipe
/// captures and of each parked profile: 230–300 ms per switch on a full profile, twice per
/// round trip. Pinning `controlActiveState` does not help, since the re-issue itself is the
/// cost; the hosts have to not hear about it.
///
/// Vane's chrome looks the same in an inactive window, so nothing in it needs the news. The
/// one view that does, the keyboard focus ring, watches its window with `KeyWindowReader`.
@MainActor enum WindowActivation {
    /// SwiftUI's three ways in. Any one left standing still pays the full price.
    static let selectors = ["windowDidChangeKey", "windowDidChangeMain", "_windowChangedKeyState"]
        .map(NSSelectorFromString)
    private static var deaf = Set<ObjectIdentifier>()

    /// Every instance of `host`'s class stops hearing about activation. Its root must be
    /// `drawnActive()`, or it keeps whichever state it was mounted in. If a macOS release
    /// renames one of the three, this does nothing and switching is slow again, not wrong.
    static func ignore<Content: View>(in host: NSHostingView<Content>) {
        let cls: AnyClass = type(of: host)
        // A plain NSHostingView's class is shared with windows that do want to know.
        guard cls != NSHostingView<Content>.self, deaf.insert(ObjectIdentifier(cls)).inserted else { return }
        let methods = selectors.compactMap { class_getInstanceMethod(cls, $0) }
        guard methods.count == selectors.count else { return }
        let nothing: @convention(block) (AnyObject) -> Void = { _ in }
        for method in methods {
            class_addMethod(cls, method_getName(method), imp_implementationWithBlock(nothing), method_getTypeEncoding(method))
        }
    }
}

extension View {
    /// The look of an active window, whatever the window is doing. See `WindowActivation`.
    func drawnActive() -> some View {
        environment(\.controlActiveState, .key).environment(\.appearsActive, true)
    }
}

/// Reports whether the window it sits in is key, for a view under a host that ignores activation.
struct KeyWindowReader: NSViewRepresentable {
    @Binding var isKey: Bool

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) { view.changed = { isKey = $0 } }

    final class Reader: NSView {
        var changed: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(keyChanged), name: name, object: window)
            }
            // Not during the SwiftUI update that is mounting this view.
            DispatchQueue.main.async { [weak self] in self?.keyChanged() }
        }
        @objc private func keyChanged() { changed?(window?.isKeyWindow == true) }
    }
}
