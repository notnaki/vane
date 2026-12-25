import AppKit
import SwiftUI
import vane

struct TidyPreviewSheet: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var store: TabStore
    let preview: TidyPreview
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [TidyTabs.Group]
    @State private var excluded = Set<UUID>()
    @State private var message = ""

    init(store: TabStore, preview: TidyPreview) {
        self.store = store
        self.preview = preview
        _groups = State(initialValue: preview.groups)
    }

    private var proposed: [TidyTabs.Group] {
        TidyTabs.reviewed(groups.map {
            .init(name: $0.name, tabIDs: $0.tabIDs.filter { !excluded.contains($0) })
        }, in: store)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: Look.cardInset) {
                    ForEach(groups.indices, id: \.self) { index in
                        folder(index)
                    }
                }
                .padding(.horizontal, Look.paneMargin)
                .padding(.bottom, Look.cardInset)
            }
            .scrollIndicators(.automatic)
            footer
        }
        .frame(width: 520, height: 540)
        .font(Look.text)
        .foregroundStyle(Look.inkPrimary)
        .background(Look.panelFill)
        .background(TidyPreviewBackgroundDismissal { dismiss() }.allowsHitTesting(false))
        .vaneMotionPolicy()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Look.cardInset) {
            Image(systemName: "folder.badge.gearshape")
                .font(Look.icon)
                .foregroundStyle(Look.inkSecondary)
                .frame(width: Look.pillHeight, height: Look.pillHeight)
                .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.pillRadius))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Look.rowGap) {
                Text("Tidy preview").font(Look.dialogTitle)
                Text("Rename folders and choose the tabs to include.")
                    .font(Look.footnote).foregroundStyle(Look.inkSecondary)
            }
        }
        .padding(.horizontal, Look.paneMargin)
        .padding(.top, Look.paneMargin)
        .padding(.bottom, Look.paneMargin - Look.inset)
    }

    private func folder(_ index: Int) -> some View {
        let tabs = groups[index].tabIDs.compactMap { id in
            store.tabs.first { $0.id == id && !store.isTabLocked(id) }
        }
        let count = tabs.filter { !excluded.contains($0.id) }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Look.rowSpacing) {
                Image(systemName: "folder")
                    .font(Look.icon).foregroundStyle(Look.inkSecondary)
                    .accessibilityHidden(true)
                TextField("Folder name", text: $groups[index].name)
                    .textFieldStyle(.plain).font(Look.folderTitle)
                    .accessibilityLabel("Group \(index + 1) name")
                    .help("Rename this folder")
                Text("\(count) \(count == 1 ? "tab" : "tabs")")
                    .font(Look.caption).monospacedDigit()
                    .foregroundStyle(Look.inkSecondary)
                    .fixedSize()
            }
            .padding(.horizontal, Look.cardInset)
            .padding(.vertical, Look.rowInset)
            .background(chromeTheme.controlFill)

            VStack(alignment: .leading, spacing: Look.listRowGap) {
                ForEach(tabs) { tab in
                    TidyPreviewTabRow(tab: tab, included: Binding(
                        get: { !excluded.contains(tab.id) },
                        set: { on in
                            Motion.list {
                                if on { excluded.remove(tab.id) } else { excluded.insert(tab.id) }
                            }
                        }))
                }
                if count < 2 {
                    Label("Choose at least two tabs to create this folder.", systemImage: "info.circle")
                        .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                        .padding(Look.rowInset)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, Look.inset)
            .padding(.vertical, Look.listRowGap)
        }
        .background(chromeTheme.cardFill)
        .clipShape(.rect(cornerRadius: Look.pillRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Look.pillRadius)
                .strokeBorder(Look.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Look.cardInset) {
            Rectangle().fill(Look.hairline).frame(height: 1)
            if !preview.isCurrent(in: store) {
                Label("Tabs changed. Cancel and run Tidy again.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Look.warning)
            } else if !message.isEmpty {
                Text(message).foregroundStyle(Look.inkSecondary)
            }
            HStack(alignment: .center, spacing: Look.cardInset) {
                VStack(alignment: .leading, spacing: Look.captionGap) {
                    Text("\(proposed.count) \(proposed.count == 1 ? "folder" : "folders") · \(proposed.flatMap(\.tabIDs).count) tabs")
                        .font(Look.heading).monospacedDigit()
                    Text("Other tabs stay in place.")
                        .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply Groups") { apply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(proposed.isEmpty || !preview.isCurrent(in: store))
            }
            .controlSize(.large)
        }
        .font(Look.footnote)
        .padding(.horizontal, Look.paneMargin)
        .padding(.bottom, Look.paneMargin)
    }

    private func apply() {
        guard preview.isCurrent(in: store) else {
            message = "Tabs changed since this proposal. Cancel and run Tidy again."
            axAnnounce(message)
            return
        }
        let count = applyTidyGroups(proposed, to: store)
        guard count > 0 else { message = "Nothing to tidy"; axAnnounce(message); return }
        dismiss()
    }
}

/// Native sheets block their owner's controls. Consume the whole background click before
/// dismissing on release, so the browser never receives the click that closed the preview.
private struct TidyPreviewBackgroundDismissal: NSViewRepresentable {
    let dismiss: () -> Void

    func makeNSView(context: Context) -> BackgroundClickView { BackgroundClickView(dismiss: dismiss) }
    func updateNSView(_ view: BackgroundClickView, context: Context) { view.dismiss = dismiss }
    static func dismantleNSView(_ view: BackgroundClickView, coordinator: ()) {
        MainActor.assumeIsolated { view.stop() }
    }

    final class BackgroundClickView: NSView {
        var dismiss: () -> Void
        private var monitor: Any?
        private var pressedOutside = false

        init(dismiss: @escaping () -> Void) {
            self.dismiss = dismiss
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("not in a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self, let sheet = window, let parent = sheet.sheetParent,
                      parent.attachedSheet === sheet, sheet.attachedSheet == nil else { return event }
                let outside = event.window === parent
                    && !sheet.frame.contains(parent.convertPoint(toScreen: event.locationInWindow))
                if event.type == .leftMouseDown {
                    pressedOutside = outside
                    return outside ? nil : event
                }
                guard pressedOutside else { return event }
                pressedOutside = false
                if outside { dismiss() }
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pressedOutside = false
        }
    }
}
