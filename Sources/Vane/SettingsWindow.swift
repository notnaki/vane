import AppKit
import SwiftUI

/// Preferences that are not owned by the thing they configure. Everything else already has
/// a home (`Settings` in Develop.swift, `Blocker.enabled(for:)`, `Search.current`) and is read
/// straight from there.
@MainActor enum Prefs {
    static var folderUnlockMethod: FolderUnlockMethod {
        get { FolderUnlockMethod(rawValue: UserDefaults.vane.string(forKey: FolderUnlockMethod.key) ?? "") ?? .touchID }
        set { UserDefaults.vane.set(newValue.rawValue, forKey: FolderUnlockMethod.key) }
    }

    /// Empty means "whatever the current search engine's front page is", so switching
    /// engines moves the homepage with it until the user pins one down.
    static var homepage: URL {
        let stored = UserDefaults.vane.string(forKey: "homepage") ?? ""
        return Search.url(for: stored) ?? Search.current.home ?? Search.defaultEngine.home!
    }

    /// The background half of the updater. Off stops the polling; Vane ▸ Check for Updates…
    /// still works, because asking on purpose is not the thing anyone turned off.
    static var checkForUpdates: Bool {
        UserDefaults.vane.object(forKey: "checkForUpdates") as? Bool ?? true
    }

    /// Off is a real preference (a fresh window every launch), so it persists; on is the
    /// behaviour main.swift already had.
    static var restoreSession: Bool {
        get { UserDefaults.vane.object(forKey: "restoreSession") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "restoreSession") }
    }

    /// Settings › Advanced: what a launch after an unclean exit does. "continue" reopens the
    /// saved windows without asking, loading fresh pages when shown; "fresh" opens
    /// one empty window; "ask" is the old alert, for whoever wants to be asked.
    static let afterCrashChoices: [(name: String, key: String)] = [
        ("Continue where I left off", "continue"), ("Start fresh", "fresh"), ("Ask me", "ask"),
    ]
    static var afterCrash: String {
        get { UserDefaults.vane.string(forKey: "afterCrash") ?? "continue" }
        set { UserDefaults.vane.set(newValue, forKey: "afterCrash") }
    }

    /// Settings › Advanced: which way a new split opens. Side by side is Arc's answer and the
    /// default, so the key is only ever written by someone asking for stacked — and it is
    /// stored as the Bool `Split.vertical` already asks, rather than a second spelling of it.
    static var stackSplits: Bool {
        get { UserDefaults.vane.bool(forKey: "stackSplits") }
        set { UserDefaults.vane.set(newValue, forKey: "stackSplits") }
    }

    /// Settings › Advanced: how long an ordinary toast stands before it goes on its own.
    /// `Look.toastDuration` is the default and stays the number the look is drawn around;
    /// this is only the clock. The hover hold and the × are unaffected — a toast the pointer
    /// is on never ages out however short this is, and any toast can be closed outright.
    static var toastSeconds: Double {
        get { UserDefaults.vane.object(forKey: "toastSeconds") as? Double ?? Look.toastDuration }
        set { UserDefaults.vane.set(newValue, forKey: "toastSeconds") }
    }

    /// What the setting offers. ponytail: a fixed list like `archiveChoices`, not a seconds
    /// field — "4.5 s" is not a thing anyone wants from a toast, and a free field needs
    /// parsing, clamping and a unit to say the same five things.
    static let toastChoices: [(name: String, seconds: Double)] = [
        ("2 seconds", 2), ("3 seconds", 3), ("5 seconds", 5),
        ("8 seconds", 8), ("15 seconds", 15),
    ]

    /// Settings › Links. Little Vane (Arc's Little Arc) is Arc's default and Vane's: a link
    /// is something you look at once, not a tab you meant to collect. Stored as a string
    /// rather than a Bool so the Picker in `LinksPane` has something to tag its rows with,
    /// and so a third target (Arc's "Most Recent Space") can be added without a migration.
    static var openLinksInLittleArc: Bool {
        UserDefaults.vane.string(forKey: LinkTarget.key) != LinkTarget.currentSpace
    }

    /// Settings › General › Previews: a link out of a Favourite or a Pinned
    /// tab opens *over* the window rather than navigating the tab away from the place it is
    /// supposed to be. Absent means on, so the key is only ever written by someone turning
    /// it off. What it decides, exactly, is `Peek.route`.
    static var peekLinks: Bool {
        UserDefaults.vane.object(forKey: Peek.prefKey) as? Bool ?? true
    }
}

enum FolderUnlockMethod: String, CaseIterable {
    case touchID, system
    static let key = "folderUnlockMethod"
}

/// The two answers the Links pane's "Open links from other apps in" offers.
enum LinkTarget {
    static let key = "externalLinks"
    static let littleArc = "little"
    static let currentSpace = "space"
}

/// The settings window. ponytail: one NSWindow we own, made once and reused — the app has
/// no AppDelegate and no `Settings` scene to hang a SwiftUI settings scene off, and the
/// frame autosave gives "remembers where it was" for free.
@MainActor enum SettingsWindow {
    private static var window: NSWindow?
    static let presentationRequest = Notification.Name("VaneSettingsPresentation")
    /// The selected tab, shared by the toolbar (AppKit) and the panes (SwiftUI).
    private static let selection = SettingsSelection()
    private static let tabs = SettingsToolbar(selection)

    static func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            NotificationCenter.default.post(name: presentationRequest, object: selection.id)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = SettingsTab.all[0].title
        // Keep both profile columns and all toolbar tabs visible at the minimum width.
        w.minSize = NSSize(width: 760, height: 520)
        w.collectionBehavior = [.fullScreenNone]
        w.isReleasedWhenClosed = false        // closing must not free the instance we keep
        // Arc's tab bar is a preference-style toolbar: icon over word, the selected one in
        // a rounded tile, the title centred above, and the whole band a shade lighter than
        // the content. AppKit draws every part of that; a row of SwiftUI buttons drew none.
        let toolbar = NSToolbar(identifier: "VaneSettingsTabs")
        toolbar.delegate = tabs
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        w.toolbarStyle = .preference
        w.toolbar = toolbar
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier(selection.id)
        selection.toolbar = toolbar
        // Before the hosting view: the pane retitles the window as it appears, and it can
        // only do that once `window` is the one it is inside.
        window = w
        // Every `@AppStorage` in this file binds to `UserDefaults.standard` unless told
        // otherwise, which would leave a test instance's Settings toggles in the user's own
        // preferences. `UserDefaults.vane` *is* `.standard` in normal use; see Store.swift.
        let content = NSHostingView(rootView: SettingsView(selection: selection)
            .font(Look.text)
            .disclosureGroupStyle(FullHeaderDisclosureStyle())
            .defaultAppStorage(.vane))
        // The window owns its bounds and minimum size. SwiftUI's unconstrained
        // intrinsic measurement can wrap a pane into thousands of points of height
        // and enlarge this retained window on a section change.
        content.sizingOptions = []
        w.contentView = content
        // Position first, autosave second: setFrameUsingName reports whether there was one.
        if !w.setFrameUsingName("VaneSettings") { w.center() }
        w.setFrameAutosaveName("VaneSettings")
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NotificationCenter.default.post(name: presentationRequest, object: selection.id)
    }

    /// Open straight at one pane — Help ▸ Keyboard Shortcuts, and anything else that means
    /// "the setting you are after is over there".
    /// Passwords, Privacy and Search live in a vane://settings tab — see VanePages.swift.
    static func show(tab: String) {
        // Select before installing or revealing the hosting view.
        selection.id = tab
        show()
    }

    /// The title bar names the pane you are looking at, the way Arc's and System Settings'
    /// do — the tab bar is icons, so the title is where the full word lives.
    static func retitle(_ title: String) { window?.title = title }

    /// Whether a key event landed in this window. `ShortcutsPane`'s recorder asks: its event
    /// monitor is app-wide, so a keystroke anywhere else is not the shortcut being typed —
    /// see `ShortcutsPane.reach`. False once the window is closed, which is the case that
    /// left the recorder eating every key in the browser.
    static func holds(_ candidate: NSWindow?) -> Bool {
        guard let candidate, let window else { return false }
        return candidate === window && window.isVisible
    }

    /// Settings is open and in front, so a pane may start an unlock on its own.
    static var isKey: Bool { window.map { $0.isVisible && $0.isKeyWindow } ?? false }

    /// Told when this window closes; the token unregisters it again. Recorders and password
    /// drafts must let go of their temporary state as soon as Settings closes. The pane's
    /// `.onDisappear` never fires because its hosting view is kept for the next opening.
    static func onClose(_ then: @escaping @MainActor () -> Void) -> Any? {
        guard let window else { return nil }
        return NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated(then) }
    }
}

// MARK: - Tabs

/// One tab: icon, title (which is also the window title) and its pane. A list of values
/// rather than an enum plus two switches, so adding a tab is one line.
@MainActor struct SettingsTab: Identifiable {
    let id: String
    let title: String
    let icon: String
    /// Detail pages stay under their parent tab instead of crowding the toolbar.
    var parent: String? = nil
    let pane: (SettingsSelection) -> AnyView

    var toolbarID: String { parent ?? id }
    static var toolbarTabs: [SettingsTab] { all.filter { $0.parent == nil } }

