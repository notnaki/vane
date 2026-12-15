import AppKit
import SwiftUI

/// Preferences that are not owned by the thing they configure. Everything else already has
/// a home (`Settings` in Develop.swift, `Blocker.enabled(for:)`, `Search.current`) and is read
/// straight from there.
@MainActor package enum Prefs {
    package static var folderUnlockMethod: FolderUnlockMethod {
        get { FolderUnlockMethod(rawValue: UserDefaults.vane.string(forKey: FolderUnlockMethod.key) ?? "") ?? .touchID }
        set { UserDefaults.vane.set(newValue.rawValue, forKey: FolderUnlockMethod.key) }
    }

    /// Empty means "whatever the current search engine's front page is", so switching
    /// engines moves the homepage with it until the user pins one down.
    package static var homepage: URL {
        let stored = UserDefaults.vane.string(forKey: "homepage") ?? ""
        return Search.url(for: stored) ?? Search.current.home ?? Search.defaultEngine.home!
    }

    /// The background half of the updater. Off stops the polling; Vane ▸ Check for Updates…
    /// still works, because asking on purpose is not the thing anyone turned off.
    package static var checkForUpdates: Bool {
        UserDefaults.vane.object(forKey: "checkForUpdates") as? Bool ?? true
    }

    /// Off is a real preference (a fresh window every launch), so it persists; on is the
    /// behaviour main.swift already had.
    package static var restoreSession: Bool {
        get { UserDefaults.vane.object(forKey: "restoreSession") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "restoreSession") }
    }

    /// Settings › Advanced: what a launch after an unclean exit does. "continue" reopens the
    /// saved windows without asking, loading fresh pages when shown; "fresh" opens
    /// one empty window; "ask" is the old alert, for whoever wants to be asked.
    package static let afterCrashChoices: [(name: String, key: String)] = [
        ("Continue where I left off", "continue"), ("Start fresh", "fresh"), ("Ask me", "ask"),
    ]
    package static var afterCrash: String {
        get { UserDefaults.vane.string(forKey: "afterCrash") ?? "continue" }
        set { UserDefaults.vane.set(newValue, forKey: "afterCrash") }
    }

    /// Settings › Advanced: which way a new split opens. Side by side is Arc's answer and the
    /// default, so the key is only ever written by someone asking for stacked — and it is
    /// stored as the Bool `Split.vertical` already asks, rather than a second spelling of it.
    package static var stackSplits: Bool {
        get { UserDefaults.vane.bool(forKey: "stackSplits") }
        set { UserDefaults.vane.set(newValue, forKey: "stackSplits") }
    }

    /// Settings › Advanced: how long an ordinary toast stands before it goes on its own.
    /// `Look.toastDuration` is the default and stays the number the look is drawn around;
    /// this is only the clock. The hover hold and the × are unaffected — a toast the pointer
    /// is on never ages out however short this is, and any toast can be closed outright.
    package static var toastSeconds: Double {
        get { UserDefaults.vane.object(forKey: "toastSeconds") as? Double ?? Look.toastDuration }
        set { UserDefaults.vane.set(newValue, forKey: "toastSeconds") }
    }

    /// What the setting offers. ponytail: a fixed list like `archiveChoices`, not a seconds
    /// field — "4.5 s" is not a thing anyone wants from a toast, and a free field needs
    /// parsing, clamping and a unit to say the same five things.
    package static let toastChoices: [(name: String, seconds: Double)] = [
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

package enum FolderUnlockMethod: String, CaseIterable {
    case touchID, system
    package static let key = "folderUnlockMethod"
}

/// The two answers the Links pane's "Open links from other apps in" offers.
package enum LinkTarget {
    package static let key = "externalLinks"
    package static let littleArc = "little"
    package static let currentSpace = "space"
}

/// The settings window. ponytail: one NSWindow we own, made once and reused — the app has
/// no AppDelegate and no `Settings` scene to hang a SwiftUI settings scene off, and the
/// frame autosave gives "remembers where it was" for free.
@MainActor package enum SettingsWindow {
    private static var window: NSWindow?
    package static let presentationRequest = Notification.Name("VaneSettingsPresentation")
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
        w.title = SettingsTab.all.first?.title ?? SettingsTab.placeholder.title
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
        // Select before installing or revealing the hosting view. Keep old Icon links
        // pointed at the picker in its new home.
        selection.id = tab == "icon" ? "appearance" : tab
        show()
    }

    /// The title bar names the pane you are looking at, the way Arc's and System Settings'
    /// do — the tab bar is icons, so the title is where the full word lives.
    static func retitle(_ title: String) { window?.title = title }

    /// Whether a key event landed in this window. `ShortcutsPane`'s recorder asks: its event
    /// monitor is app-wide, so a keystroke anywhere else is not the shortcut being typed —
    /// see `ShortcutsPane.reach`. False once the window is closed, which is the case that
    /// left the recorder eating every key in the browser.
    package static func holds(_ candidate: NSWindow?) -> Bool {
        guard let candidate, let window else { return false }
        return candidate === window && window.isVisible
    }

    /// Settings is open and in front, so a pane may start an unlock on its own.
    package static var isKey: Bool { window.map { $0.isVisible && $0.isKeyWindow } ?? false }

    /// Told when this window closes; the token unregisters it again. Recorders and password
    /// drafts must let go of their temporary state as soon as Settings closes. The pane's
    /// `.onDisappear` never fires because its hosting view is kept for the next opening.
    package static func onClose(_ then: @escaping @MainActor () -> Void) -> Any? {
        guard let window else { return nil }
        return NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated(then) }
    }
}

