import AppKit
import SwiftUI

/// A native, nonmodal permission bubble. The policy owner still validates the document
/// after this returns; closing the bubble is never a saved denial.
@MainActor package final class SitePermissionPrompt: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    let messageText: String
    let informativeText: String
    let persistentAllowTitle: String
    private let symbol: String
    private var width: CGFloat = 236
    /// What the bubble shows instead of the Allow question: a device chooser (serial port or HID).
    private var content: ((@escaping (NSApplication.ModalResponse) -> Void) -> AnyView)?
    private var continuation: CheckedContinuation<NSApplication.ModalResponse, Never>?
    /// Cancelled before the bubble was up (during the wait for an auto-hidden bar).
    private var aborted = false
    private var shownAt: ContinuousClock.Instant?
    /// When a page's own window or dialog last closed: a question starts its wait again then.
    package static var uncoveredAt: ContinuousClock.Instant? {
        didSet { for case let button as any AlertButton in held.allObjects { hold(button) } }
    }
    static func waits(from shown: ContinuousClock.Instant) -> ContinuousClock.Instant { max(shown, uncoveredAt ?? shown) }
    /// Put away while its tab is not the one on screen (`setAway`), still unanswered.
    package private(set) var isAway = false
    private weak var shownIn: NSWindow?
    private var shownFor: UUID?

    /// A page can open the bubble under a double-click it asked for, so a grant that lands
    /// sooner than this after it appears is ignored. Chrome waits about as long.
    package nonisolated static let armDelay: Duration = .milliseconds(500)
    private static let held = NSHashTable<AnyObject>.weakObjects()
    /// The same wait in an alert a page or an extension can raise, for the button that lets it
    /// go on: off for `armDelay` now, and again whenever a page's window closes.
    package static func hold(_ button: any AlertButton) {
        held.add(button)
        button.isEnabled = false
        let from = uncoveredAt
        // From the run loop's next turn, when the alert is up: drawing a long one can take a while.
        // Not a task: a modal alert opened from one runs no other until it is answered.
        RunLoop.main.perform(inModes: [.common]) { [weak button] in
            RunLoop.main.add(Timer(timeInterval: armDelay / .seconds(1), repeats: false) { [weak button] _ in
                // A window that closed since has started a wait of its own.
                MainActor.assumeIsolated { if from == uncoveredAt { button?.isEnabled = true } }
            }, forMode: .common)
        }
    }
    nonisolated static func accepts(_ response: NSApplication.ModalResponse, shownAt: ContinuousClock.Instant?,
                                    now: ContinuousClock.Instant = .now) -> Bool {
        let grants = response == .alertFirstButtonReturn || response == .alertSecondButtonReturn || response == .OK
        return !grants || shownAt.map { now - $0 >= armDelay } == true
    }

    package init(message: String, information: String, persistentAllowTitle: String, symbol: String) {
        self.messageText = message
        self.informativeText = information
        self.persistentAllowTitle = persistentAllowTitle
        self.symbol = symbol
        super.init()
        popover.behavior = .semitransient
        popover.delegate = self
    }

    package convenience init(width: CGFloat, content: @escaping (@escaping (NSApplication.ModalResponse) -> Void) -> AnyView) {
        self.init(message: "", information: "", persistentAllowTitle: "", symbol: "")
        self.width = width
        self.content = content
    }

    package func present(in window: NSWindow, tabID: UUID) async -> NSApplication.ModalResponse {
        guard var content = window.contentView, window.isVisible else { return .abort }
        var anchor = SitePermissionAnchor.find(tabID: tabID, in: content)
        // A Little Vane's auto-hidden bar is sliding back for this; point at it once it is in.
        if anchor == nil, LittleArc.store(of: window) != nil, UserDefaults.vane.bool(forKey: CompactBar.prefKey) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !aborted, !Task.isCancelled, let now = window.contentView, window.isVisible else { return .abort }
            content = now
            anchor = SitePermissionAnchor.find(tabID: tabID, in: content)
        }
        let (positioningView, rect) = Self.position(anchor: anchor, in: content)
        shownIn = window
        shownFor = tabID
        let respond: (NSApplication.ModalResponse) -> Void = { [weak self] in
            guard let self, Self.accepts($0, shownAt: shownAt.map { Self.waits(from: $0) }) else { return }
            finish($0)
        }
        let view = (self.content?(respond) ?? PermissionsHooks.promptContent(
            messageText, informativeText, persistentAllowTitle, symbol, true, respond))
            .frame(width: min(width, max(180, content.bounds.width - 24)))
            // The popover's own material lets a pale page wash out the question.
            .background(PopoverGround())
        let controller = NSHostingController(rootView: view)
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        popover.animates = !Motion.reduced
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            shownAt = .now
            popover.show(relativeTo: rect, of: positioningView, preferredEdge: .minY)
            takeKeyboard(from: window)
            if !popover.isShown { finish(.abort) }
        }
    }

    /// Keyboard users must be able to answer. Return and Escape both mean Not Now, so
    /// keystrokes meant for the page can only deny, never grant.
    private func takeKeyboard(from window: NSWindow) {
        guard window.isKeyWindow, let view = popover.contentViewController?.view, let bubble = view.window else { return }
        bubble.makeKey()
        bubble.makeFirstResponder(view)
        if !messageText.isEmpty { axAnnounce(messageText) }
    }

    /// A collapsed sidebar or a script-created window may have no address control.
    /// Keep the bubble in the requester's chrome instead of pointing into page content.
    private static func position(anchor: NSView?, in content: NSView) -> (NSView, NSRect) {
        let positioningView = anchor ?? content
        let bounds = positioningView.bounds
        let rect = anchor != nil ? bounds : NSRect(
            x: bounds.minX + min(150, bounds.width / 2),
            y: positioningView.isFlipped ? bounds.minY : bounds.maxY - 1,
            width: 1, height: 1)
        return (positioningView, rect)
    }

    /// Takes the bubble away while its tab is not on screen, unanswered, and puts it back
    /// when it is — Chrome's tab-scoped dialogs do the same. Back, it is armed afresh
    /// (`armDelay`), so a click aimed at the page as it reappears cannot answer it.
    package func setAway(_ away: Bool) {
        guard continuation != nil, away != isAway else { return }
        isAway = away
        if away {
            popover.animates = false
            popover.close()
            return
        }
        guard let window = shownIn, window.isVisible, let content = window.contentView, let tabID = shownFor else {
            finish(.abort); return
        }
        let (view, rect) = Self.position(anchor: SitePermissionAnchor.find(tabID: tabID, in: content), in: content)
        popover.animates = !Motion.reduced
        shownAt = .now
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        takeKeyboard(from: window)
        if !popover.isShown { finish(.abort) }
    }

    package func finish(_ response: NSApplication.ModalResponse) {
        guard let continuation else { aborted = true; return }
        self.continuation = nil
        popover.animates = !Motion.reduced
        popover.close()
        continuation.resume(returning: response)
    }

    package func popoverDidClose(_ notification: Notification) {
        if isAway { return }
        finish(.abort)
    }
}