    static let all: [SettingsTab] = [
        .init(id: "general", title: "General", icon: "gearshape",
              pane: { AnyView(GeneralPane(selection: $0)) }),
        .init(id: "profiles", title: "Profiles", icon: "person",
              pane: { AnyView(ProfilesPane(selection: $0)) }),
        .init(id: "max", title: "Max", icon: "command",
              pane: { _ in AnyView(MaxPane()) }),
        .init(id: "links", title: "Links", icon: "macwindow.on.rectangle",
              pane: { _ in AnyView(LinksPane()) }),
        .init(id: "shortcuts", title: "Shortcuts", icon: "keyboard",
              pane: { _ in AnyView(ShortcutsPane()) }),
        .init(id: "icon", title: "Icon", icon: "v.square",
              pane: { _ in AnyView(IconPane()) }),
        .init(id: "icloud", title: "iCloud", icon: "icloud",
              pane: { _ in AnyView(ICloudSettings(controller: .shared)) }),
        .init(id: "advanced", title: "Advanced", icon: "slider.horizontal.3",
              pane: { AnyView(AdvancedPane(selection: $0)) }),
        .init(id: "animations", title: "UI Animations", icon: "waveform.path", parent: "advanced",
              pane: { _ in AnyView(UIAnimationsPane()) }),
        .init(id: "previews", title: "Previews", icon: "rectangle.on.rectangle", parent: "general",
              pane: { _ in AnyView(PreviewsPane()) }),
        .init(id: "commandBar", title: "Command Bar", icon: "magnifyingglass", parent: "advanced",
              pane: { _ in AnyView(Pane { CommandBarSettings() }) }),
    ]
}

/// Which tab is showing. An object rather than SwiftUI state because two worlds write it:
/// the toolbar's action, and a pane sending the user elsewhere ("Privacy and Security" →
/// Advanced). Whichever writes, the toolbar's own highlight follows.
@MainActor final class SettingsSelection: ObservableObject {
    @Published var id = SettingsTab.all[0].id {
        didSet {
            let tab = SettingsTab.all.first { $0.id == id } ?? SettingsTab.all[0]
            toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tab.toolbarID)
        }
    }
    @Published var profileID: UUID?
    /// A dialog Privacy and Security opens on arrival (vane://settings/clearBrowserData).
    enum PrivacyRequest: Sendable { case clearData, websiteData }
    @Published var privacyRequest: PrivacyRequest?
    weak var toolbar: NSToolbar?
}

/// Feeds `SettingsTab.all` to the window's toolbar, one selectable item per tab.
@MainActor private final class SettingsToolbar: NSObject, NSToolbarDelegate {
    private let selection: SettingsSelection
    init(_ selection: SettingsSelection) { self.selection = selection }

    private var ids: [NSToolbarItem.Identifier] { SettingsTab.toolbarTabs.map { .init($0.id) } }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsTab.all.first(where: { $0.id == id.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.toolTip = tab.title
        item.image = NSImage(systemSymbolName: tab.icon, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(pick(_:))
        return item
    }

    @objc private func pick(_ sender: NSToolbarItem) { selection.id = sender.itemIdentifier.rawValue }
}

private struct SettingsView: View {
    @ObservedObject var selection: SettingsSelection

    private var current: SettingsTab {
        SettingsTab.all.first { $0.id == selection.id } ?? SettingsTab.all[0]
    }

    var body: some View {
        Group {
            if ["shortcuts", "animations"].contains(current.id) {
                // This pane owns a bounded scrolling list, so its search and guidance
                // stay in place while the rows scroll.
                pane
            } else {
                ScrollView { pane }.id(current.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.windowBackground)
        .toggleStyle(SettingsToggleStyle())
        .controlSize(.regular)
        .onAppear { SettingsWindow.retitle(current.title) }
        .onChange(of: selection.id) { SettingsWindow.retitle(current.title) }
        .vaneMotionPolicy()
    }

    private var pane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let parent = current.parent,
               let tab = SettingsTab.all.first(where: { $0.id == parent }) {
                Button { selection.id = parent } label: {
                    Label("Back to \(tab.title)", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .padding(.top, 20)
            }
            current.pane(selection)
        }
        .frame(maxWidth: current.id == "max" ? .infinity : 760, alignment: .leading)
        .padding(.horizontal, current.id == "max" ? 0 : 64)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .top)
    }

}

struct SettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).controlSize(.small)
    }
}

// MARK: - Card and row
//
// The shapes every pane is built from, so a preference looks the same wherever it lives: a
// grouped card of rows split by hairlines, a row that is a title plus one control, a grey
// footnote inside the card, a grey caption over it. Internal, not private: ShortcutsPane
// is built from the same pieces.

/// A grouped card. `_VariadicView` is how a container gets at its children one by one —
/// without it a ViewBuilder is one opaque blob and there is nowhere to put the hairlines.
/// `divided: false` for a card of links, which Arc runs together without lines.
struct SettingsCard<Content: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    var divided = true
    @ViewBuilder var content: Content

    init(divided: Bool = true, @ViewBuilder content: () -> Content) {
        self.divided = divided
        self.content = content()
    }

    var body: some View {
        Group {
            if divided {
                _VariadicView.Tree(DividedRows()) { content }
            } else {
                VStack(alignment: .leading, spacing: 0) { content }
            }
        }
        .background(chromeTheme.cardFill, in: .rect(cornerRadius: Look.cardRadius))
        .hairline(radius: Look.cardRadius, Look.cardStroke)
    }
}

private struct DividedRows: _VariadicView_MultiViewRoot {
    @ViewBuilder func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(spacing: 0) {
            ForEach(children) { child in
                child
                // Inset to the row content, like Arc's — a line that runs edge to edge
                // reads as a card boundary, not a row boundary.
                if child.id != last { Hairline().padding(.horizontal, Look.cardInset) }
            }
        }
    }
}

/// Decorative wayfinding shared by preference rows and navigation links.
struct SettingsIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol).font(Look.glyph)
            .foregroundStyle(.white)
            .frame(width: Look.iconTile, height: Look.iconTile)
            .background(tint, in: .rect(cornerRadius: Look.iconTileRadius))
            .accessibilityHidden(true)
    }
}

/// A title on the left, one control on the right.
struct SettingsRow<Trailing: View>: View {
    let title: String
    let icon: String?
    let tint: Color
    @ViewBuilder var trailing: Trailing

    init(_ title: String, icon: String? = nil, tint: Color = .blue,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Look.inset) {
            if let icon { SettingsIcon(symbol: icon, tint: tint) }
            Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Look.inset)
            trailing.layoutPriority(1)
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: Look.settingsRow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The grey sentence that explains a card, as its last row — under a hairline, inside the
/// stroke, the way Arc keeps an explanation with the thing it explains.
struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        // Arc's footnotes are a size down and a quiet grey (115 on 30).
        Text(text).font(Look.footnote).foregroundStyle(Look.inkQuiet)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Look.cardInset)
            .padding(.vertical, Look.inset + 2)
    }
}

/// A grey title over a card ("Your Data and Settings", "File"), set in from the margin by
/// the same inset as the rows beneath it, so it lines up with their text.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset - 2) {
            // Caption-sized, the way Arc heads "Your Data and Settings" (11pt, 109 on 27).
            Text(title).font(Look.caption).foregroundStyle(Look.inkQuiet)
                .padding(.horizontal, Look.cardInset)
            content
        }
    }
}

/// The native disclosure, but its whole header row toggles, not only the chevron.
struct FullHeaderDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        DisclosureGroup(isExpanded: configuration.$isExpanded) {
            // Undo the `.automatic` below for disclosures nested in this one's content.
            configuration.content.disclosureGroupStyle(FullHeaderDisclosureStyle())
        } label: {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
                .onTapGesture { Motion.animate(Look.quick) { configuration.isExpanded.toggle() } }
        }
        // The inner group must render natively, not re-enter this style.
        .disclosureGroupStyle(.automatic)
    }
}

/// A compact category whose controls and explanations appear only when requested.
struct SettingsDisclosure<Content: View>: View {
    let title: String
    let summary: String
    let icon: String
    let tint: Color
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    init(_ title: String, summary: String, icon: String, tint: Color,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.summary = summary
        self.icon = icon
        self.tint = tint
        self.content = content()
    }

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded }, set: { value in
            if reduceMotion { expanded = value }
            else { Motion.animate(Look.quick) { expanded = value } }
        })) {
            if expanded { content.padding(.top, Look.inset) }
        } label: {
            HStack(spacing: Look.inset) {
                SettingsIcon(symbol: icon, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                    Text(summary).font(Look.footnote).foregroundStyle(Look.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: Look.settingsRow, alignment: .leading)
        }
    }
}

/// The vertical rhythm of a pane: cards a gap apart.
private struct Pane<Content: View>: View {
    var spacing: CGFloat = Look.inset * 1.5
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.top, Look.inset * 2)
    }
}

/// A text field that reads as a control rather than a hole in the card.
private struct FieldStyle: ViewModifier {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).font(Look.text)
            .padding(.horizontal, Look.inset)
            .frame(height: Look.settingsControl)
            .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
    }
}

/// One search treatment throughout Settings, including focus and clear behavior.
struct SettingsSearchField: View {
    let placeholder: String
    @Binding var text: String
    var label: String
    var hint: String
    var focus: FocusState<Bool>.Binding?
    @FocusState private var focused: Bool
    @Environment(\.spaceChromeTheme) private var chromeTheme

