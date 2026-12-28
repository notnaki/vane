import AppKit
import SwiftUI
import WebKit
import vane
import VaneSettingsKit

@MainActor package enum ExtensionManagement {
    private static var windows: [UUID: NSWindow] = [:]
    static let searchRequest = Notification.Name("VaneExtensionManagerSearch")
    fileprivate static let presentationRequest = Notification.Name("VaneExtensionManagerPresentation")

    static func isVisible(for profileID: UUID) -> Bool { windows[profileID]?.isVisible == true }

    /// The browser Find command otherwise consumes Command-F before SwiftUI receives it.
    package static func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, NSApp.modalWindow == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.chordCharacters?.lowercased() == "f",
              let window = event.window, window.attachedSheet == nil,
              let profileID = windows.first(where: { $0.value === window })?.key
                ?? extensionsTabProfile(in: window) else { return false }
        NotificationCenter.default.post(name: searchRequest, object: profileID)
        return true
    }

    /// ⌘F over a vane://settings/extensions tab searches its list, as it does in this window.
    private static func extensionsTabProfile(in window: NSWindow) -> UUID? {
        guard let store = TabStore.all.first(where: { $0.window === window && $0.palette == nil && !$0.findOpen }),
              let page = store.active?.vanePage, page.section == .extensions else { return nil }
        return VanePages.profile(page.selection.profileID, fallback: store.profileID).id
    }

    /// "Manage Extension(s)…": the Extensions section of vane://settings, with one extension
    /// selected when given — in the tab this opens, and a list left on another search or
    /// filter is cleared for it.
    static func openPage(for host: ExtensionHost, selecting path: String? = nil, from store: TabStore? = nil) {
        let tab = VanePages.open(.extensions, profileID: host.profileID, from: store)
        if let path { tab?.vanePage?.pendingExtension = path }
    }

    static func show(for host: ExtensionHost = .shared) {
        if let window = windows[host.profileID] {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            NotificationCenter.default.post(name: presentationRequest, object: host.profileID)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let profile = ProfileManager.shared.profiles.first { $0.id == host.profileID }?.name
            ?? (host.profileID == Profile.incognito.id ? "Private" : "Profile")
        window.title = "Extensions — " + profile
        SecondaryWindowStyle.apply(to: window)
        window.minSize = NSSize(width: 460, height: 480)
        window.isReleasedWhenClosed = false
        window.contentView = SecondaryWindowStyle.host(ExtensionManagementView(host: host)
            .font(Look.text).defaultAppStorage(.vane), minimumSize: NSSize(width: 460, height: 450))
        let frameName = "ExtensionManager." + host.profileID.uuidString
        if !window.setFrameUsingName(frameName) { window.center() }
        window.setFrameAutosaveName(frameName)
        windows[host.profileID] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NotificationCenter.default.post(name: presentationRequest, object: host.profileID)
    }

    package static func close(for profileID: UUID) {
        windows.removeValue(forKey: profileID)?.close()
    }

    static func showDetails(_ detail: String, title: String) {
        let alert = StyledAlert()
        alert.symbol = "puzzlepiece.extension"
        alert.messageText = title
        alert.width = 460
        // Selectable and scrolling: install errors can carry long diagnostics.
        alert.accessory = AnyView(StyledAlertScroll(maxHeight: 300) {
            Text(detail)
                .font(.system(size: 12.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
        }
        .styledAlertRow())
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }
}

struct ExtensionManagementView: View {
    /// Not observed: the host publishes for every badge, pin and popup, and what this view
    /// draws of it is the two snapshots `refreshCatalog` takes.
    let host: ExtensionHost
    /// The Extensions section of a vane://settings tab rather than this file's window. The
    /// tab draws the page around it, with the section's heading and profile menu.
    var inTab = false
    /// The tab's Chrome Web Store line: opens the store itself, like arc://extensions.
    var openStore: (() -> Void)? = nil
    /// The tab's request to show one extension; taken and cleared on arrival.
    var pending: Binding<String?>? = nil
    @State private var query = ""
    @State private var filter = ExtensionManagerModel.Filter.all
    @State private var selected: String?
    @State private var importBusy = false
    // ExtensionHost.entries reads manifests and builds runtime diagnostics. Snapshot it
    // after host mutations, rather than repeating that work on search/focus redraws.
    @State private var catalog: [ExtensionHost.Entry] = []
    @State private var catalogRefresh: Task<Void, Never>?
    @State private var hostBusy = false
    @State private var presentation = Feel06PresentationCache<PresentationKey, Presentation>()
    private struct PresentationKey: Equatable {
        let items: [ExtensionManagerModel.Item]
        let query: String
        let filter: ExtensionManagerModel.Filter
    }
    private struct Presentation {
        let visible: [ExtensionManagerModel.Item]
        let counts: [ExtensionManagerModel.Filter: Int]
    }
    @State private var dropTargeted = false
    @State private var importError: String?
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedFilter: ExtensionManagerModel.Filter?

    private var profileName: String {
        ProfileManager.shared.profiles.first { $0.id == host.profileID }?.name
            ?? (host.profileID == Profile.incognito.id ? "Private" : "Profile")
    }
    private var isPrivate: Bool { host.profileID == Profile.incognito.id }
    private var busy: Bool { importBusy || hostBusy }
    private var items: [ExtensionManagerModel.Item] {
        catalog.map { entry in
            .init(id: entry.path, name: entry.name, version: entry.version, summary: entry.summary,
                  enabled: entry.enabled,
                  needsAttention: entry.failure != nil || !entry.sourceAvailable)
        }
    }
    private var prepared: Presentation {
        presentation.value(for: PresentationKey(items: items, query: query, filter: filter)) {
            let items = items
            let visible = ExtensionManagerModel.visible(items, query: query, filter: filter).sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
            return Presentation(visible: visible, counts: ExtensionManagerModel.counts(items))
        }
    }
    private var visible: [ExtensionManagerModel.Item] { prepared.visible }
    private var entries: [ExtensionHost.Entry] {
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.path, $0) })
        return visible.compactMap { byID[$0.id] }
    }
    private var selectedEntry: ExtensionHost.Entry? { entries.first { $0.path == selected } }

    var body: some View {
        Group {
            if inTab { tabPage } else { windowPage }
        }
        .onAppear { refreshCatalog(); takePending() }
        .onChange(of: pending?.wrappedValue) { _, _ in takePending() }
        .onDisappear { catalogRefresh?.cancel(); catalogRefresh = nil }
        .onReceive(host.objectWillChange) { _ in refreshCatalog() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshCatalog()
        }
        .onReceive(NotificationCenter.default.publisher(for: ExtensionManagement.presentationRequest)) { note in
            if note.object as? UUID == host.profileID { refreshCatalog() }
        }
        .onChange(of: visible.map(\.id)) { _, _ in
            selected = ExtensionManagerModel.selection(selected, in: visible)
        }
        .onReceive(NotificationCenter.default.publisher(for: ExtensionManagement.searchRequest)) { note in
            if note.object as? UUID == host.profileID {
                selected = nil
                Task { await Task.yield(); searchFocused = true }
            }
        }
    }

    private var windowPage: some View {
        GeometryReader { geometry in
            installDrop(VStack(spacing: 0) {
                header
                Divider()
                if isPrivate {
                    emptyState(icon: "eyeglasses", title: "Extensions stay out of private browsing",
                               detail: "Extensions cannot be installed in the Private profile. Open a regular profile to manage its extensions.")
                } else if catalog.isEmpty {
                    firstInstall
                } else {
                    content(wide: geometry.size.width >= 800)
                }
                if let importError {
                    Divider()
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                        Text(importError).font(.callout).textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button { self.importError = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(PageHoverStyle()).accessibilityLabel("Dismiss installation error")
                    }.padding(14).background(.quaternary.opacity(0.4))
                    .accessibilityElement(children: .contain)
                }
            })
            .animation(Motion.reduced ? nil : Look.list, value: selected)
            .animation(Motion.reduced ? nil : Look.list, value: filter)
            .animation(Motion.reduced ? nil : Look.list, value: busy)
            .vaneMotionPolicy()
        }
    }

    /// A dropped extension folder installs, in the window and in the tab alike.
    private func installDrop(_ content: some View) -> some View {
        content
            .overlay {
                if dropTargeted && !isPrivate {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.tint, lineWidth: 3)
                        .padding(6).allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !isPrivate, !busy else { return false }
                guard urls.count == 1, let folder = urls.first, folder.isFileURL,
                      (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    importError = "Drop one local extension folder containing manifest.json. Extract ZIP archives in Finder first."
                    return false
                }
                importFolder(folder)
                return true
            } isTargeted: { dropTargeted = $0 }
            .onChange(of: importError) { if let importError { axAnnounce(importError) } }
    }

    // MARK: vane://settings/extensions

    /// arc://extensions' grid of extension cards, each with Details, Remove and its switch,
    /// under a search field. Details opens the same detail view the window shows, in place
    /// of the grid.
    private var tabPage: some View {
        installDrop(VStack(alignment: .leading, spacing: 0) {
            if !isPrivate {
                HStack(spacing: Look.inset) {
                    if !catalog.isEmpty {
                        VanePageSearchField(prompt: "Search extensions", text: $query, focus: $searchFocused,
                                            identifier: "extension-manager.search")
                    }
                    Feel06ActivityLine(busy: busy, text: "Checking…").frame(width: 90)
                }
                .vanePageColumn()
                .padding(.top, Look.inset)
            }
            if let importError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(importError).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { self.importError = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(PageHoverStyle()).accessibilityLabel("Dismiss installation error")
                }
                .padding(VanePageLayout.cardPadding)
                .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: Look.pageRadius - 2))
                .accessibilityElement(children: .contain)
                .vanePageColumn()
                .padding(.top, Look.inset)
            }
            tabContent.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        })
        .animation(Motion.reduced ? nil : Look.list, value: selected)
        .animation(Motion.reduced ? nil : Look.list, value: busy)
        .animation(Motion.reduced ? nil : Look.list, value: importError)
        .vaneMotionPolicy()
    }

    @ViewBuilder private var tabContent: some View {
        if isPrivate {
            emptyState(icon: "eyeglasses", title: "Extensions stay out of private browsing",
                       detail: "Extensions cannot be installed in the Private profile. Open a regular profile to manage its extensions.")
        } else if let entry = selectedEntry {
            VStack(alignment: .leading, spacing: 0) {
                Button { Motion.list { selected = nil }; searchFocused = true } label: {
                    Label("All extensions", systemImage: "chevron.left")
                }
                .buttonStyle(PageHoverStyle()).foregroundStyle(Color.accentColor)
                .accessibilityLabel("Back to extension list")
                .keyboardShortcut(.escape, modifiers: [])
                .vanePageColumn()
                .padding(.vertical, 10)
                ExtensionDetailView(host: host, entry: entry, inColumn: true).id(entry.path)
            }
            .transition(.opacity)
        } else {
            ScrollView { cards }.transition(.opacity)
        }
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 12) {
            if catalog.isEmpty {
                VanePageCard { firstInstall }
            } else if entries.isEmpty {
                VanePageCard {
                    VStack(spacing: 10) {
                        Text("No matching extensions").font(Look.heading).foregroundStyle(Look.inkPrimary)
                        Button("Clear Search") { query = ""; searchFocused = true }
                    }
                    .padding(24).frame(maxWidth: .infinity)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 12) {
                    ForEach(entries) { entry in
                        ExtensionCard(host: host, entry: entry) { Motion.list { selected = entry.path } }
                            .equatable()
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Installed extensions")
                .accessibilityIdentifier("extension-manager.list")
                installLine
            }
        }
        .vanePageColumn()
        .padding(.top, Look.inset)
        .padding(.bottom, 24)
    }

    /// arc://extensions' Chrome Web Store line, and installing from disk.
    private var installLine: some View {
        HStack(spacing: Look.inset * 2) {
            Button { if let openStore { openStore() } else { host.chooseStoreInstall() } } label: {
                Text("\(Text("Discover more extensions on the ").foregroundStyle(Look.inkSecondary))\(Text("Chrome Web Store").foregroundStyle(Color.accentColor).underline())")
            }
            .buttonStyle(PageHoverStyle())
            .accessibilityLabel("Open the Chrome Web Store")
            .accessibilityIdentifier("extension-manager.install")
            Button("Install from a folder or Safari app…") { host.chooseAndInstall() }
                .buttonStyle(PageHoverStyle()).foregroundStyle(Color.accentColor)
                .help("An unpacked extension folder, or a signed Safari extension app.")
            Spacer(minLength: 0)
        }
        .font(Look.small)
        .disabled(busy)
        .padding(.top, 4)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Extensions").font(.title2.weight(.semibold))
                Label(profileName, systemImage: isPrivate ? "eyeglasses" : "person.crop.circle")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityLabel("Profile: \(profileName)")
                    .help("Extensions, permissions, and settings belong to this profile.")
            }
            Spacer(minLength: 8)
            Feel06ActivityLine(busy: busy, text: "Checking…")
                .frame(width: 100)
            Menu {
                Button("From Chrome Web Store…", systemImage: "globe") { host.chooseStoreInstall() }
                Button("From Folder or Safari App…", systemImage: "folder") { host.chooseAndInstall() }
            } label: { Label("Install Extension…", systemImage: "plus") }
                .disabled(isPrivate || busy)
                .accessibilityIdentifier("extension-manager.install")
                .help("Install from the Chrome Web Store, an unpacked folder, or a signed Safari extension app.")
        }.padding(.horizontal, 22).padding(.vertical, 18)
    }

    @ViewBuilder private func content(wide: Bool) -> some View {
        if wide {
            HStack(spacing: 0) {
                listPanel.frame(width: 320)
                Divider()
                if let entry = selectedEntry {
                    ExtensionDetailView(host: host, entry: entry)
                        .id(entry.path).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyState(icon: "puzzlepiece.extension", title: "Make extensions your own",
                               detail: "Select an extension to see its access, settings, and troubleshooting tools.")
                }
            }
        } else if let entry = selectedEntry {
            VStack(alignment: .leading, spacing: 0) {
                Button { Motion.list { selected = nil }; searchFocused = true } label: {
                    Label("All Extensions", systemImage: "chevron.left")
                }.buttonStyle(PageHoverStyle()).foregroundStyle(Color.accentColor).padding(.horizontal, 22).padding(.vertical, 14)
                    .accessibilityLabel("Back to extension list")
                    .keyboardShortcut(.escape, modifiers: [])
                Divider()
                ExtensionDetailView(host: host, entry: entry).id(entry.path)
            }.transition(.opacity)
        } else {
            listPanel.transition(.opacity)
        }
    }

    private var listPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search extensions", text: $query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .accessibilityLabel("Search extensions by name, description, or version")
                .accessibilityIdentifier("extension-manager.search")
                .padding(.horizontal, 14).padding(.top, 16)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                ForEach(ExtensionManagerModel.Filter.allCases) { choice in
                    Button { Motion.list { filter = choice } } label: {
                        HStack(spacing: 5) {
                            Text(choice.rawValue).lineLimit(1)
                            Spacer(minLength: 0)
                            Text(String(prepared.counts[choice] ?? 0))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }.font(.caption).padding(.horizontal, 9).padding(.vertical, 7)
                            .background(filter == choice ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(PageHoverStyle(outset: 0, radius: 7)).focused($focusedFilter, equals: choice)
                        .overlay {
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(focusedFilter == choice ? Color.accentColor : Color.clear, lineWidth: 2)
                        }
                        .accessibilityLabel("\(choice.rawValue), \(prepared.counts[choice] ?? 0) extensions")
                        .accessibilityAddTraits(filter == choice ? [.isSelected] : [])
                }
            }.padding(14)
            Divider()
            if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("No matching extensions").font(.headline)
                    Text("Try another search or filter.").font(.callout).foregroundStyle(.secondary)
                    Button("Clear Search & Filters") { query = ""; filter = .all; searchFocused = true }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selected) {
                    ForEach(entries) { entry in
                        ExtensionListRow(host: host, entry: entry).tag(entry.path)
                            .padding(.vertical, 6)
                    }
                }.listStyle(.inset).accessibilityLabel("Installed extensions")
                    .accessibilityIdentifier("extension-manager.list")
            }
            Divider()
            Text("Drop an extension folder here to install.")
                .font(.caption).foregroundStyle(.secondary).padding(14)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var firstInstall: some View {
        VStack(spacing: 16) {
            Image(systemName: "puzzlepiece.extension").font(.system(size: 48, weight: .light))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            Text("A little more browser, your way").font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("Install extensions from the Chrome Web Store, a local folder, or a Safari app. Each profile keeps its own extensions and access.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 390)
            Button("From Chrome Web Store…") { host.chooseStoreInstall() }
                .buttonStyle(.borderedProminent).disabled(busy)
            Button("Choose Folder or Safari App…") { host.chooseAndInstall() }.disabled(busy)
            Text("Or drop a folder containing manifest.json here.\nMV2 and MV3 support depends on the APIs available in WebKit and Vane.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 400)
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyState(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title).font(.headline).multilineTextAlignment(.center)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Show the extension "Manage Extension…" asked for, clearing a leftover search or
    /// filter that would hide it.
    private func takePending() {
        guard let pending, let path = pending.wrappedValue else { return }
        pending.wrappedValue = nil
        query = ""
        filter = .all
        selected = path
    }

    private func refreshCatalog() {
        guard inTab || ExtensionManagement.isVisible(for: host.profileID) else { return }
        catalogRefresh?.cancel()
        catalogRefresh = Task { @MainActor in
            // objectWillChange arrives before the new host values. Coalesce a burst
            // and read after the mutation without doing work from a hover callback.
            await Task.yield()
            guard !Task.isCancelled, inTab || ExtensionManagement.isVisible(for: host.profileID) else { return }
            // Most host changes are not about this list (a badge, a pin, a popup). Keeping
            // the value it has spares the page a pass over every card.
            let entries = host.entries
            if entries != catalog { catalog = entries }
            if host.isBusy != hostBusy { hostBusy = host.isBusy }
            catalogRefresh = nil
        }
    }

    private func importFolder(_ folder: URL) {
        importBusy = true
        importError = nil
        Task {
            defer { importBusy = false }
            do { try await host.install(folder: folder) }
            catch is CancellationError { }
            catch { importError = error.localizedDescription }
        }
    }
}

private struct ExtensionIcon: View {
    let image: NSImage?
    var size: CGFloat = 38
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "puzzlepiece.extension.fill").resizable().scaledToFit()
                    .padding(size * 0.2).foregroundStyle(.secondary)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: size * 0.22))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct ExtensionListRow: View {
    @ObservedObject var host: ExtensionHost
    let entry: ExtensionHost.Entry
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 11) {
                ExtensionIcon(image: entry.icon)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).font(.headline).lineLimit(2)
                    if !entry.version.isEmpty {
                        Text("Version " + entry.version).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if entry.busy { ProgressView().controlSize(.small).accessibilityLabel("Checking " + entry.name) }
            }
            if !entry.summary.isEmpty {
                Text(entry.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 8) {
                Label(entry.status, systemImage: entry.failure != nil ? "exclamationmark.circle" : entry.context != nil ? "checkmark.circle" : "pause.circle")
                    .font(.caption).foregroundStyle(entry.failure != nil ? Color.orange : Color.secondary).lineLimit(1)
                Spacer(minLength: 2)
                Button { host.togglePin(entry.path) } label: {
                    Image(systemName: host.pins.contains(entry.path) ? "pin.fill" : "pin")
                        .frame(width: 20, height: 20)
                }.buttonStyle(PageHoverStyle()).foregroundStyle(Color.accentColor)
                    .accessibilityLabel((host.pins.contains(entry.path) ? "Unpin " : "Pin ") + entry.name)
                    .help(host.pins.contains(entry.path) ? "Unpin from the toolbar" : host.canPin ? "Pin to the toolbar" : "Three extensions are already pinned. Unpin one first.")
                    .disabled(entry.busy || (!host.pins.contains(entry.path) && !host.canPin))
                Toggle("Enable " + entry.name, isOn: Binding(get: { entry.enabled }, set: { value in
                    Task {
                        do { try await host.setEnabled(value, for: entry.path) }
                        catch is CancellationError { }
                        catch { self.error = error.localizedDescription }
                    }
                })).labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(entry.busy)
                    .accessibilityLabel("Enable " + entry.name)
            }
        }.contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .animation(Motion.reduced ? nil : Look.list, value: entry.enabled)
            .alert("Could not change extension", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
    }
}

