import AppKit
import SwiftUI

/// A drop-in for the parts of `NSAlert` Vane uses, drawn in the permission popover's look
/// (symbol in a circle, medium title, `PermissionButtonStyle` buttons) instead of the stock
/// alert. Same responses (`.alertFirstButtonReturn`…), same `window`, `accessoryView`,
/// suppression checkbox, `runModal` and `beginSheetModal`, so a rare screen moves over by
/// changing its type and naming a symbol.
///
/// ponytail: button titles and keys are read once, when the alert is shown — every caller
/// configures before presenting. Only `isEnabled` follows changes while visible.
@MainActor package final class StyledAlert {
    @MainActor
    package final class Button: ObservableObject {
        package var title: String
        /// "\r" is the default button, "\u{1b}" the cancel one, "" neither — as on NSButton.
        package var keyEquivalent: String
        package var hasDestructiveAction = false
        /// Live: a type-to-confirm field can enable the button while the card is up.
        @Published package var isEnabled = true
        init(title: String, keyEquivalent: String) { self.title = title; self.keyEquivalent = keyEquivalent }
    }

    package var messageText = ""
    package var informativeText = ""
    package var alertStyle: NSAlert.Style = .warning
    /// An SF Symbol. Nil picks one from `alertStyle`.
    package var symbol: String?
    package var accessoryView: NSView?
    /// SwiftUI content under the text, for screens that are more than a question.
    package var accessory: AnyView?
    /// What `accessory` says, as plain text, for code holding only the window (tests that
    /// answer a prompt by its content).
    package var accessoryText = ""
    package var showsSuppressionButton = false
    package let suppressionButton: NSButton? = NSButton(checkboxWithTitle: "Don’t ask again", target: nil, action: nil)
    package private(set) var buttons: [Button] = []
    /// Content width; grows to fit a wider accessory view.
    package var width: CGFloat = 380
    /// Asked before a button press closes the card; false keeps it open (the caller shows
    /// why in its accessory). Nil closes on every press, as NSAlert does.
    package var shouldClose: ((NSApplication.ModalResponse) -> Bool)?

    /// The card's window, which knows its card: tests and accessibility tooling holding only
    /// the sheet can reach `press(_:)` and the text.
    package final class Panel: NSPanel {
        weak var alert: StyledAlert?

        /// Escape on a card with no button for it. Return's button is then the only one, or
        /// the one that changes nothing ("Go Back", "Don’t Allow", a "Cancel" put first).
        override package func cancelOperation(_ sender: Any?) {
            guard let alert, let button = alert.buttons.first(where: { $0.keyEquivalent == "\u{1b}" })
                    ?? alert.buttons.first(where: { $0.keyEquivalent == "\r" }) else { return }
            alert.press(button.title)
        }
    }

    package init() { window.alert = self }

    package let window: Panel = {
        let panel = Panel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                            backing: .buffered, defer: true)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .alertPanel
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(kind)?.isHidden = true
        }
        return panel
    }()

    /// NSAlert's defaults: the first button answers Return, one titled Cancel answers Escape.
    @discardableResult
    package func addButton(withTitle title: String) -> Button {
        let key = buttons.isEmpty ? "\r" : title == "Cancel" ? "\u{1b}" : ""
        let button = Button(title: title, keyEquivalent: key)
        buttons.append(button)
        return button
    }

    private var resolvedSymbol: String {
        symbol ?? (alertStyle == .critical ? "exclamationmark.triangle.fill" : "questionmark.bubble")
    }

    func response(at index: Int) -> NSApplication.ModalResponse {
        NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
    }

    /// The card alone, for snapshots and for `prepare`.
    func content(respond: @escaping (NSApplication.ModalResponse) -> Void) -> some View {
        StyledAlertContent(title: messageText, detail: informativeText, symbol: resolvedSymbol,
                           critical: alertStyle == .critical, accessoryView: accessoryView,
                           accessory: accessory,
                           suppression: showsSuppressionButton ? suppressionButton : nil,
                           buttons: buttons.enumerated().map { index, button in
                               (button, { respond(self.response(at: index)) }) },
                           width: max(width, (accessoryView?.frame.width ?? 0)))
    }

    func prepare(_ respond: @escaping (NSApplication.ModalResponse) -> Void) {
        // The alert pop, unless the user asked for less motion (Reduce Motion or Battery Saver).
        window.animationBehavior = Motion.reduced ? .none : .alertPanel
        if buttons.isEmpty { addButton(withTitle: "OK") }
        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard self?.shouldClose?(response) ?? true else { return }
            respond(response)
        }
        pressed = answer
        // Translucent when the user asks for glass surfaces, like the popovers.
        let glass = UserDefaults.vane.object(forKey: SidebarToolPreferences.glassKey) as? Bool ?? Look.mac
        let transparency = UserDefaults.vane.object(forKey: SidebarToolPreferences.glassTransparencyKey) as? Double
            ?? SidebarToolPreferences.defaultGlassTransparency
        window.isOpaque = !glass
        window.backgroundColor = glass ? .clear : .windowBackgroundColor
        let host = NSHostingView(rootView: content(respond: answer)
            .background {
                if glass { WindowGlass(material: .popover).overlay(Look.panelFill.opacity(1 - transparency)) }
            })
        // The hidden titlebar is still a safe area; without this every card gets ~28 pt of
        // empty space above its title on top of the 18 pt padding.
        host.safeAreaRegions = []
        window.contentView = host
        window.setContentSize(host.fittingSize)
    }

    private var pressed: ((NSApplication.ModalResponse) -> Void)?

    /// Presses the button titled `title` exactly as a click would: nothing while it is
    /// disabled or the card is not showing. False when there is no such button.
    @discardableResult
    func press(_ title: String) -> Bool {
        guard let index = buttons.firstIndex(where: { $0.title == title }), buttons[index].isEnabled,
              let pressed else { return false }
        pressed(response(at: index))
        return true
    }

    private func focusInitialResponder() {
        if let first = window.initialFirstResponder { window.makeFirstResponder(first) }
        // VoiceOver lands on a field or a button and says only that. NSAlert reads its text out.
        axAnnounce([messageText, informativeText].filter { !$0.isEmpty }.joined(separator: ". "))
    }

    /// Never call this from inside a SwiftUI action (a `Button` closure): SwiftUI queues the
    /// card's own button actions until that outer action returns, so no button works and the
    /// card cannot be closed (#1013). Present from a `Task` instead.
    @discardableResult
    package func runModal() -> NSApplication.ModalResponse {
        prepare { NSApp.stopModal(withCode: $0) }
        window.center()
        DispatchQueue.main.async { self.focusInitialResponder() }
        let response = NSApp.runModal(for: window)
        window.orderOut(nil)
        // The buttons' actions hold the alert; let the pair go once it is answered.
        window.contentView = nil
        pressed = nil
        return response
    }

    package func beginSheetModal(for parent: NSWindow,
                         completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        prepare { [weak self] response in
            guard let self, let parent = self.window.sheetParent else { return }
            parent.endSheet(self.window, returnCode: response)
        }
        parent.beginSheet(window) { [weak self, window] response in
            window.orderOut(nil)
            self?.pressed = nil
            // After the pressed button's action has returned: it runs inside this view.
            DispatchQueue.main.async { window.contentView = nil }
            completionHandler?(response)
        }
        focusInitialResponder()
    }

    package func beginSheetModal(for parent: NSWindow) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            beginSheetModal(for: parent) { continuation.resume(returning: $0) }
        }
    }
}