    init(_ placeholder: String, text: Binding<String>, label: String? = nil,
         hint: String = "", focus: FocusState<Bool>.Binding? = nil) {
        self.placeholder = placeholder
        _text = text
        self.label = label ?? placeholder
        self.hint = hint
        self.focus = focus
    }

    var body: some View {
        let fieldFocus = focus ?? $focused
        HStack(spacing: Look.inset) {
            Image(systemName: "magnifyingglass").font(Look.fieldIcon)
                .foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain).font(Look.text)
                .focused(fieldFocus)
                .accessibilityLabel(label).accessibilityHint(hint)
            if !text.isEmpty {
                Button { text = ""; fieldFocus.wrappedValue = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Look.cardInset)
        .frame(height: Look.settingsSearch)
        .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Look.chipRadius)
                .strokeBorder(fieldFocus.wrappedValue ? Color.accentColor : .clear, lineWidth: 2)
        }
    }
}

private extension View {
    func settingsField() -> some View { modifier(FieldStyle()) }
}

// MARK: - General

private struct GeneralPane: View {
    @ObservedObject var selection: SettingsSelection
    @AppStorage("warnBeforeQuit") private var warnQuit = true
    @AppStorage("checkForUpdates") private var autoUpdate = true
    @AppStorage(UpdateChannel.preferenceKey) private var updateChannel = UpdateChannel.stable.rawValue
    @AppStorage(InteractionSounds.preferenceKey) private var interactionSounds = false
    @AppStorage(TrackpadHaptics.preferenceKey) private var trackpadHaptics = true
    @AppStorage(SpaceFooterPreferences.showIconsKey) private var showSpaceIcons = true
    @AppStorage(SpaceFooterPreferences.iconScaleKey) private var spaceIconScale = 1.0
    @AppStorage(Look.interfaceStyleKey) private var interfaceStyle = "default"
    @AppStorage(TabRowGlyph.favouriteGoHomeKey, store: .vane) private var favouriteGoHome = true
    @State private var isDefault = URLHandling.isDefaultBrowser

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Default browser", icon: "globe", tint: .blue) {
                    Button(isDefault ? "Vane is your default browser" : "Make Vane Default…") {
                        URLHandling.makeDefaultBrowser()
                        isDefault = URLHandling.isDefaultBrowser
                    }
                    .disabled(isDefault)
                }
                SettingsRow("Warn before quitting", icon: "hand.raised.fill", tint: .red) {
                    Toggle("Warn before quitting", isOn: $warnQuit).labelsHidden()
                }
                SettingsRow("Interaction sounds", icon: "speaker.wave.2.fill", tint: .blue) {
                    Toggle("Play subtle interaction sounds", isOn: $interactionSounds).labelsHidden()
                        .onChange(of: interactionSounds) { _, enabled in
                            if enabled { InteractionSounds.play(.copy) }
                        }
                }
                SettingsRow("Trackpad haptics", icon: "hand.point.up.left.fill", tint: .orange) {
                    Toggle("Trackpad haptics", isOn: $trackpadHaptics).labelsHidden()
                        .help("Tap a Force Touch trackpad when a drag snaps into place.")
                }
                SettingsRow("Space icons in the footer", icon: "square.grid.2x2.fill", tint: .purple) {
                    Toggle("Show Space icons in the footer", isOn: $showSpaceIcons).labelsHidden()
                        .help("Show every Space’s icon. Turn off to use dots for inactive Spaces.")
                }
                SettingsRow("Space icon size", icon: "textformat.size", tint: .purple) {
                    Slider(value: $spaceIconScale, in: SpaceFooterPreferences.iconScales, step: 0.1) {
                        Text("Space icon size")
                    } minimumValueLabel: {
                        Image(systemName: "circle.fill").font(.system(size: 6))
                    } maximumValueLabel: {
                        Image(systemName: "circle.fill").font(.system(size: 11))
                    }
                    .labelsHidden().frame(width: Look.settingsPicker)
                    .help("How large the Space icons and dots at the foot of the sidebar are drawn.")
                }
                SettingsRow("Back to Pinned URL button on favourites", icon: "arrow.uturn.backward", tint: .purple) {
                    Toggle("Show the Back to Pinned URL button on favourites", isOn: $favouriteGoHome).labelsHidden()
                        .help("Show a corner button on a favourite that has left its saved page. Back to Pinned URL stays in its right-click menu.")
                }
                SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                    Picker("Interface style", selection: $interfaceStyle) {
                        Text("Default").tag("default")
                        Text("Streamlined").tag("streamlined")
                    }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .help("Streamlined tightens the sidebar and command bar. Applies the next time Vane opens.")
                }
            }

            SettingsCard(divided: false) {
                DataRow(icon: "rectangle.on.rectangle", tint: .purple, title: "Previews") {
                    selection.id = "previews"
                }
                DataRow(icon: "person.fill", tint: .green, title: "Search, downloads, and profiles") {
                    selection.id = "profiles"
                }
            }

            SettingsDisclosure("Updates", summary: "Automatic checks and release channel",
                               icon: "arrow.triangle.2.circlepath", tint: .blue) {
                SettingsCard {
                    SettingsRow("Check for updates automatically", icon: "arrow.triangle.2.circlepath", tint: .blue) {
                        Toggle("Automatically check for Vane updates", isOn: $autoUpdate).labelsHidden()
                            .onChange(of: autoUpdate) { Updater.shared.reschedule() }
                    }
                    UpdateChannelSettings(selection: $updateChannel)
                }
            }
        }
        .onAppear { isDefault = URLHandling.isDefaultBrowser }
    }
}

/// The command bar's assistant and appearance, in General: vane://settings' Search engine
/// section is search engines only, as Arc's is.
private struct CommandBarSettings: View {
    @AppStorage("aiAssistant") private var assistantID = AIChat.all[0].id
    @AppStorage(Look.barVisibleRowsKey) private var visibleRows = Look.barVisibleRows
    @AppStorage(Look.barTopKey) private var barTop = Look.barTop
    @AppStorage(Look.barAnimationsKey) private var barAnimations = true

    var body: some View {
        SettingsCard {
            SettingsRow("AI assistant", icon: "sparkles", tint: .purple) {
                Picker("AI assistant", selection: $assistantID) {
                    ForEach(AIChat.all) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
            }
            SettingsRow("Results shown", icon: "list.bullet", tint: .blue) {
                Stepper("\(Look.clampedVisibleRows(visibleRows))", value: $visibleRows,
                        in: Look.barVisibleRowsRange)
                Button("Reset") { visibleRows = Look.barVisibleRows }
                    .controlSize(.small)
                    .disabled(Look.clampedVisibleRows(visibleRows) == Look.barVisibleRows)
                    .accessibilityLabel("Reset results shown")
            }
            SettingsRow("Bar position", icon: "rectangle.topthird.inset.filled", tint: .blue) {
                Slider(value: $barTop, in: Look.barTopRange) { Text("Bar position") }
                    minimumValueLabel: { Text("Top") } maximumValueLabel: { Text("Middle") }
                    .labelsHidden().frame(width: 220)
                Button("Reset") { barTop = Look.barTop }
                    .controlSize(.small)
                    .disabled(barTop == Look.barTop)
                    .accessibilityLabel("Reset bar position")
            }
            SettingsRow("Animate results", icon: "waveform.path", tint: .blue) {
                Toggle("", isOn: $barAnimations).labelsHidden()
            }
            Footnote("Press Tab in the address bar to ask the assistant instead of searching.")
        }
    }
}

/// Native controls keep channel choice beside the existing automatic-check preference.
struct UpdateChannelSettings: View {
    @Binding var selection: String

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow("Update channel", icon: "arrow.triangle.branch", tint: .blue) {
                Picker("Update channel", selection: Binding(
                    get: { selection },
                    set: { value in
                        Motion.animate(Look.quick) { selection = value }
                        Updater.shared.channelChanged()
                    }
                )) {
                    ForEach(UpdateChannel.allCases, id: \.rawValue) { channel in
                        Text(channel.title).tag(channel.rawValue)
                    }
                }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
            }
            Footnote(UpdateChannel.stored(selection).explanation)
                .contentTransition(.opacity)
        }
    }
}

private struct PreviewsPane: View {
    @AppStorage("linkPreviews") private var previews = true
    @AppStorage(Peek.prefKey) private var peekLinks = true
    @AppStorage(LibraryHoverCategory.key) private var libraryPreview = "downloads"