/// A wash over a popover's whole bubble. A background on the content stops short of the arrow,
/// so this one sits in the popover's frame view, which clips it to the bubble's outline.
private struct PopoverGround: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Anchor() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Wash: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.6).cgColor
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class Anchor: NSView {
        private let wash = Wash()
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            wash.removeFromSuperview()
            guard let content = window?.contentView, let frame = content.superview else { return }
            wash.frame = frame.bounds
            wash.autoresizingMask = [.width, .height]
            frame.addSubview(wash, positioned: .below, relativeTo: content)
        }
    }
}

package struct PermissionButtonStyle: ButtonStyle {
    var emphasized = false

    package init(emphasized: Bool = false) { self.emphasized = emphasized }

    package func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed, emphasized: emphasized)
    }

    private struct Face: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        let emphasized: Bool
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ObservedObject private var batterySaver = BatterySaver.shared
        @State private var hovering = false
        private var reduced: Bool { reduceMotion || batterySaver.isActive }

        var body: some View {
            label
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(.primary.opacity(pressed ? 0.3 : hovering ? 0.24 : emphasized ? 0.21 : 0.08),
                            in: .capsule)
                .overlay {
                    if focused {
                        Capsule()
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .padding(-3)
                    }
                }
                .contentShape(.capsule)
                .onHover { hovering = $0 }
                .animation(reduced ? nil : Look.feedback, value: hovering)
                .animation(reduced ? nil : .easeOut(duration: UIAnimation.feedback.duration(0.08)), value: pressed)
                .transaction { if reduced { $0.disablesAnimations = true } }
        }
    }
}

/// An invisible AppKit rectangle in the address control. Resolve it in the requesting
/// window, since a shared tab can also have controls in windows showing its snapshot.
struct SitePermissionAnchor: NSViewRepresentable {
    let tabID: UUID

    func makeNSView(context: Context) -> NSView { Anchor(tabID: tabID) }
    func updateNSView(_ view: NSView, context: Context) { (view as? Anchor)?.tabID = tabID }

    @MainActor private final class Anchor: NSView {
        var tabID: UUID
        init(tabID: UUID) { self.tabID = tabID; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    static func find(tabID: UUID, in view: NSView) -> NSView? {
        guard !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return nil }
        if let anchor = view as? Anchor, anchor.tabID == tabID { return anchor }
        for child in view.subviews {
            if let anchor = find(tabID: tabID, in: child) { return anchor }
        }
        return nil
    }
}