private struct StyledAlertContent: View {
    let title: String
    let detail: String
    let symbol: String
    let critical: Bool
    let accessoryView: NSView?
    let accessory: AnyView?
    let suppression: NSButton?
    let buttons: [(StyledAlert.Button, () -> Void)]
    let width: CGFloat
    @State private var suppressed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(critical ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary.opacity(0.8)))
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: .circle)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.primary.opacity(0.62))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            if let accessoryView {
                // Full card width, like the buttons; the view's own height.
                HostedAccessory(view: accessoryView)
                    .frame(maxWidth: .infinity, minHeight: accessoryView.frame.height,
                           maxHeight: accessoryView.frame.height)
            }
            if let accessory { accessory }
            if let suppression {
                Toggle(suppression.title, isOn: $suppressed)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .onChange(of: suppressed) { suppression.state = suppressed ? .on : .off }
            }
            HStack(spacing: 8) {
                // NSAlert's first button is the rightmost.
                ForEach(Array(buttons.enumerated().reversed()), id: \.offset) { _, item in
                    StyledAlertButton(button: item.0, action: item.1)
                }
            }
            .font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.85))
        .padding(18)
        .frame(width: width + 36)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

private struct StyledAlertButton: View {
    @ObservedObject var button: StyledAlert.Button
    let action: () -> Void