    @AppStorage(TabPreviewCard.key) private var tabPreviews = true
    @AppStorage("favouritePreviews") private var favourites = true
    @AppStorage("favouritePreviews.github") private var favouriteGitHub = true
    @AppStorage("favouritePreviews.gmail") private var favouriteGmail = true
    @AppStorage("favouritePreviews.calendar") private var favouriteCalendar = true

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Show tab previews on hover", icon: "rectangle.on.rectangle.angled", tint: .purple) {
                    Toggle("Show tab previews on hover", isOn: $tabPreviews).labelsHidden()
                }
                Footnote("Rest the pointer on a sidebar tab to see how its page last looked. Asleep tabs show their last picture and are never woken for it.")
            }
            SettingsCard {
                SettingsRow("Preview favourites on hover", icon: "star.fill", tint: .purple) {
                    Toggle("Preview favourites on hover", isOn: $favourites).labelsHidden()
                }
                SettingsRow("GitHub pull requests", icon: "arrow.triangle.pull", tint: .purple) { Toggle("GitHub favourite previews", isOn: $favouriteGitHub).labelsHidden().disabled(!favourites) }
                SettingsRow("Gmail inbox", icon: "envelope.fill", tint: .purple) { Toggle("Gmail favourite previews", isOn: $favouriteGmail).labelsHidden().disabled(!favourites) }
                SettingsRow("Google Calendar events", icon: "calendar", tint: .purple) { Toggle("Google Calendar favourite previews", isOn: $favouriteCalendar).labelsHidden().disabled(!favourites) }
                Footnote("Uses each favourite’s profile and signed-in website session. Loading a preview visits the site. Data stays in memory; unsupported page layouts show Open Site. Focus a favourite and press ⌥↓ to preview it. Private windows show a fallback.")
            }
            SettingsCard {
                SettingsRow("Library hover preview", icon: "books.vertical.fill", tint: .purple) {
                    Picker("Library hover preview", selection: $libraryPreview) {
                        ForEach(LibraryHoverCategory.allCases) { category in
                            Text(category.title).tag(category.rawValue)
                        }
                    }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                Footnote("Hover the sidebar bucket to see up to four items from this section, with the newest at the bottom. Downloads is the default. Off hides the preview. Private windows show only their own downloads, media, and archived tabs.")
            }
            SettingsCard {
                SettingsRow("Preview links on hover", icon: "link", tint: .purple) {
                    Toggle("Preview links on hover", isOn: $previews).labelsHidden()
                }
                Footnote("Hover over a link to preview the page. The website sees a visit when its preview loads. A page summary follows when Max is enabled and its selected summary connection is available.")
            }
            SettingsCard {
                SettingsRow("Open links from pinned tabs in Peek", icon: "rectangle.on.rectangle", tint: .purple) {
                    Toggle("Open links from pinned tabs in Peek", isOn: $peekLinks).labelsHidden()
                }
                Footnote("Links to other sites open over your window, keeping your pinned tab in place. Escape closes the preview; ⌘O keeps it as a tab. Shift-click reverses this preference for one link.")
            }
        }
        .onChange(of: favourites) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteGitHub) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteGmail) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteCalendar) { FavouritePreviews.shared.preferencesChanged() }
    }
}

// MARK: - Profiles

