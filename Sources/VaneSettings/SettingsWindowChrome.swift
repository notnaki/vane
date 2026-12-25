import AppKit
import SwiftUI
import vane
import VaneSettingsKit

/// The settings window's chrome: the one NSWindow, its preference-style toolbar and the
/// view that shows the selected pane. `SettingsWindow` in vane keeps the window reference
/// the panes ask about (`holds`, `isKey`, `onClose`) and opens it through
/// `SettingsHooks.showSettings`.
@MainActor enum SettingsWindowChrome {
    /// The selected tab, shared by the toolbar (AppKit) and the panes (SwiftUI).
    private static let selection = SettingsSelection()
    private static let tabs = SettingsToolbar(selection)
    private static var window: NSWindow? {
        get { SettingsWindow.window }
        set { SettingsWindow.window = newValue }
    }

    /// Open straight at one pane — Help ▸ Keyboard Shortcuts, and anything else that means
    /// "the setting you are after is over there".
    /// Passwords, Privacy and Search live in a vane://settings tab — see VanePages.swift.
    static func show(tab: String?) {
        if let tab {
            // Select before installing or revealing the hosting view. Keep old Icon links
            // pointed at the picker in its new home.
            selection.id = tab == "icon" ? "appearance" : tab
        }
        show()
    }

    private static func show() {
        if let w = window {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            NotificationCenter.default.post(name: SettingsWindow.presentationRequest, object: selection.id)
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
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier(SettingsTab.all.first { $0.id == selection.id }?.toolbarID ?? selection.id)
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
        NotificationCenter.default.post(name: SettingsWindow.presentationRequest, object: selection.id)
    }

    /// The title bar names the pane you are looking at, the way Arc's and System Settings'
    /// do — the tab bar is icons, so the title is where the full word lives.
    static func retitle(_ title: String) { window?.title = title }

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
    @Environment(\.colorScheme) private var scheme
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
        .accentColor(BrowserThemes.shared[scheme == .dark].accentColor.map { SpaceChromeTheme(primary: $0).accent })
        .toggleStyle(SettingsToggleStyle())
        .controlSize(.regular)
        .onAppear { SettingsWindowChrome.retitle(current.title) }
        .onChange(of: selection.id) { SettingsWindowChrome.retitle(current.title) }
        .vaneMotionPolicy()
    }

    private var pane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let parent = current.parent,
               let tab = SettingsTab.all.first(where: { $0.id == parent }) {
                Button { selection.id = parent } label: {
                    Label("Back to \(tab.title)", systemImage: "chevron.left")
                }
                .buttonStyle(PageHoverStyle())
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