    var body: some View {
        let base = SwiftUI.Button(action: action) {
            Text(button.title)
                .foregroundStyle(button.hasDestructiveAction ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
        }
        .buttonStyle(PermissionButtonStyle(emphasized: button.keyEquivalent == "\r"))
        .disabled(!button.isEnabled)
        .opacity(button.isEnabled ? 1 : 0.5)
        // Type-to-confirm: the button wakes up as the word completes.
        .animation(Motion.reduced ? nil : Look.feedback, value: button.isEnabled)
        switch button.keyEquivalent {
        case "\r": base.keyboardShortcut(.defaultAction)
        case "\u{1b}": base.keyboardShortcut(.cancelAction)
        default: base
        }
    }
}

/// Facts as short rows under the text — one symbol and one line each — in place of a
/// paragraph. Set as a card's `accessory`.
package struct StyledAlertRows: View {
    package struct Row {
        let symbol: String
        package let text: String
        /// Nil draws the symbol in the card's ink; orange marks a warning.
        var tint: Color?
        package init(_ symbol: String, _ text: String, tint: Color? = nil) {
            self.symbol = symbol; self.text = text; self.tint = tint
        }
    }
    let rows: [Row]
    package init(rows: [Row]) { self.rows = rows }

    package var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: row.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(row.tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary.opacity(0.6)))
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text(row.text)
                        .font(.system(size: 12.5))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(.primary.opacity(0.04), in: .rect(cornerRadius: 8))
            }
        }
    }
}

/// A one-of-many choice as selectable rows, like `DeviceChooserList`. The caller reads
/// `selection.index` after the card closes.
package struct StyledAlertPicker: View {
    @MainActor package final class Selection: ObservableObject {
        @Published package var index: Int
        package init(_ index: Int = 0) { self.index = index }
    }
    package struct Row {
        let title: String
        var detail: String?
        package init(title: String, detail: String? = nil) { self.title = title; self.detail = detail }
    }
    let rows: [Row]
    @ObservedObject var selection: Selection
    /// Rows past this height scroll.
    var maxHeight: CGFloat = 200
    package init(rows: [Row], selection: Selection, maxHeight: CGFloat = 200) {
        self.rows = rows; self.selection = selection; self.maxHeight = maxHeight
    }

    package var body: some View {
        let rowHeight: CGFloat = rows.contains { $0.detail != nil } ? 46 : 30
        ScrollView {
            VStack(spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    SwiftUI.Button { selection.index = index } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                            if let detail = row.detail {
                                Text(detail).font(.system(size: 11.5)).foregroundStyle(.primary.opacity(0.55))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: rowHeight - 2, alignment: .leading)
                        .padding(.horizontal, 8)
                        .background(.primary.opacity(selection.index == index ? 0.21 : 0.04), in: .rect(cornerRadius: 8))
                        .contentShape(.rect(cornerRadius: 8))
                        .animation(Motion.reduced ? nil : Look.feedback, value: selection.index)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection.index == index ? .isSelected : [])
                }
            }
        }
        .frame(height: min(maxHeight, CGFloat(rows.count) * rowHeight))
    }
}

/// An AppKit accessory (text field, popup, scroll view) inside the card, at its own size.
private struct HostedAccessory: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView {
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// A vertical scroll view as tall as its content, up to `maxHeight`, for a list or log
/// in a `StyledAlert` accessory: short content does not leave a gap, long content scrolls.
package struct StyledAlertScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    package init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) { self.maxHeight = maxHeight; self.content = content() }

    package var body: some View {
        CappedHeight(maxHeight: maxHeight) {
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    private struct CappedHeight: Layout {
        let maxHeight: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let view = subviews.first else { return .zero }
            let ideal = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maxHeight))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// A small uppercase section heading inside a `StyledAlert` accessory.
package struct StyledAlertHeading: View {
    let title: String
    var warning = false
    package init(title: String, warning: Bool = false) { self.title = title; self.warning = warning }
    package var body: some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// A list row's background, as in the device chooser; orange for a warning.
    package func styledAlertRow(warning: Bool = false) -> some View {
        background(warning ? AnyShapeStyle(.orange.opacity(0.1)) : AnyShapeStyle(.primary.opacity(0.04)),
                   in: .rect(cornerRadius: 8))
    }
}

/// A button of an alert, macOS's or Vane's own.
@MainActor package protocol AlertButton: AnyObject, Sendable { var isEnabled: Bool { get set } }
extension NSButton: AlertButton {}
extension StyledAlert.Button: AlertButton {}