private struct ProfilesPane: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var selection: SettingsSelection
    @ObservedObject private var manager = ProfileManager.shared
    private var selected: UUID {
        get { selection.profileID ?? manager.active.id }
        nonmutating set { selection.profileID = newValue }
    }
    @AppStorage("searchEngine") private var engineID = Search.defaultEngine.id
    @AppStorage("searchSuggestions") private var suggestions = false
    @State private var archiveAfter = Prefs.archiveAfter
    /// Non-nil while a profile row is an editable field rather than a label.
    @State private var renaming: UUID?
    @State private var draft = ""
    /// The right-hand name field. Separate from `draft` on purpose: focusing a TextField
    /// writes through its binding, so sharing one would put the list row into rename mode
    /// the moment the field was touched.
    @State private var name = ""
    /// Spaces come off disk, so they are read once per selection rather than per redraw.
    @State private var spaces: [Space] = []
    @State private var newSpace = ""
    /// Where this profile's downloads go, and whether it asks first. Read on selection
    /// rather than through @AppStorage: the key is per profile, so it changes as the
    /// selection does.
    @State private var downloadDirectory = DownloadLocation.systemDownloads
    @State private var askWhereToSave = false
    @State private var screenshotsInMedia = false
    /// So a row that has just become a text field is the one the keystrokes go to.
    @FocusState private var renameFocused: Bool

    private var profile: Profile {
        manager.profiles.first { $0.id == selected } ?? manager.profiles[0]
    }

    var body: some View {
        Pane {
            Text("Profiles keep your browsing separate — history, logins, cookies and "
                 + "extensions. A Space lives in exactly one Profile.")
                .font(Look.text)
                .fixedSize(horizontal: false, vertical: true)

            if !manager.saveFailures.isEmpty {
                ProfileSaveNotice(manager: manager)
            }

            HStack(alignment: .top, spacing: 10) {
                // The list runs the full height of the controls beside it, like Arc's, so
                // the two columns read as one layout rather than a card and a stack.
                list.frame(width: 200).frame(maxHeight: .infinity)
                VStack(alignment: .leading, spacing: Look.inset * 1.5) {
                    searchCard
                    downloadsCard
                    SettingsSection("Your Data and Settings") { data }
                    DisclosureGroup("Manage Profile and Spaces") {
                        VStack(alignment: .leading, spacing: 12) {
                            identity
                            spacesCard
                        }
                        .padding(.top, 10)
                    }
                    .font(Look.text)
                    .padding(.horizontal, Look.cardInset)
                }
            }
        }
        .onAppear { reload() }
        // Not `renaming = nil` here: creating a profile selects it *and* opens its row for
        // renaming, and this fires after both.
        .onChange(of: selected) { reload() }
        .onChange(of: manager.profiles) { reload() }
    }

    // MARK: the list

    private var list: some View {
        SettingsCard(divided: false) {
            Text("Your Profiles").font(Look.caption).foregroundStyle(Look.inkSecondary)
                .padding(.horizontal, Look.cardInset)
                .frame(maxWidth: .infinity, minHeight: Look.settingsRow, alignment: .leading)
            Hairline()
            VStack(spacing: 0) {
                ForEach(Array(manager.profiles.enumerated()), id: \.element.id) { i, p in
                    if i > 0 { Hairline().padding(.horizontal, Look.cardInset) }
                    row(p)
                }
            }
            .padding(.vertical, Look.inset / 2)
            Spacer(minLength: 0)
            Hairline()
            HStack(spacing: 0) {
                Button { add() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New Profile")
                rule
                Button { remove() } label: { Image(systemName: "minus") }
                    .accessibilityLabel("Delete Profile")
                    .disabled(manager.profiles.count < 2)
                rule
                Button { draft = profile.name; renaming = profile.id } label: {
                    Image(systemName: "pencil")
                }
                .accessibilityLabel("Rename Profile")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(height: Look.settingsRow)
            .padding(.horizontal, Look.inset)
        }
    }

    /// Between the list's footer buttons, the way Arc rules them apart.
    private var rule: some View {
        Rectangle().fill(Look.hairline)
            .frame(width: 1, height: Look.rowHeight - Look.inset)
            .padding(.horizontal, Look.inset + 2)
    }

    private func row(_ p: Profile) -> some View {
        HStack(spacing: Look.inset) {
            if renaming == p.id {
                TextField("", text: $draft)
                    .textFieldStyle(.plain).font(Look.text)
                    .focused($renameFocused)
                    .onAppear { renameFocused = true }
                    .onSubmit { manager.rename(p.id, to: draft); renaming = nil; rebuild() }
            } else {
                Text(p.name).font(Look.text).foregroundStyle(Look.inkPrimary)
                Spacer(minLength: Look.inset)
                Text(spaceCount(p)).font(Look.caption).foregroundStyle(Look.inkSecondary)
            }
        }
        .padding(.horizontal, Look.inset)
        // Arc's list rows: a 32pt fill set 15 in from the card, on a 40 pitch.
        .frame(height: Look.listRow)
        .background(p.id == selected ? chromeTheme.accentSelected : .clear,
                    in: .rect(cornerRadius: Look.chipRadius))
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, Look.listRowGap)
        .contentShape(.rect)
        .onTapGesture { renaming = nil; selected = p.id }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(p.id == selected ? [.isSelected] : [])
    }

    /// New profiles land in rename mode: naming a thing is the point of making it, and this
    /// is the settings surface, so it does not need Menu.swift's NSAlert prompt.
    private func add() {
        let p = manager.create(name: "New Profile")
        selected = p.id
        draft = p.name
        renaming = p.id
        rebuild()
    }

    private func remove() {
        let victim = profile
        guard confirm("Delete the profile “\(victim.name)”?", "Delete",
                      "Its history, bookmarks, saved passwords, cookies and extensions are "
                      + "deleted with it. This cannot be undone." + ProfileManager.recoveryNote) else { return }
        Task { @MainActor in
            if await manager.deleteAsync(victim.id) {
                selected = manager.active.id
                _ = Windows.switchTo(profile: manager.active)
                rebuild()
            } else {
                Toasts.show("Couldn’t delete profile. Its data was kept.")
            }
        }
    }

    // MARK: the profile

    /// Spoken names for `ProfileManager.palette`.
    private static let colourNames = ["#6E7DD2": "Indigo", "#D2795E": "Coral", "#4FA07A": "Green",
                                      "#B45FA8": "Purple", "#C7A03E": "Gold", "#5AA3C7": "Blue"]

    private var identity: some View {
        SettingsCard {
            SettingsRow("Name") {
                TextField("", text: $name)
                    .onSubmit { manager.rename(profile.id, to: name); rebuild() }
                    .settingsField().frame(width: 200)
            }
            SettingsRow("Colour") {
                HStack(spacing: Look.inset) {
                    ForEach(ProfileManager.palette, id: \.self) { hex in
                        // A button, so the keyboard and VoiceOver reach it, drawn as the plain swatch.
                        Button { manager.setColor(hex, for: profile.id) } label: {
                            Circle().fill(swatch(hex))
                                .frame(width: 18, height: 18)
                                .overlay {
                                    Circle().strokeBorder(Color.primary,
                                                          lineWidth: hex == profile.colorHex ? 2 : 0)
                                }
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Self.colourNames[hex] ?? "Colour \(hex)")
                        .accessibilityAddTraits(hex == profile.colorHex ? [.isSelected] : [])
                    }
                }
            }
        }
    }

    private var spacesCard: some View {
        SettingsCard {
            ForEach(spaces) { space in
                SettingsRow(space.name) {
                    Button {
                        // The sidebar's own Delete Space, minus the alert: the pages go to
                        // the Archive and the folder shape is forgotten. This used to call
                        // `deleteSpace` bare, which dropped both.
                        Task { @MainActor in
                            _ = await Spaces.deleteAsync(space.id, in: profile.id)
                            reload(); rebuild()
                        }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Delete the space \(space.name)")
                }
            }
            SettingsRow("New Space…") {
                TextField("", text: $newSpace, prompt: Text("Name"))
                    .onSubmit {
                        let name = newSpace.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        manager.createSpace(name: name, in: profile.id)
                        for store in TabStore.all where store.profileID == profile.id {
                            store.resolveStaleSpace()
                            store.spacesChanged()
                        }
                        newSpace = ""
                        reload(); rebuild()
                    }
                    .settingsField().frame(width: 200)
            }
        }
    }

    private var searchCard: some View {
        SettingsCard {
            SettingsRow("Search engine", icon: "magnifyingglass", tint: .blue) {
                Picker("Search engine", selection: $engineID) {
                    ForEach(Search.all) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().frame(width: 145, alignment: .trailing)
            }
            SettingsRow("Manage search", icon: "slider.horizontal.3", tint: .blue) {
                Button("Search Settings…") { open(.search) }
            }
            SettingsRow("Include search engine suggestions", icon: "text.bubble.fill", tint: .blue) {
                Toggle("Include search engine suggestions", isOn: $suggestions).labelsHidden()
            }
            Footnote("Search and archive preferences apply to all profiles. Suggestions send what you type to your search engine; they stay off in private windows.")
        }
    }

    /// Arc keeps the download folder in Profiles, beside the search engine and the archive
    /// cadence — work and personal do not file their downloads in the same place.
    private var downloadsCard: some View {
        SettingsCard {
            SettingsRow("Archive tabs after", icon: "archivebox.fill", tint: .green) {
                Picker("Archive tabs after", selection: $archiveAfter) {
                    ForEach(Prefs.archiveChoices, id: \.after) { Text($0.name).tag($0.after) }
                }
                .labelsHidden().fixedSize()
                .onChange(of: archiveAfter) { Prefs.archiveAfter = archiveAfter }
            }
            SettingsRow("Download location", icon: "folder.fill", tint: .green) {
                Button(DownloadLocation.label(downloadDirectory)) {
                    if let picked = DownloadLocation.choose(for: profile.id,
                                                            current: downloadDirectory) {
                        downloadDirectory = picked
                    }
                }
                .help(downloadDirectory.path)
                .accessibilityLabel("Download location, \(downloadDirectory.path)")
                .accessibilityHint("Choose the folder downloads are saved into.")
                .disabled(askWhereToSave)
            }
            SettingsRow("Ask where to save each file", icon: "square.and.arrow.down", tint: .green) {
                Toggle("", isOn: $askWhereToSave).labelsHidden()
                    .onChange(of: askWhereToSave) {
                        DownloadLocation.setAskEveryTime(askWhereToSave, for: profile.id)
                    }
            }
            SettingsRow("Show screenshots in Media", icon: "camera.viewfinder", tint: .green) {
                // Turning it on is choosing the folder; a cancelled picker leaves it off.
                Toggle("", isOn: Binding(get: { screenshotsInMedia }, set: { on in
                    if on { screenshotsInMedia = Screenshots.choose() != nil }
                    else { Screenshots.turnOff(); screenshotsInMedia = false }
                })).labelsHidden()
            }
            Footnote("Only Today tabs auto-archive. Favourites and pinned tabs stay put. Downloads are saved to this profile’s folder. Screenshots you take with ⌘⇧3, ⌘⇧4 or ⌘⇧5 appear in Media for every profile except private windows.")
        }
    }

    private var data: some View {
        SettingsCard(divided: false) {
            VStack(spacing: 0) {
                // Arc's arrow rows open Chromium's pages in a tab; these open Vane's, for
                // this profile even when no Space uses it (Arc's rows do nothing then).
                DataRow(icon: "lock.fill", tint: .blue, title: "Privacy and Security") { open(.privacy) }
                // The same place Menu.swift's Manage Saved Passwords… goes.
                DataRow(icon: "key.fill", tint: .green, title: "Passwords") { open(.passwords) }
                DataRow(icon: "externaldrive.fill", tint: .blue, title: "Website Data") { open(.siteData) }
                DataRow(icon: "trash.fill", tint: .red, title: "Clear Browsing Data") { open(.clearBrowserData) }
            }
            .padding(.vertical, Look.inset / 2)
        }
    }

    private func open(_ section: VaneSettingsSection) {
        VanePages.open(.settings(section), profileID: profile.id)
    }

    private func reload() {
        spaces = manager.spaces(for: profile.id)
        name = profile.name
        downloadDirectory = DownloadLocation.directory(for: profile.id)
        askWhereToSave = DownloadLocation.askEveryTime(for: profile.id)
        screenshotsInMedia = Screenshots.isOn
        archiveAfter = Prefs.archiveAfter
        engineID = Search.current.id
    }

    /// "1 Space", not "1 Spaces".
    private func spaceCount(_ p: Profile) -> String {
        let n = manager.spaces(for: p.id).count
        return n == 1 ? "1 Space" : "\(n) Spaces"
    }

    /// `colorHex` is the one place a hex colour is allowed — it is the user's own accent for
    /// a profile, not a colour this design chose. Anything unparseable falls back to the
    /// accent colour rather than to black.
    private func swatch(_ hex: String) -> Color {
        var value: UInt64 = 0
        guard Scanner(string: String(hex.drop { $0 == "#" })).scanHexInt64(&value) else {
            return .accentColor
        }
        return Color(.sRGB, red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

/// A row from Arc's "Your Data and Settings": a white glyph in a coloured square, a title,
/// and an arrow saying this goes somewhere.
private struct DataRow: View {
    let icon: String
    let tint: Color
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Look.inset) {
                SettingsIcon(symbol: icon, tint: tint)
                Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                Spacer(minLength: Look.inset)
                Image(systemName: "arrow.right").foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, Look.cardInset)
            .frame(height: Look.linkRow)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // The label is an HStack, so VoiceOver would otherwise reach an unnamed button.
        .accessibilityLabel(title)
    }
}

// MARK: - Max

// MARK: - Links

private struct LinksPane: View {
    @AppStorage(LinkTarget.key) private var externalLinks = LinkTarget.littleArc
    @AppStorage(LinkInteraction.Preferences.littleKey) private var littleLinks = true
    @AppStorage(LinkInteraction.Preferences.shiftKey) private var shiftPeek = true
    @AppStorage(CompactBar.prefKey) private var autoHideBar = false

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Open links from other apps in", icon: "macwindow.on.rectangle", tint: .green) {
                    Picker("Open links from other apps in", selection: $externalLinks) {
                        Text("Little Vane").tag(LinkTarget.littleArc)
                        Text("Current Space").tag(LinkTarget.currentSpace)
                    }
                    .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                Footnote("A Little Vane is a small window with one page and no sidebar: read "
                         + "it, then close it with \u{2318}W — or press \u{2318}O to keep it as a "
                         + "tab in a Space. Current Space puts every link straight into the "
                         + "window you already have open.")
            }

            SettingsCard {
                SettingsRow("Open ⌥⌘-clicked links in Little Vane", icon: "macwindow", tint: .green) {
                    Toggle("Open ⌥⌘-clicked links in Little Vane", isOn: $littleLinks).labelsHidden()
                }
                SettingsRow("Open ⇧-clicked links in Peek", icon: "rectangle.on.rectangle", tint: .green) {
                    Toggle("Open ⇧-clicked links in Peek", isOn: $shiftPeek).labelsHidden()
                }
                Footnote("Hold ⌘ over a link to open a background tab, or ⇧⌘ to open and focus it. "
                         + "⌥ opens a link in Split View. The hint at the bottom of the page "
                         + "updates as you hold or release these keys.")
            }

            SettingsCard {
                SettingsRow("Auto-hide toolbar in Little Vane and Peek", icon: "menubar.arrow.up.rectangle", tint: .green) {
                    Toggle("Auto-hide toolbar in Little Vane and Peek", isOn: $autoHideBar).labelsHidden()
                }
                Footnote("The page fills the window. Move the pointer to the top edge to show "
                         + "the toolbar over it; \u{2318}L and \u{21E7}\u{2318}C show it too. It stays while "
                         + "you use it, and always with VoiceOver. In full screen the top edge "
                         + "brings back the menu bar and the toolbar together.")
            }

            // Arc's Air Traffic Control, directly under the preference it overrides — a rule
            // only makes sense next to the default it is an exception to. See AirTraffic.swift.
            SettingsSection("Air Traffic Control") { AirTrafficCard() }

        }
    }
}

// MARK: - Search Settings

