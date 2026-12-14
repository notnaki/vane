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

    /// A page can open the bubble under a double-click it asked for, so a grant that lands
    /// sooner than this after it appears is ignored. Chrome waits about as long.
    nonisolated static let armDelay: Duration = .milliseconds(500)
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
        let positioningView = anchor ?? content
        let bounds = positioningView.bounds
        // A collapsed sidebar or a script-created window may have no address control.
        // Keep the bubble in the requester's chrome instead of pointing into page content.
        let rect = anchor != nil ? bounds : NSRect(
            x: bounds.minX + min(150, bounds.width / 2),
            y: positioningView.isFlipped ? bounds.minY : bounds.maxY - 1,
            width: 1, height: 1)
        let respond: (NSApplication.ModalResponse) -> Void = { [weak self] in
            guard let self, Self.accepts($0, shownAt: shownAt) else { return }
            finish($0)
        }
        let view = (self.content?(respond) ?? AnyView(PermissionPromptContent(
            message: messageText, information: informativeText,
            persistentAllowTitle: persistentAllowTitle, icon: symbol, respond: respond)))
            .frame(width: min(width, max(180, content.bounds.width - 24)))
        let controller = NSHostingController(rootView: view)
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        popover.animates = !Motion.reduced
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            shownAt = .now
            popover.show(relativeTo: rect, of: positioningView, preferredEdge: .minY)
            // Keyboard users must be able to answer. Return and Escape both mean Not Now, so
            // keystrokes meant for the page can only deny, never grant.
            if window.isKeyWindow, let bubble = controller.view.window {
                bubble.makeKey()
                bubble.makeFirstResponder(controller.view)
            }
            if !popover.isShown { finish(.abort) }
        }
    }

    package func finish(_ response: NSApplication.ModalResponse) {
        guard let continuation else { aborted = true; return }
        self.continuation = nil
        popover.animates = !Motion.reduced
        popover.close()
        continuation.resume(returning: response)
    }

    package func popoverDidClose(_ notification: Notification) { finish(.abort) }
}

private struct PermissionPromptContent: View {
    let message: String
    let information: String
    let persistentAllowTitle: String
    let icon: String
    let respond: (NSApplication.ModalResponse) -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: .circle)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: 14, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button { respond(.abort) } label: {
                    Text("Not Now")
                }
                .buttonStyle(PermissionButtonStyle())
                .keyboardShortcut(.defaultAction)
                .background {
                    Button("Not Now") { respond(.abort) }
                        .keyboardShortcut(.cancelAction)
                        .frame(width: 0, height: 0).opacity(0)
                        .accessibilityHidden(true)
                }
                Button { respond(.alertFirstButtonReturn) } label: {
                    Text("Allow")
                }
                .buttonStyle(PermissionButtonStyle(emphasized: true))
                .help("Allow Once, until this tab navigates or closes. More choices are available in the context menu.")
                .contextMenu {
                    Button("Allow Once") { respond(.alertFirstButtonReturn) }
                    // Empty for a question with nothing to remember (file access).
                    if !persistentAllowTitle.isEmpty { Button(persistentAllowTitle) { respond(.alertSecondButtonReturn) } }
                    Divider()
                    Button("Don’t Allow") { respond(.alertThirdButtonReturn) }
                }
                .accessibilityAction(named: persistentAllowTitle.isEmpty ? "Allow Once" : persistentAllowTitle) {
                    respond(persistentAllowTitle.isEmpty ? .alertFirstButtonReturn : .alertSecondButtonReturn)
                }
                .accessibilityAction(named: "Don’t Allow") { respond(.alertThirdButtonReturn) }
            }
            .font(.system(size: 14, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.8))
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Site permission")
        .accessibilityHint(information)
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
                .background(.primary.opacity(pressed ? 0.3 : hovering ? 0.24 : emphasized ? 0.21 : 0.04),
                            in: .rect(cornerRadius: 6))
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .padding(-3)
                    } else if emphasized {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(.black.opacity(0.5), lineWidth: 0.5)
                    }
                }
                .contentShape(.rect(cornerRadius: 6))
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
