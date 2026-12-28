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

    /// Vane quits by itself for an update, so what was open comes back once whatever the
    /// setting above says, as in Chrome. The quit writes it, the next launch takes it.
    package static var restoresAfterUpdate: Bool {
        get { UserDefaults.vane.bool(forKey: "restoresAfterUpdate") }
        set {
            if newValue { UserDefaults.vane.set(true, forKey: "restoresAfterUpdate") }
            else { UserDefaults.vane.removeObject(forKey: "restoresAfterUpdate") }
        }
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
    package static var openLinksInLittleArc: Bool {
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
    /// Made once by VaneSettings and reused; read here for `holds`, `isKey` and `onClose`.
    package static var window: NSWindow?
    package static let presentationRequest = Notification.Name("VaneSettingsPresentation")

    /// Made and shown by VaneSettings (`SettingsHooks.showSettings`).
    package static func show() { SettingsHooks.showSettings(nil) }

    /// Open straight at one pane — Help ▸ Keyboard Shortcuts, and anything else that means
    /// "the setting you are after is over there".
    /// Passwords, Privacy and Search live in a vane://settings tab — see VanePages.swift.
    package static func show(tab: String) {
        SettingsHooks.showSettings(tab)
    }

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
    package let title: String
    package let icon: String
    /// Detail pages stay under their parent tab instead of crowding the toolbar.
    package var parent: String? = nil
    package let pane: (SettingsSelection) -> AnyView

    package init(id: String, title: String, icon: String, parent: String? = nil,
                 pane: @escaping (SettingsSelection) -> AnyView) {
        self.id = id; self.title = title; self.icon = icon; self.parent = parent; self.pane = pane
    }

    package var toolbarID: String { parent ?? id }
    package static var toolbarTabs: [SettingsTab] { all.filter { $0.parent == nil } }

    /// Filled by VaneSettings' `SettingsHooks.install()`.
    package static var all: [SettingsTab] = []
    /// Stands in while `all` is empty (VaneSettings not installed), so nothing indexes an empty list.
    package static let placeholder = SettingsTab(id: "general", title: "Settings", icon: "gearshape",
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
    @Published package var editingPalette: ColorScheme?
    @Published package var profileID: UUID?
    /// A dialog Privacy and Security opens on arrival (vane://settings/clearBrowserData).
    package enum PrivacyRequest: Sendable { case clearData, websiteData }
    @Published package var privacyRequest: PrivacyRequest?
    /// The half-filled add rows, by form: a pane is built anew when it comes back, and what was
    /// typed there comes back with it. Never a password or a key. Not published: only a pane's
    /// first body reads it.
    package var drafts: [String: [String]] = [:]
    package weak var toolbar: NSToolbar?
    package init() {}
}

package struct SettingsToggleStyle: ToggleStyle {
    package init() {}
    package func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).controlSize(.small)
    }
}

// MARK: - Card and row
//
// The shapes every pane is built from (`SettingsCard`, `SettingsRow`, `Footnote`, …) live in
// the VaneSettingsKit module, which every module with a settings pane imports.

/// The same NSAlert shape the menus use, so a destructive settings button asks the same way.
/// Package: the Library and Settings panes (VaneSettings) ask with it too.
@MainActor package func confirm(_ message: String, _ verb: String, _ detail: String = "") -> Bool {
    let a = NSAlert()
    a.messageText = message
    a.informativeText = detail
    a.addButton(withTitle: verb)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}