struct SearchPane: View {
    // The key `Search.current` reads. AppStorage so the picker redraws itself.
    @AppStorage("searchEngine") private var engineID = Search.defaultEngine.id
    // Absent = off. Deliberately not defaulted on: turning this on sends what you type to
    // the search engine before you press Return.
    @AppStorage("searchSuggestions") private var suggestions = false
    // Neither list is @Published, so the views mirror them and refresh on every mutation.
    @State private var engines = Search.all
    @State private var newName = ""
    @State private var newTemplate = ""
    @State private var bangs = Bangs.custom
    @State private var newBang = ""
    @State private var newBangURL = ""
    /// The sentence `Bangs.add` came back with when it refused.
    @State private var bangError: String?

    private var engineIsValid: Bool {
        !newName.trimmingCharacters(in: .whitespaces).isEmpty
            && Search.validTemplate(newTemplate.trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Search engine", icon: "magnifyingglass", tint: .blue) {
                    Picker("Search engine", selection: $engineID) {
                        ForEach(engines) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                SettingsRow("Search suggestions", icon: "text.bubble.fill", tint: .blue) {
                    Toggle("", isOn: $suggestions).labelsHidden()
                }
                ForEach(Search.custom) { engine in
                    SettingsRow(engine.name) {
                        Text(engine.queryTemplate).font(Look.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button {
                            Search.remove(engine)
                            engines = Search.all
                            engineID = Search.current.id
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Remove the engine \(engine.name)")
                    }
                }
                SettingsRow("Add an engine") {
                    TextField("", text: $newName, prompt: Text("Name"))
                        .settingsField().frame(width: 100)
                    TextField("", text: $newTemplate,
                              prompt: Text("https://example.com/search?q=%s"))
                        .settingsField().frame(width: 230)
                    Button("Add") {
                        let name = newName.trimmingCharacters(in: .whitespaces)
                        Search.add(SearchEngine(
                            id: id(for: name), name: name,
                            queryTemplate: newTemplate.trimmingCharacters(in: .whitespaces)))
                        engines = Search.all
                        newName = ""; newTemplate = ""
                    }
                    .disabled(!engineIsValid)
                }
                Footnote("Suggestions send what you type to your search engine. A custom engine's "
                         + "address needs one %s where the search words go.")
            }

            SettingsCard {
                SettingsRow("Your bangs", icon: "exclamationmark", tint: .purple) {
                    Button("Restore Defaults") { Bangs.reset(); bangs = Bangs.custom }
                        .disabled(bangs.isEmpty)
                }
                ForEach(bangs) { bang in
                    SettingsRow("!" + bang.keyword) {
                        Text(bang.queryTemplate).font(Look.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button {
                            Bangs.remove(bang.keyword)
                            bangs = Bangs.custom
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Remove the bang !\(bang.keyword)")
                    }
                }
                SettingsRow("Add a bang") {
                    TextField("", text: $newBang, prompt: Text("!gh"))
                        .settingsField().frame(width: 70)
                    TextField("", text: $newBangURL,
                              prompt: Text("https://github.com/search?q=%s"))
                        .settingsField().frame(width: 260)
                    Button("Add") { addBang() }
                        .disabled(newBang.isEmpty || newBangURL.isEmpty)
                }
                if let bangError {
                    Text(bangError).font(Look.text).foregroundStyle(.red)
                        .padding(.horizontal, Look.cardInset)
                        .padding(.vertical, Look.inset + 2)
                }
                Footnote("!gh swift searches GitHub. Yours win over the \(Bangs.builtIn.count) built in.")
            }
        }
    }

    private func addBang() {
        let result = Bangs.add(Bang(bang: newBang, newBang, newBangURL))
        switch result {
        case .rejected(let reason):
            bangError = reason
        case .accepted:
            bangError = nil
            newBang = ""; newBangURL = ""
            bangs = Bangs.custom
        }
    }

    /// ponytail: slugged name plus a counter. Two engines called the same thing is the
    /// only collision that matters and this is enough to stop it.
    private func id(for name: String) -> String {
        let base = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let slug = base.isEmpty ? "custom" : base
        var candidate = slug
        var n = 2
        while Search.all.contains(where: { $0.id == candidate }) {
            candidate = slug + String(n)
            n += 1
        }
        return candidate
    }
}

// MARK: - Icon

private struct IconPane: View {
    @State private var chosen = AppIcon.current
    var body: some View {
        Pane {
            SettingsCard {
                ForEach(AppIcon.variants, id: \.name) { variant in
                    iconRow(variant.image, title: variant.name, selected: chosen == variant.name) {
                        AppIcon.apply(variant.name)
                        chosen = AppIcon.current
                    }
                }
            }
        }
    }

    private func iconRow(_ image: NSImage, title: String, selected: Bool,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(Look.Typography.sidebarHeading.font)
                        .foregroundStyle(Look.inkPrimary)
                    if selected {
                        Text("CURRENT ICON").font(Look.Typography.compactCaption.font)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 24)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Advanced

/// A bounded detail page: search and reset stay visible while the animation rows scroll.
struct UIAnimationsPane: View {
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            HStack(spacing: Look.inset) {
                SettingsSearchField("Search animations", text: $query)
                Button("Reset All") { UIAnimation.resetAll() }
                    .controlSize(.large)
                    .help("Restore every animation speed, including hidden search results")
            }
            Text("Below 1× is slower; above 1× is faster. Changes apply to the next animation.")
                .font(Look.footnote).foregroundStyle(Look.inkQuiet)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                let matches = UIAnimation.search(query)
                if matches.isEmpty {
                    SettingsCard {
                        Footnote("No animations found. Try “sidebar”, “tabs”, or “panels”.")
                    }
                } else {
                    SettingsSection("Animation Speeds") {
                        SettingsCard {
                            ForEach(matches) { UIAnimationSpeedRow(animation: $0) }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .animation(Motion.reduced ? nil : Look.quick, value: UIAnimation.search(query))
            Text("System Reduce Motion and Battery Saver still take priority. These settings affect Vane’s interface, not animations on websites.")
                .font(Look.footnote).foregroundStyle(Look.inkQuiet)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, Look.inset * 2)
    }
}

private struct UIAnimationSpeedRow: View {
    let animation: UIAnimation
    @AppStorage private var storedSpeed: Double

    init(animation: UIAnimation) {
        self.animation = animation
        _storedSpeed = AppStorage(wrappedValue: 1, animation.key, store: .vane)
    }

    private var speed: Double { UIAnimation.normalized(storedSpeed) }

    var body: some View {
        HStack(spacing: Look.inset * 2) {
            VStack(alignment: .leading, spacing: 4) {
                Text(animation.title).font(Look.text).foregroundStyle(Look.inkPrimary)
                Text(animation.detail).font(Look.footnote).foregroundStyle(Look.inkQuiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: Look.inset) {
                HStack {
                    Text(UIAnimation.speedLabel(speed))
                        .font(Look.footnote).monospacedDigit()
                    Spacer(minLength: Look.inset)
                    Button("Reset") { animation.reset() }
                        .controlSize(.small)
                        .disabled(speed == 1)
                        .accessibilityLabel("Reset \(animation.title) speed")
                }
                // Equal slider stops map to the existing, deliberately non-linear choices.
                Slider(value: Binding(
                    get: { UIAnimation.step(for: speed) },
                    set: { storedSpeed = UIAnimation.speed(atStep: $0) }
                ), in: 0...Double(UIAnimation.speeds.count - 1), step: 1,
                       neutralValue: UIAnimation.step(for: 1)) {
                    Text("\(animation.title) speed")
                } tick: { SliderTick($0) }
                .labelsHidden()
                .accessibilityValue(UIAnimation.speedLabel(speed))
                .help("Drag or use the arrow keys to choose an animation speed")
            }
            .frame(width: 220)
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(animation.title)
    }
}

/// The "Keep these sites loaded" list. `Prefs.keepLoaded` is not observable, so the card
/// mirrors it and writes through on every change, like the engines in `SearchPane`.
private struct KeepLoadedCard: View {
    @State private var rules = Prefs.keepLoaded
    @State private var newHost = ""
    @State private var newSubdomains = true
    /// Re-render when Settings becomes key again, so "Add Open Site" sees tabs opened meanwhile.
    @Environment(\.controlActiveState) private var activeState

    /// Sites open right now and not yet listed. Private tabs are left out: offering their
    /// hosts here would write private browsing into preferences.
    private var openHosts: [String] {
        let listed = Set(rules.map(\.host))
        let hosts = Suspension.allTabs.filter { !$0.isPrivate }
            .compactMap { $0.currentURL }.filter { $0.scheme == "http" || $0.scheme == "https" }
            .compactMap { $0.host?.lowercased() }
        return Set(hosts).subtracting(listed).sorted()
    }

    private func save(_ change: (inout [KeepLoadedRule]) -> Void) {
        Motion.animate(Look.quick) { change(&rules) }
        Prefs.keepLoaded = rules
    }

    private func add(_ host: String, subdomains: Bool) {
        save { all in
            if let index = all.firstIndex(where: { $0.host == host }) { all[index].subdomains = subdomains }
            else { all.append(KeepLoadedRule(host: host, subdomains: subdomains)) }
        }
    }

    var body: some View {
        let _ = activeState
        SettingsCard {
            SettingsRow("Keep these sites loaded", icon: "bolt.horizontal.fill", tint: .green) {
                Menu("Add Open Site") {
                    ForEach(openHosts, id: \.self) { host in
                        Button(host) { add(host, subdomains: false) }
                    }
                }
                .fixedSize().disabled(openHosts.isEmpty)
            }
            ForEach(rules, id: \.host) { rule in
                KeepLoadedRow(rule: rule) { edited in
                    save { all in
                        guard let index = all.firstIndex(of: rule) else { return }
                        if let edited { all[index] = edited } else { all.remove(at: index) }
                    }
                }
            }
            SettingsRow("Add a site") {
                TextField("", text: $newHost, prompt: Text("example.com"))
                    .settingsField().frame(width: 200)
                    .onSubmit(addTyped)
                    .accessibilityLabel("Site to keep loaded")
                Toggle("Subdomains", isOn: $newSubdomains).toggleStyle(.checkbox)
                Button("Add", action: addTyped)
                    .disabled(KeepLoadedRule.host(from: newHost) == nil)
            }
            Footnote("Vane never puts tabs on these sites to sleep for being idle, for being in "
                     + "a Space you have switched away from, for Battery Saver, or for memory "
                     + "pressure, including critical pressure. With Subdomains on, "
                     + "example.com also covers app.example.com. A rule follows the page a tab is "
                     + "on now, and stops applying when the tab leaves the site.")
            Footnote("The list applies to every profile and window. It only keeps pages that are "
                     + "already loaded; Vane never opens these sites at launch or sends requests "
                     + "to keep them alive. Loaded pages use memory and battery, and macOS can "
                     + "still end a page when the Mac sleeps or runs out of memory.")
        }
    }

    private func addTyped() {
        guard let host = KeepLoadedRule.host(from: newHost) else { return }
        add(host, subdomains: newSubdomains || newHost.trimmingCharacters(in: .whitespaces).hasPrefix(".")
                || newHost.trimmingCharacters(in: .whitespaces).hasPrefix("*."))
        newHost = ""; newSubdomains = true
    }
}

/// One rule: its host, the subdomain switch, and a remove button. `change(nil)` removes it.
/// ponytail: no in-place host editing; remove and re-add covers a typo.
private struct KeepLoadedRow: View {
    let rule: KeepLoadedRule
    let change: (KeepLoadedRule?) -> Void

    var body: some View {
        HStack(spacing: Look.inset) {
            Text(rule.host).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Subdomains", isOn: Binding(
                get: { rule.subdomains },
                set: { change(KeepLoadedRule(host: rule.host, subdomains: $0)) }
            )).toggleStyle(.checkbox)
            Button { change(nil) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Stop keeping \(rule.host) loaded")
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: Look.settingsRow)
    }
}

private struct AdvancedPane: View {
    @ObservedObject var selection: SettingsSelection
    @ObservedObject private var batterySaver = BatterySaver.shared
    @AppStorage("userAgent") private var userAgent = ""
    @AppStorage("inspector") private var inspector = true
    @AppStorage("homepage") private var homepage = ""
    @AppStorage(WindowTitle.preferenceKey) private var pageTitlesInWindows = true
    @AppStorage(PictureInPicture.prefKey) private var autoPiP = true
    @State private var restore = Prefs.restoreSession
    @State private var afterCrash = Prefs.afterCrash
    @State private var toastSeconds = Prefs.toastSeconds
    @State private var stackSplits = Prefs.stackSplits
    @State private var predictive = Prefs.predictiveLoading

    var body: some View {
        Pane(spacing: Look.inset / 2) {
            SettingsDisclosure("Interface", summary: "Command bar and animation speeds",
                               icon: "waveform.path", tint: .blue) {
                SettingsCard {
                    // Its own page: any row added to General pushes it past the minimum window.
                    SettingsRow("Command Bar", icon: "magnifyingglass", tint: .blue) {
                        Button("Command Bar Settings…") { selection.id = "commandBar" }
                    }
                    SettingsRow("UI Animations", icon: "waveform.path", tint: .blue) {
                        Button("Animation Settings…") { selection.id = "animations" }
                    }
                    Footnote("Adjust animation speeds for the sidebar, tabs, panels, and more.")
                }
            }
            SettingsDisclosure("Performance", summary: "Battery Saver, sites kept loaded, and diagnostics",
                               icon: "battery.100percent", tint: .green) {
                SettingsCard {
                    SettingsRow("Battery Saver", icon: "battery.100percent", tint: .green) {
                        Picker("Battery Saver", selection: Binding(
                            get: { batterySaver.mode }, set: { batterySaver.setMode($0) }
                        )) {
                            ForEach(BatterySaver.Mode.allCases, id: \.self) {
                                Text($0.title).tag($0)
                            }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                    }
                    SettingsRow("Status") {
                        Label(batterySaver.isActive ? "Active" : "Inactive",
                              systemImage: batterySaver.isActive ? "bolt.fill" : "bolt")
                            .foregroundStyle(batterySaver.isActive ? Color.green : Color.secondary)
                    }
                    Footnote("Automatic turns on below 20% battery while unplugged. Always On keeps it active on any power source; Off disables it.")
                    Footnote("While active, eligible idle tabs sleep after five minutes, hover link previews pause, and sidebar motion is reduced. Active pages, pinned tabs, media, private tabs, and unfinished forms stay protected. Sleeping tabs reload when you return.")
                }
                SettingsCard {
                    SettingsRow("Predictive loading (Experimental)", icon: "bolt.horizontal", tint: .green) {
                        Toggle("Predictive loading", isOn: $predictive).labelsHidden()
                            .onChange(of: predictive) { Prefs.predictiveLoading = predictive }
                    }
                    Footnote("Learns which tabs and Spaces you keep going back to and keeps them loaded, wakes a sleeping tab when you rest the pointer on it, and opens a secure connection to a link you hover or a site you pick in the command bar before you click. Pages themselves never load early. Uses more memory; pauses with Battery Saver or when memory runs low. Private windows are never learned from, and what it learns stays in memory on this Mac.")
                }
                KeepLoadedCard()
                SettingsSection("Diagnostics") { PerformanceSettingsCard() }
            }
            SettingsDisclosure("Windows and Tabs", summary: "Startup, homepage, and Split View",
                               icon: "macwindow", tint: .green) {
                SettingsCard {
                    SettingsRow("Show page titles in window titles", icon: "macwindow", tint: .green) {
                        Toggle("Show page titles in window titles", isOn: $pageTitlesInWindows).labelsHidden()
                    }
                    Footnote("Helps password managers, window switchers, and accessibility tools identify the active page. Private windows always use a generic title.")
                    SettingsRow("Reopen windows and tabs on launch", icon: "arrow.counterclockwise", tint: .green) {
                        Toggle("Reopen windows and tabs on launch", isOn: $restore).labelsHidden()
                            .onChange(of: restore) { Prefs.restoreSession = restore }
                    }
                    SettingsRow("If Vane didn’t quit cleanly", icon: "arrow.clockwise", tint: .green) {
                        Picker("After an unclean exit", selection: $afterCrash) {
                            ForEach(Prefs.afterCrashChoices, id: \.key) { Text($0.name).tag($0.key) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: afterCrash) { Prefs.afterCrash = afterCrash }
                    }
                    SettingsRow("Homepage", icon: "house.fill", tint: .green) {
                        TextField("Homepage", text: $homepage, prompt: Text(Prefs.homepage.absoluteString))
                            .onSubmit {
                                if let url = Search.url(for: homepage) { homepage = url.absoluteString }
                            }
                            .settingsField().frame(width: 280)
                    }
                    SettingsRow("Open new Split Views", icon: "rectangle.split.2x1", tint: .green) {
                        Picker("Open new Split Views", selection: $stackSplits) {
                            Text("Side by side").tag(false)
                            Text("Stacked").tag(true)
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: stackSplits) { Prefs.stackSplits = stackSplits }
                    }
                }
            }

            SettingsDisclosure("Media and Notifications", summary: "Picture in Picture and notification timing",
                               icon: "pip", tint: .purple) {
                SettingsCard {
                    SettingsRow("Automatically enter Picture in Picture", icon: "pip", tint: .purple) {
                        Toggle("Automatically enter Picture in Picture", isOn: $autoPiP).labelsHidden()
                    }
                    Footnote("Keep a playing video in view when switching tabs. Return to its tab to put it back in the page.")
                    SettingsRow("Show notifications for", icon: "bell.fill", tint: .purple) {
                        Picker("Show notifications for", selection: $toastSeconds) {
                            ForEach(Prefs.toastChoices, id: \.seconds) { Text($0.name).tag($0.seconds) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: toastSeconds) { Prefs.toastSeconds = toastSeconds }
                    }
                }
            }

            SettingsDisclosure("Developer", summary: "Browser identity, Web Inspector, and extensions",
                               icon: "chevron.left.forwardslash.chevron.right", tint: .blue) {
                SettingsCard {
                    SettingsRow("User agent", icon: "globe", tint: .blue) {
                        Picker("User agent", selection: Binding(
                            get: { BrowserIdentity.resolve(userAgent) },
                            set: { userAgent = $0 == safariUA ? "" : $0 })) {
                            ForEach(Settings.userAgents, id: \.value) { Text($0.name).tag($0.value) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: userAgent) { Settings.apply(); rebuild() }
                    }
                    SettingsRow("Allow Web Inspector", icon: "chevron.left.forwardslash.chevron.right", tint: .blue) {
                        Toggle("", isOn: $inspector).labelsHidden()
                            .onChange(of: inspector) { Settings.apply(); rebuild() }
                    }
                    SettingsRow("Extensions", icon: "puzzlepiece.extension.fill", tint: .blue) {
                        Button("Manage Extensions…") {
                            VanePages.open(.extensions, profileID: ProfileManager.shared.active.id)
                        }
                        Button("Install from Chrome Web Store…") { ExtensionHost.shared.chooseStoreInstall(); rebuild() }
                        Button("Install Extension…") {
                            ExtensionHost.shared.chooseAndInstall(); rebuild()
                        }
                    }
                    Footnote(Inspector.available
                             ? "Sites that sniff the browser see the user agent instead. Reload the "
                             + "page to apply it."
                             : "Sites that sniff the browser see the user agent instead. Reload the "
                             + "page to apply it. The in-app inspector is unavailable on this "
                             + "macOS — right-click → Inspect Element still works.")
                }
            }

            SettingsDisclosure("Backup and Restore", summary: "Export your library and recover saved data",
                               icon: "externaldrive.fill", tint: .green) {
                BackupSettings(controller: .shared)
            }

            SettingsDisclosure("Reset Vane", summary: "Erase all browsing data and settings",
                               icon: "trash.fill", tint: .red) {
                SettingsCard {
                    SettingsRow("Start over", icon: "trash.fill", tint: .red) {
                        Button("Erase Everything…") { EraseEverything.ask() }
                    }
                    Footnote("Erase all profiles, Spaces, passwords, browsing data, extensions, and settings. Vane asks you to type a confirmation before starting over.")
                }
            }

        }
    }
}

// MARK: - Privacy and Security

/// Arc's "Privacy and Security" row opens Chromium's privacy page. Vane has no Chromium, so
/// this is the pane that row means: what is switched on to protect you, what has been
/// answered on your behalf per site, and the one button that takes it all back.
struct PrivacyPane: View {
    @ObservedObject var selection: SettingsSelection
    @AppStorage("httpsOnly") private var httpsOnly = true
    @State private var blocking = true
    @AppStorage(FolderUnlockMethod.key, store: UserDefaults.vane) private var folderUnlockMethod = FolderUnlockMethod.touchID
    @ObservedObject private var manager = ProfileManager.shared
    /// Read once per appearance: they come out of UserDefaults, not out of a publisher.
    @State private var grants: [SitePermissions.Grant] = []
    @State private var httpExceptions: [String] = []
    @State private var hidGrants: [(scope: SitePermissions.Scope, grant: WebHID.Grant)] = []
    @State private var serialGrants: [(scope: SitePermissions.Scope, grant: WebSerial.Grant)] = []
    @State private var deviceGrants: [DeviceAccess.Listed] = []
    @State private var clearing: Profile?
    @State private var managingData: Profile?

    private var profile: Profile {
        manager.profiles.first { $0.id == selection.profileID } ?? manager.active
    }

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("HTTPS-Only Mode", icon: "lock.shield.fill", tint: .green) {
                    Toggle("", isOn: $httpsOnly).labelsHidden().onChange(of: httpsOnly) { rebuild() }
                }
                SettingsRow("Block ads and trackers", icon: "hand.raised.fill", tint: .green) {
                    Toggle("", isOn: $blocking).labelsHidden()
                        .onChange(of: blocking) { Blocker.setEnabled(blocking, for: profile.id); rebuild() }
                }
                Footnote("Ads and trackers are blocked on device.")
            }

            BlockerSettingsSection(profileID: profile.id)

            SettingsSection("Locked Folders") {
                SettingsCard {
                    SettingsRow("Unlock folders using", icon: "lock.fill", tint: .indigo) {
                        Picker("Folder unlock method", selection: $folderUnlockMethod) {
                            Text("Touch ID").tag(FolderUnlockMethod.touchID)
                            Text("System").tag(FolderUnlockMethod.system)
                        }.labelsHidden().fixedSize()
                    }
                    Footnote("Applies to every profile. Macs without Touch ID use system authentication automatically.")
                }
            }

            SettingsSection("Site Permissions") {
                SettingsCard {
                    if grants.isEmpty && hidGrants.isEmpty && serialGrants.isEmpty && httpExceptions.isEmpty {
                        Footnote("No camera, microphone, location, notification, serial port or HID device decisions are saved, and no "
                                 + "site has been allowed to load without encryption.")
                    }
                    ForEach(grants) { grant in
                        SettingsRow(grant.scope.origin) {
                            Text("\(grant.what): \(grant.allowed ? "Allowed" : "Blocked")")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                SitePermissions.reset(scope: grant.scope)
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(grant.what.lowercased()) for \(grant.scope.origin)")
                        }
                    }
                    ForEach(serialGrants, id: \.grant.id) { entry in
                        SettingsRow(entry.scope.origin) {
                            Text("Serial port: \(entry.grant.name)")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                WebSerial.forget(scope: entry.scope, id: entry.grant.id)
                                SiteChanges.shared.bump()
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(entry.grant.name) for \(entry.scope.origin)")
                        }
                    }
                    ForEach(hidGrants, id: \.grant.id) { entry in
                        SettingsRow(entry.scope.origin) {
                            Text("HID device: \(entry.grant.name)")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                WebHID.forget(scope: entry.scope, id: entry.grant.id)
                                SiteChanges.shared.bump()
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(entry.grant.name) for \(entry.scope.origin)")
                        }
                    }
                    ForEach(deviceGrants) { entry in
                        SettingsRow(entry.origin) {
                            Text(entry.text)
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                entry.forget()
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(entry.name) for \(entry.origin)")
                        }
                    }
                    ForEach(httpExceptions, id: \.self) { host in
                        SettingsRow(host) {
                            Text("Allowed without encryption")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                HTTPSOnly.forget(host: host, profileID: profile.id)
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Stop allowing \(host) without encryption")
                        }
                    }
                    SettingsRow("Site permissions", icon: "checkmark.shield.fill", tint: .green) {
                        Button("Reset Permissions…") {
                            if confirm("Forget camera, microphone, location, notification, serial port, HID, USB and Bluetooth device permissions for every site in this profile?",
                                       "Reset") {
                                SitePermissions.resetAll(profileID: profile.id)
                                DeviceAccess.forgetAll(profileID: profile.id)
                                SiteChanges.shared.bump()
                                reload()
                            }
                        }
                        .disabled(grants.isEmpty && hidGrants.isEmpty && serialGrants.isEmpty && deviceGrants.isEmpty)
                    }
                    SettingsRow("Website Boosts", icon: "paintbrush.fill", tint: .purple) {
                        Button("Reset Boosts…") {
                            if confirm("Reset every website Boost in this profile?", "Reset",
                                       "Fonts, colors, hidden elements, and custom code will be removed. Reload pages to remove script effects.") {
                                SiteBoosts.forget(profile: profile.id)
                                reload()
                            }
                        }
                    }
                    SettingsRow("Certificates you trusted anyway", icon: "checkmark.seal.fill", tint: .red) {
                        Button("Forget Exceptions…") {
                            if confirm("Forget certificate exceptions for “\(profile.name)”?",
                                       "Forget",
                                       "Those sites will ask again the next time you visit them.") {
                                CertificateTrust.forget(profile: profile.id)
                            }
                        }
                    }
                }
            }

            SettingsSection("Your Data") {
                SettingsCard(divided: false) {
                    VStack(spacing: 0) {
                        DataRow(icon: "externaldrive.fill", tint: .blue, title: "Website Data") {
                            managingData = profile
                        }
                        DataRow(icon: "trash.fill", tint: .red, title: "Clear Browsing Data") {
                            clearing = profile
                        }
                        DataRow(icon: "key.fill", tint: .green, title: "Passwords") {
                            selection.id = "passwords"
                        }
                    }
                    .padding(.vertical, Look.inset / 2)
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: profile.id) { reload() }
        // vane://settings/clearBrowserData and …/siteData arrive with their dialog asked for.
        .onReceive(selection.$privacyRequest) { request in
            guard let request else { return }
            switch request {
            case .clearData: clearing = profile
            case .websiteData: managingData = profile
            }
            DispatchQueue.main.async { selection.privacyRequest = nil }
        }
        .sheet(item: $clearing) { captured in
            ClearDataSheet(profileID: captured.id, profileName: captured.name)
        }
        .sheet(item: $managingData) { captured in
            WebsiteDataSheet(profileID: captured.id, profileName: captured.name)
        }
    }

    private func reload() {
        blocking = Blocker.enabled(for: profile.id)
        grants = SitePermissions.all(profileID: profile.id)
        httpExceptions = HTTPSOnly.exceptions(profileID: profile.id)
        hidGrants = WebHID.all(profileID: profile.id)
        serialGrants = WebSerial.all(profileID: profile.id)
        deviceGrants = DeviceAccess.listed(profileID: profile.id)
    }
}

/// The same NSAlert shape the menus use, so a destructive settings button asks the same way.
/// Internal: ShortcutsPane's Reset All asks with it too.
@MainActor func confirm(_ message: String, _ verb: String, _ detail: String = "") -> Bool {
    let a = NSAlert()
    a.messageText = message
    a.informativeText = detail
    a.addButton(withTitle: verb)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}
