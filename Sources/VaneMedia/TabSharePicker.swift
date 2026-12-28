import AppKit
import SwiftUI
import WebKit
import vane

/// Chrome's "Choose what to share" dialog, in Vane's permission bubble: Tab, Window and
/// Entire Screen along the top (`displaySurface` picks the one it opens on, and
/// `monitorTypeSurfaces: "exclude"` takes Entire Screen away); for Tab, the tabs on the left
/// and a preview of the one picked on the right; "Also share tab audio" at the foot, on as in
/// Chrome. Window and Entire Screen have nothing to list here, because macOS asks which one in
/// its own picker straight after.
struct TabSharePicker: View {
    enum Pane: String, CaseIterable, Identifiable {
        case tab = "Tab", window = "Window", screen = "Entire Screen"
        var id: Self { self }
    }

    let request: TabShareService.Request
    let respond: (TabShareService.Choice) -> Void
    @State private var pane = Pane.tab
    @State private var selection: UUID?
    @State private var audio = true
    @State private var preview: NSImage?
    /// The tabs listed, kept current while the picker is up (`Request.live`), as Chrome's
    /// list follows tabs opening and closing; the preview of the picked one refreshes too.
    @State private var candidates: [Tab]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    init(request: TabShareService.Request, pane: Pane? = nil, respond: @escaping (TabShareService.Choice) -> Void) {
        self.request = request
        self.respond = respond
        _pane = State(initialValue: pane ?? request.pane)
        _selection = State(initialValue: request.preferCurrentTab ? request.candidates.first?.id : nil)
        _candidates = State(initialValue: request.candidates)
    }

    private var picked: Tab? { selection.flatMap { id in candidates.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Choose what to share with \(request.site)")
                    .font(.system(size: 14, weight: .medium))
                Text("\(request.site) will be able to see the contents of your screen")
                    .font(Look.caption).foregroundStyle(.secondary)
            }
            Picker("Share", selection: $pane) {
                ForEach(Pane.allCases.filter { $0 != .screen || request.screens }) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ZStack {
                switch pane {
                case .tab: tabs.transition(.opacity)
                case .window: handOff(symbol: "macwindow", text: "macOS shows the windows you can share next.").transition(.opacity)
                case .screen: handOff(symbol: "display", text: "macOS asks which screen to share next.").transition(.opacity)
                }
            }
            .frame(height: 220)
            .animation(reduced ? nil : Look.quick, value: pane)
            HStack(spacing: 8) {
                if pane == .tab && request.wantsAudio {
                    Toggle("Also share tab audio", isOn: $audio)
                        .toggleStyle(.switch).controlSize(.mini)
                        .font(Look.caption)
                }
                Spacer(minLength: 0)
                Button { respond(.cancel) } label: { Text("Cancel") }
                    .buttonStyle(PermissionButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 96)
                // No default key: a keystroke meant for the page must not be able to share.
                Button { share() } label: { Text("Share") }
                    .buttonStyle(PermissionButtonStyle(emphasized: true))
                    .disabled(pane == .tab && picked == nil)
                    .opacity(pane == .tab && picked == nil ? 0.5 : 1)
                    .frame(width: 96)
            }
            .font(.system(size: 14, weight: .semibold))
        }
        .padding(12)
        // Once a second while up; one task for the picker's life, not a publisher per body.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                refresh()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Screen sharing request from \(request.site)")
    }

    private func refresh() {
        guard let live = request.live else { return }
        let now = live()
        if now.map(\.id) != candidates.map(\.id) {
            candidates = now
            if let selection, !now.contains(where: { $0.id == selection }) { self.selection = nil }
        }
        if pane == .tab, picked != nil { Task { await loadPreview(keeping: true) } }
    }

    private func share() {
        switch pane {
        case .tab: if let picked { respond(.tab(picked, audio: audio && request.wantsAudio)) }
        case .window, .screen: respond(.system)
        }
    }

    private var tabs: some View {
        HStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(candidates, id: \.id) { tab in
                        Button { selection = tab.id } label: { TabShareRow(tab: tab, picked: selection == tab.id) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection == tab.id ? .isSelected : [])
                    }
                }
            }
            .overlay {
                if candidates.isEmpty {
                    Text("No other tabs to share.").font(Look.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 300)
            .animation(reduced ? nil : Look.feedback, value: selection)
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let preview {
                        Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 4)).padding(4)
                            .transition(.opacity)
                    } else if let picked {
                        Image(nsImage: picked.favicon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)!)
                            .resizable().frame(width: 32, height: 32).opacity(0.6)
                    }
                }
                .frame(height: 150)
                .animation(reduced ? nil : Look.quick, value: preview)
                Text(picked?.title ?? "Pick a tab to preview it")
                    .font(Look.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
        }
        .task(id: selection) { await loadPreview() }
    }

    private func handOff(symbol: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(text).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }

    /// A new pick starts from nothing; a refresh keeps the last picture until the next.
    private func loadPreview(keeping: Bool = false) async {
        if !keeping { preview = nil }
        let tab = picked
        // Live from a page that is drawing (on screen, or a shared one concealed behind it);
        // otherwise the tab's last picture: the one its hover card keeps, or its window's.
        let drawing = tab?.existingWeb.map { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } ?? false
        guard drawing, let web = tab?.existingWeb else {
            if let still = tab?.previewSnapshot ?? tab?.windowSnapshot ?? (keeping ? preview : nil) { preview = still } else { preview = nil }
            return
        }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 480
        let image = try? await web.takeSnapshot(configuration: config)
        guard picked === tab else { return }
        if let image { preview = image }
    }
}

private struct TabShareRow: View {
    @ObservedObject var tab: Tab
    let picked: Bool

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = tab.favicon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "globe").resizable().foregroundStyle(.secondary) }
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
            Text(tab.title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(.primary.opacity(picked ? 0.21 : 0.04), in: .rect(cornerRadius: 6))
        .contentShape(.rect(cornerRadius: 6))
    }
}