/// One extension on vane://settings/extensions, as Chromium draws it: icon, name and description,
/// Details and Remove, and its switch.
/// Drawn from its entry alone: it only sends the host commands, so it neither observes the
/// host nor redraws for a page pass that left its entry as it was.
private struct ExtensionCard: View, Equatable {
    let host: ExtensionHost
    let entry: ExtensionHost.Entry
    let details: () -> Void
    nonisolated static func == (a: ExtensionCard, b: ExtensionCard) -> Bool { a.host === b.host && a.entry == b.entry }
    @State private var error: String?
    @State private var confirmingRemoval = false

    private var attention: Bool { entry.failure != nil || !entry.sourceAvailable }

    var body: some View {
        VanePageCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    ExtensionIcon(image: entry.icon, size: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).font(Look.heading).foregroundStyle(Look.inkPrimary).lineLimit(1)
                        if !entry.summary.isEmpty {
                            Text(entry.summary).font(Look.small).foregroundStyle(Look.inkSecondary).lineLimit(2)
                        }
                        if attention {
                            Label(entry.status, systemImage: "exclamationmark.circle")
                                .font(Look.caption).foregroundStyle(.orange).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if entry.busy { ProgressView().controlSize(.small).accessibilityLabel("Checking " + entry.name) }
                }
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    Button("Details", action: details).buttonStyle(VanePageOutlineButtonStyle())
                        .accessibilityLabel("Details for " + entry.name)
                    Button("Remove") { confirmingRemoval = true }.buttonStyle(VanePageOutlineButtonStyle())
                        .disabled(entry.busy)
                        .accessibilityLabel("Remove " + entry.name)
                    Spacer(minLength: 0)
                    Toggle("Enable " + entry.name, isOn: Binding(get: { entry.enabled }, set: { value in
                        Task {
                            do { try await host.setEnabled(value, for: entry.path) }
                            catch is CancellationError { }
                            catch { self.error = error.localizedDescription }
                        }
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(entry.busy)
                        .accessibilityLabel("Enable " + entry.name)
                }
            }
            .padding(VanePageLayout.cardPadding)
            .frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.name)
        .animation(Motion.reduced ? nil : Look.list, value: entry.enabled)
        .alert("Could not change extension", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .alert("Remove “\(entry.name)” from this profile?", isPresented: $confirmingRemoval) {
            Button("Remove Extension", role: .destructive) {
                do { try host.remove(folder: entry.path) }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(ExtensionMenu.removalText)
        }
    }
}

/// One extension's details, laid out like Chromium's: a header, then grouped cards of rows,
/// the same cards the rest of vane://settings is built from.
private struct ExtensionDetailView: View {
    @ObservedObject var host: ExtensionHost
    let entry: ExtensionHost.Entry
    /// In vane://settings/extensions: in the page's content column rather than centred.
    var inColumn = false
    @State private var error: String?
    @State private var confirmingRemoval = false
    @State private var confirmingRevocation = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            Group {
                if inColumn {
                    sections.vanePageColumn().padding(.vertical, Look.inset)
                } else {
                    sections.padding(24).frame(maxWidth: 720, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .toggleStyle(SettingsToggleStyle())
        }
        .accessibilityLabel(entry.name + " details")
        .animation(Motion.reduced ? nil : Look.list, value: entry.runtimeDiagnostics != nil)
        .alert("Could not change extension", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .alert("Remove “\(entry.name)” from this profile?", isPresented: $confirmingRemoval) {
            Button("Remove Extension", role: .destructive) {
                do { try host.remove(folder: entry.path) }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(ExtensionMenu.removalText)
        }
        .alert("Revoke additional access?", isPresented: $confirmingRevocation) {
            Button("Revoke Additional Access", role: .destructive) {
                if let context = entry.context { host.revokeRuntimeAccess(context) }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Clears optional/runtime grants, temporary active-page access, and denied requests. The extension may ask again. Required installation access stays approved, and past website changes cannot be undone.")
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 22) {
            identity
            if let failure = entry.failure { attention(failure) }
            overview
            source
            accessSection("Permissions", sitesTitle: "Approved website access", access: entry.requiredAccess,
                          footnote: "Reviewed when installed or updated. Unavailable capabilities are not granted; see Compatibility. Disable or remove the extension to stop its access.")
            accessSection("Optional permissions", sitesTitle: "Optional website access", access: entry.optionalAccess,
                          footnote: "Declared by the extension, but not automatically approved. It must request additional access when needed.")
            runtimeAccess
            if let context = entry.context { ExtensionTabOptions(host: host, context: context, name: entry.name) }
            ExtensionUserScriptsOption(host: host, entry: entry)
            if let context = entry.context { commands(context) }
            compatibility
            if let diagnostics = entry.runtimeDiagnostics {
                SettingsSection("Runtime diagnostics") {
                    SettingsCard {
                        DetailText(diagnostics, selectable: true)
                        Footnote(entry.nativeMessagingErrorCompatibilityEnabled
                            ? "Extension scripts reported these messages. Desktop integration remains unavailable in error-only mode."
                            : "Extension scripts reported these messages after loading. Some features may be unavailable.")
                    }
                }
            }
            troubleshooting
        }
    }

    // MARK: Header and overview

    private var identity: some View {
        HStack(alignment: .center, spacing: 14) {
            ExtensionIcon(image: entry.icon, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).font(VanePageLayout.titleFont).foregroundStyle(Look.inkPrimary)
                    .lineLimit(2).textSelection(.enabled)
                Text([entry.version.isEmpty ? nil : "Version " + entry.version, entry.status].compactMap { $0 }.joined(separator: " · "))
                    .font(Look.small).foregroundStyle(Look.inkSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if entry.busy { ProgressView().controlSize(.small).accessibilityLabel("Checking extension") }
        }
    }

    private func attention(_ failure: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Needs attention", systemImage: "exclamationmark.triangle.fill")
                .font(Look.heading).foregroundStyle(.orange)
            Text(failure).font(Look.small).foregroundStyle(Look.inkPrimary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Retry") { retry() }
                Button("Choose Updated Folder…") { host.chooseUpdate(for: entry.path) }
            }.controlSize(.small).disabled(entry.busy)
        }
        .padding(Look.cardInset).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: Look.cardRadius))
        .hairline(radius: Look.cardRadius, Color.orange.opacity(0.25))
    }

    private var pinned: Bool { host.pins.contains(entry.path) }

    private var overview: some View {
        SettingsCard {
            SettingsRow(entry.enabled ? "On" : "Off") {
                Toggle("Enable " + entry.name, isOn: Binding(get: { entry.enabled }, set: { value in
                    Task {
                        do { try await host.setEnabled(value, for: entry.path) }
                        catch is CancellationError { }
                        catch { self.error = error.localizedDescription }
                    }
                })).labelsHidden().disabled(entry.busy)
                    .accessibilityLabel("Enable " + entry.name)
            }
            if !entry.summary.isEmpty { DetailText("Description", entry.summary, selectable: true) }
            SettingsRow("Pin to toolbar") {
                Toggle("Pin " + entry.name, isOn: Binding(get: { pinned }, set: { if $0 != pinned { host.togglePin(entry.path) } }))
                    .labelsHidden()
                    .disabled(entry.busy || (!pinned && !host.canPin))
                    .accessibilityLabel("Pin " + entry.name + " to the toolbar")
            }
            .help(pinned || host.canPin
                  ? "Up to three pins per profile. Disabled extensions retain their saved pin and hide from the toolbar."
                  : "Three extensions are already pinned. Unpin one first.")
            if let context = entry.context, context.optionsPageURL != nil {
                DetailButton("Extension options") {
                    Task {
                        do { try await host.webExtensionController(host.controller, openOptionsPageFor: context) }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(entry.busy)
            }
        }
    }

    // MARK: Source

    private var source: some View {
        SettingsSection("Source") {
            SettingsCard {
                DetailText(entry.storeID != nil ? "Chrome Web Store" : entry.safariApp ? "Signed Safari extension from app" : entry.managed ? "Managed local copy" : "Local folder",
                           entry.sourcePath, selectable: true)
                if !entry.sourceAvailable {
                    DetailText(entry.safariApp ? "The source app is missing or unreadable. Reinstall the original app and choose Retry, or locate it with Update from App." : entry.managed ? "The source folder is missing or unreadable. Your accepted code is still available."
                               : "The folder moved, disappeared, or cannot be read. Choose its current location to recover this installation.",
                               symbol: "folder.badge.questionmark")
                }
                if let id = entry.storeID, let store = try? ChromeWebStore(input: id) {
                    Link(destination: store.listingURL) { DetailRowLabel("View in Chrome Web Store", symbol: "arrow.up.right.square") }
                        .buttonStyle(PageHoverStyle(outset: 0))
                } else {
                    DetailButton(entry.safariApp ? "Reveal source app" : "Reveal source folder", symbol: "folder") {
                        NSWorkspace.shared.selectFile(entry.sourcePath, inFileViewerRootedAtPath: URL(fileURLWithPath: entry.sourcePath).deletingLastPathComponent().path)
                    }.disabled(!entry.sourceAvailable)
                }
                DetailButton(entry.storeID != nil ? "Update from store…" : entry.safariApp ? "Update from app…" : "Update from folder…",
                             symbol: "arrow.clockwise") { host.chooseUpdate(for: entry.path) }
                    .disabled(entry.busy)
                if entry.context == nil && entry.failure == nil {
                    DetailButton("Retry", symbol: "arrow.trianglehead.clockwise") { retry() }.disabled(entry.busy)
                }
                Footnote(entry.storeID != nil ? "Vane verifies each store download’s signatures before unpacking it. Updates are checked daily while Vane is running. Added access requires review through Update from Store; the accepted version stays active until then." : entry.safariApp ? "Vane verifies the app and Safari extension’s signatures and runs an accepted copy. App updates are checked at restart or with Update from App and require review before activation. Native messaging to the app is unavailable." : entry.managed ? "Source-folder edits apply only through Update from Folder. Vane validates and reviews the new copy before activating it."
                         : "Vane will keep a validated managed copy when this installation is next loaded or updated. Its identity and existing settings are preserved.")
            }
        }
    }

    // MARK: Access

    private func accessSection(_ title: String, sitesTitle: String, access: ExtensionAccess?, footnote: String) -> some View {
        SettingsSection(title) {
            SettingsCard {
                if let access {
                    if access.isEmpty {
                        DetailText("None declared", muted: true)
                    } else {
                        ForEach(access.permissions.sorted(), id: \.self) { permission in
                            DetailText(ExtensionAccess.phrase(permission), permission)
                        }
                        if !access.sites.isEmpty {
                            DetailText(sitesTitle, access.sites.sorted().map {
                                $0 == "<all_urls>" || $0 == "*://*/*" ? "All websites (" + $0 + ")" : $0
                            }.joined(separator: "\n"), selectable: true)
                        }
                    }
                } else {
                    DetailText("Access metadata is unavailable. Retry or choose the source folder to validate its manifest.", muted: true)
                }
                Footnote(footnote)
            }
        }
    }

    private struct Grants {
        var permissions: [(name: String, expiration: Date)] = []
        var sites: [(name: String, expiration: Date)] = []
        var usesActiveTab = false
        var revocable = false
        var isEmpty: Bool { permissions.isEmpty && sites.isEmpty }
    }

    private func grants(_ context: WKWebExtensionContext) -> Grants {
        let required = entry.requiredAccess ?? ExtensionAccess(permissions: [], sites: [])
        let permissions = context.grantedPermissions.filter {
            !required.permissions.contains($0.key.rawValue) && $0.value > .now
                && !(entry.nativeMessagingErrorCompatibilityEnabled && $0.key.rawValue == "nativeMessaging")
        }
        let sites = context.grantedPermissionMatchPatterns.filter { !required.sites.contains($0.key.string) && $0.value > .now }
        var grants = Grants()
        grants.permissions = permissions.keys.sorted { $0.rawValue < $1.rawValue }
            .map { (ExtensionAccess.phrase($0.rawValue), permissions[$0] ?? .distantFuture) }
        grants.sites = sites.keys.sorted { $0.string < $1.string }.map { ($0.string, sites[$0] ?? .distantFuture) }
        grants.usesActiveTab = required.permissions.contains("activeTab") || entry.optionalAccess?.permissions.contains("activeTab") == true
        grants.revocable = grants.usesActiveTab || !grants.isEmpty
            || !context.deniedPermissions.isEmpty || context.deniedPermissionMatchPatterns.values.contains { $0 != .distantFuture }
        return grants
    }

    private static let runtimeFootnote = "Additional grants are separate from installation approval. They expire at the time shown or when the extension reloads, is disabled, or Vane quits."

    @ViewBuilder private var runtimeAccess: some View {
        SettingsSection("Temporary & runtime access") {
            SettingsCard {
                if let context = entry.context {
                    let grants = grants(context)
                    if grants.isEmpty { DetailText("No additional grants", muted: true) }
                    ForEach(Array((grants.permissions + grants.sites).enumerated()), id: \.offset) { _, grant in
                        DetailText(grant.name, grant.expiration == .distantFuture ? "Until this extension session ends"
                                   : "Expires " + grant.expiration.formatted(date: .abbreviated, time: .shortened), selectable: true)
                    }
                    DetailButton("Revoke additional access…", symbol: nil, destructive: true) { confirmingRevocation = true }
                        .disabled(entry.busy || !grants.revocable)
                    Footnote(grants.usesActiveTab
                             ? Self.runtimeFootnote + " Using the extension may also give it temporary active-page access through activeTab. That access ends when you navigate away."
                             : Self.runtimeFootnote)
                } else {
                    DetailText("No active extension session", muted: true)
                    Footnote(Self.runtimeFootnote)
                }
            }
        }
    }

    // MARK: Commands, compatibility, troubleshooting

    @ViewBuilder private func commands(_ context: WKWebExtensionContext) -> some View {
        let commands = ExtensionCommands.descriptors(for: context)
        if !commands.isEmpty {
            SettingsSection("Keyboard shortcuts") {
                SettingsCard {
                    ForEach(commands) { command in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(command.title).font(Look.text).foregroundStyle(Look.inkPrimary)
                                Spacer(minLength: 10)
                                Text(command.shortcut.isEmpty ? "Not assigned" : command.shortcut)
                                    .font(Look.small.monospaced()).foregroundStyle(Look.inkSecondary)
                            }
                            if let conflict = command.conflict {
                                Text(conflict).font(Look.small).foregroundStyle(.orange)
                            }
                        }
                        .detailRowPadding()
                    }
                    Footnote("Browser shortcuts take precedence. Command/Control shortcuts also work in text fields; shortcuts that can insert text wait until you leave the field. Commands run only in this profile’s browser windows.")
                }
            }
        }
    }

    private var compatibility: some View {
        SettingsSection("Compatibility") {
            SettingsCard {
                if entry.nativeMessagingErrorCompatibilityAvailable {
                    HStack(spacing: Look.inset) {
                        Text(entry.nativeMessagingErrorCompatibilityEnabled
                            ? "Error-only mode enabled. Desktop apps remain blocked."
                            : "Some extensions need error callbacks when desktop integration is unavailable.")
                            .font(Look.text).foregroundStyle(Look.inkPrimary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Look.inset)
                        Button(entry.nativeMessagingErrorCompatibilityEnabled ? "Disable Error-Only Mode" : "Review Error-Only Mode…") {
                            changeNativeMessagingErrorMode()
                        }
                        .controlSize(.small)
                        .disabled(host.isBusy)
                        .accessibilityIdentifier("extension-manager.native-error-mode")
                        .help("Separate from installation access. Vane never connects to desktop apps.")
                    }
                    .detailRowPadding()
                    .animation(Motion.reduced ? nil : Look.list, value: entry.nativeMessagingErrorCompatibilityEnabled)
                }
                ForEach(entry.compatibility, id: \.self) { limitation in
                    DetailText(limitation, symbol: "info.circle")
                }
                Footnote("Vane runs MV2/MV3 WebExtensions through macOS WebKit. Installing from the store does not guarantee compatibility; available APIs depend on both WebKit and Vane’s browser integration.")
            }
        }
    }

    private var troubleshooting: some View {
        SettingsCard {
            DetailButton(copied ? "Diagnostics copied" : "Copy diagnostics", symbol: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(host.diagnostic(for: entry), forType: .string)
                copied = true
            }
            DetailButton("Remove extension…", symbol: nil, destructive: true) { confirmingRemoval = true }
                .disabled(entry.busy)
            Footnote("Copied diagnostics exclude website targets, personal paths, browsing content, credentials, and extension storage.")
        }
    }

    private func changeNativeMessagingErrorMode() {
        Task {
            do {
                _ = try await host.setNativeMessagingErrorCompatibility(!entry.nativeMessagingErrorCompatibilityEnabled, for: entry.path)
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }

    private func retry() {
        Task {
            do { try await host.retry(entry.path) }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Detail rows

/// A switch with a grey sentence under its title, as a detail card row.
struct ExtensionOptionRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    init(title: String, detail: String, isOn: Binding<Bool>) {
        self.title = title; self.detail = detail; self._isOn = isOn
    }
    var body: some View {
        HStack(alignment: .center, spacing: Look.inset) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                Text(detail).font(Look.small).foregroundStyle(Look.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Look.inset)
            Toggle(title, isOn: $isOn).labelsHidden().accessibilityLabel(title)
        }
        .detailRowPadding()
    }
}

extension View {
    /// A detail card row's insets: the card's, and a little air above and below.
    fileprivate func detailRowPadding() -> some View {
        padding(.horizontal, Look.cardInset).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: Look.settingsRow, alignment: .leading)
    }
}

/// A row of text in a detail card: a title, and a grey line or two under it.
private struct DetailText: View {
    let title: String
    var detail: String?
    var symbol: String?
    var selectable = false
    var muted = false

    init(_ title: String, _ detail: String? = nil, symbol: String? = nil, selectable: Bool = false, muted: Bool = false) {
        self.title = title; self.detail = detail; self.symbol = symbol; self.selectable = selectable; self.muted = muted
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Look.inset) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(Look.inkSecondary).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Look.text).foregroundStyle(muted ? Look.inkSecondary : Look.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail).font(Look.small).foregroundStyle(Look.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .modifier(Selectable(on: selectable))
        .detailRowPadding()
        .accessibilityElement(children: .combine)
    }

    private struct Selectable: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View {
            if on { content.textSelection(.enabled) } else { content }
        }
    }
}

/// Chromium's link row: a title, and a chevron or a symbol at the trailing edge.
private struct DetailRowLabel: View {
    @Environment(\.isEnabled) private var enabled
    let title: String
    var symbol: String? = "chevron.right"
    var destructive = false
    init(_ title: String, symbol: String? = "chevron.right", destructive: Bool = false) {
        self.title = title; self.symbol = symbol; self.destructive = destructive
    }
    var body: some View {
        HStack(spacing: Look.inset) {
            Text(title).font(Look.text)
                .foregroundStyle(!enabled ? Look.inkDisabled : destructive ? Color.red : Look.inkPrimary)
            Spacer(minLength: Look.inset)
            if let symbol {
                Image(systemName: symbol).font(Look.small)
                    .foregroundStyle(enabled ? Look.inkSecondary : Look.inkDisabled).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Look.cardInset)
        .frame(maxWidth: .infinity, minHeight: Look.settingsRow)
        .contentShape(.rect)
    }
}

private struct DetailButton: View {
    let title: String
    var symbol: String?
    var destructive: Bool
    let action: () -> Void
    init(_ title: String, symbol: String? = "chevron.right", destructive: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.destructive = destructive; self.action = action
    }
    var body: some View {
        Button(action: action) { DetailRowLabel(title, symbol: symbol, destructive: destructive) }
            .buttonStyle(PageHoverStyle(outset: 0))
            .accessibilityLabel(title)
    }
}

/// The two choices about tabs Vane leaves to the user, for an extension that can use them.
private struct ExtensionTabOptions: View {
    let host: ExtensionHost
    let context: WKWebExtensionContext
    let name: String
    /// Bumped to redraw: the choices live in `UserDefaults.vane` under keys per extension.
    @State private var changed = 0

    private var owner: String { context.baseURL.host ?? "" }
    private var groups: Bool { ExtensionTabGroupsAPI.declared(context.webExtension.manifest) }
    /// Any extension that asks for `debugger`, now or later: it is the only way in that
    /// Vane keeps to the tab on screen.
    private var debugger: Bool {
        let manifest = context.webExtension.manifest
        return ExtensionDebuggerAPI.declared(manifest)
            || (manifest["optional_permissions"] as? [String])?.contains(ExtensionDebuggerAPI.permission) == true
    }

    var body: some View {
        if groups || debugger {
            SettingsSection("Tabs") {
                SettingsCard {
                    if groups {
                        option("Keep its tab groups in one folder",
                               detail: "Each group stays a folder of its own, inside one folder named \(name).",
                               isOn: Binding(get: { _ = changed; return ExtensionTabGroups.gathers(owner) },
                                             set: { ExtensionTabGroups.setGathers($0, owner: owner, name: name); changed += 1 }))
                    }
                    if debugger {
                        option("Control background tabs",
                               detail: "A permission it asks for the first time it reaches for a tab you are not looking at. With it, it can read, click, type in and take pictures of those tabs, several at once; their rows in the sidebar show it.",
                               isOn: Binding(get: { _ = changed; return ExtensionDebuggerAPI.reachesBackground(context) },
                                             set: { UserDefaults.vane.set($0, forKey: ExtensionDebuggerAPI.backgroundKey + "." + owner); changed += 1 }))
                        if groups {
                            option("Dissolve its groups when it is done",
                                   detail: "A group whose tabs it has not controlled for a while goes; its tabs stay as ordinary tabs.",
                                   isOn: Binding(get: { _ = changed; return ExtensionTabGroups.dissolves(owner) },
                                                 set: { value in
                                                     Motion.list { UserDefaults.vane.set(value, forKey: ExtensionTabGroups.dissolvesKey + "." + owner); changed += 1 }
                                                     // The sweep for groups left idle meanwhile passed them over.
                                                     if value { host.sweepIdleGroups(of: context) }
                                                 }))
                            if dissolving { dissolveAfter }
                        }
                    }
                }
            }
        }
    }

    private var dissolving: Bool { _ = changed; return ExtensionTabGroups.dissolves(owner) }

    /// How long a group sits untouched before it dissolves.
    private var dissolveAfter: some View {
        HStack(spacing: Look.inset) {
            Text("Dissolve after").font(Look.text).foregroundStyle(Look.inkPrimary)
            Spacer(minLength: Look.inset)
            Picker("Dissolve after", selection: Binding(
                get: { _ = changed; return ExtensionTabGroups.dissolveAfter(owner) },
                set: {
                    UserDefaults.vane.set($0, forKey: ExtensionTabGroups.dissolveAfterKey + "." + owner); changed += 1
                    // The pending sweep slept the old time; a later one would never come.
                    host.sweepIdleGroups(of: context)
                })) {
                ForEach([1, 5, 10, 30, 60], id: \.self) { minutes in
                    Text(minutes == 60 ? "1 hour" : "\(minutes) minute\(minutes == 1 ? "" : "s")").tag(TimeInterval(minutes * 60))
                }
            }
            .labelsHidden().fixedSize()
        }
        .detailRowPadding()
    }

    private func option(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        ExtensionOptionRow(title: title, detail: detail, isOn: isOn)
    }
}