// MARK: - Tabs

/// One tab: icon, title (which is also the window title) and its pane. A list of values
/// rather than an enum plus two switches, so adding a tab is one line.
@MainActor package struct SettingsTab: Identifiable {
    package let id: String
    let title: String
    let icon: String
    /// Detail pages stay under their parent tab instead of crowding the toolbar.
    var parent: String? = nil
    let pane: (SettingsSelection) -> AnyView

    package init(id: String, title: String, icon: String, parent: String? = nil,
                 pane: @escaping (SettingsSelection) -> AnyView) {
        self.id = id; self.title = title; self.icon = icon; self.parent = parent; self.pane = pane
    }

    var toolbarID: String { parent ?? id }
    static var toolbarTabs: [SettingsTab] { all.filter { $0.parent == nil } }

    /// Filled by VaneSettings' `SettingsHooks.install()`.
    package static var all: [SettingsTab] = []
    /// Stands in while `all` is empty (VaneSettings not installed), so nothing indexes an empty list.
    static let placeholder = SettingsTab(id: "general", title: "Settings", icon: "gearshape",
                                         pane: { _ in AnyView(EmptyView()) })
}

/// Which tab is showing. An object rather than SwiftUI state because two worlds write it:
/// the toolbar's action, and a pane sending the user elsewhere ("Privacy and Security" →
/// Advanced). Whichever writes, the toolbar's own highlight follows.
@MainActor package final class SettingsSelection: ObservableObject {
    @Published package var id = SettingsTab.all.first?.id ?? "general" {
        didSet {
            let tab = SettingsTab.all.first { $0.id == id } ?? SettingsTab.all.first ?? .placeholder
            toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tab.toolbarID)
        }
    }
    @Published package var profileID: UUID?
    /// A dialog Privacy and Security opens on arrival (vane://settings/clearBrowserData).
    package enum PrivacyRequest: Sendable { case clearData, websiteData }
    @Published package var privacyRequest: PrivacyRequest?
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
        SettingsTab.all.first { $0.id == selection.id } ?? SettingsTab.all.first ?? .placeholder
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
package struct SettingsCard<Content: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    var divided = true
    @ViewBuilder var content: Content

    package init(divided: Bool = true, @ViewBuilder content: () -> Content) {
        self.divided = divided
        self.content = content()
    }

    package var body: some View {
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
package struct SettingsIcon: View {
    let symbol: String
    let tint: Color

    package init(symbol: String, tint: Color) {
        self.symbol = symbol
        self.tint = tint
    }

    package var body: some View {
        Image(systemName: symbol).font(Look.glyph)
            .foregroundStyle(.white)
            .frame(width: Look.iconTile, height: Look.iconTile)
            .background(tint, in: .rect(cornerRadius: Look.iconTileRadius))
            .accessibilityHidden(true)
    }
}

/// A title on the left, one control on the right.
package struct SettingsRow<Trailing: View>: View {
    let title: String
    let icon: String?
    let tint: Color
    @ViewBuilder var trailing: Trailing

    package init(_ title: String, icon: String? = nil, tint: Color = .blue,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.trailing = trailing()
    }

    package var body: some View {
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
package struct Footnote: View {
    let text: String
    package init(_ text: String) { self.text = text }
    package var body: some View {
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
package struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    package init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    package var body: some View {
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
package struct SettingsDisclosure<Content: View>: View {
    let title: String
    let summary: String
    let icon: String
    let tint: Color
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    package init(_ title: String, summary: String, icon: String, tint: Color,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.summary = summary
        self.icon = icon
        self.tint = tint
        self.content = content()
    }

    package var body: some View {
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

/// One search treatment throughout Settings, including focus and clear behavior.
package struct SettingsSearchField: View {
    let placeholder: String
    @Binding var text: String
    var label: String
    var hint: String
    var focus: FocusState<Bool>.Binding?
    @FocusState private var focused: Bool
    @Environment(\.spaceChromeTheme) private var chromeTheme

    package init(_ placeholder: String, text: Binding<String>, label: String? = nil,
         hint: String = "", focus: FocusState<Bool>.Binding? = nil) {
        self.placeholder = placeholder
        _text = text
        self.label = label ?? placeholder
        self.hint = hint
        self.focus = focus
    }

    package var body: some View {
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

/// The same NSAlert shape the menus use, so a destructive settings button asks the same way.
/// Package: the Library and Settings panes (VaneSettings) ask with it too.
/// Internal: ShortcutsPane's Reset All asks with it too.
@MainActor package func confirm(_ message: String, _ verb: String, _ detail: String = "") -> Bool {
    let a = NSAlert()
    a.messageText = message
    a.informativeText = detail
    a.addButton(withTitle: verb)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}
