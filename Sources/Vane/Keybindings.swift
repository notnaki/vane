import AppKit
import SwiftUI
import WebKit

// MARK: - Keybinding

/// One key plus its modifiers. The empty key is "unassigned" and displays as `---`.
///
/// Everything here is a pure value: no window server, no defaults, so `selfcheck --pure`
/// can prove the formatting and the round-trips on a headless box.
package struct Keybinding: Codable, Hashable, Sendable {

    /// ponytail: our own flag set rather than `NSEvent.ModifierFlags`, purely because that
    /// one is not Codable and this has to survive in UserDefaults.
    package struct Mods: OptionSet, Codable, Hashable, Sendable {
        package let rawValue: Int
        package init(rawValue: Int) { self.rawValue = rawValue }
        package static let control = Mods(rawValue: 1 << 0)
        package static let option  = Mods(rawValue: 1 << 1)
        package static let shift   = Mods(rawValue: 1 << 2)
        package static let command = Mods(rawValue: 1 << 3)
    }

    /// Always canonical: lowercased, one character (or one function-key scalar). Empty
    /// means unassigned.
    private(set) var key: String
    package private(set) var mods: Mods

    package static let unassigned = Keybinding("", [])

    /// The only initialiser, so every binding — a default, a decoded one, a recorded one —
    /// goes through the same canonicalisation and can therefore be compared with `==`.
    package init(_ key: String, _ mods: Mods = []) {
        var key = key, mods = mods
        // Backtab is just shift-tab spelled as a control character (AppKit's
        // NSBackTabCharacter). Store one spelling so a recorded ⌃⇧⇥ equals the default.
        if key == "\u{19}" {
            key = "\t"
            mods.insert(.shift)
        }
        // A shifted punctuation glyph already says "shift" — "+" *is* shift-"=" — and
        // `charactersIgnoringModifiers` hands us the shifted glyph. Storing the flag as
        // well would make a recorded ⌘+ differ from the ⌘+ the menu uses today.
        // ponytail ceiling: US-ish layouts. On a layout where "+" needs no shift this
        // drops a modifier the user really pressed; the fix is a keyCode-based binding,
        // which is a lot of table for a case nobody has hit yet.
        if key.count == 1, let s = key.unicodeScalars.first,
           (0x21...0x7E).contains(s.value), !CharacterSet.alphanumerics.contains(s) {
            mods.remove(.shift)
        }
        self.key = key.lowercased()
        self.mods = mods
    }

    /// From a key-down event, so a recorder view can capture one. Nil for events that
    /// carry no character at all (modifier presses, dead keys).
    /// `plain` reads the letter on the key instead of the layout's ⌘ letter.
    package init?(event: NSEvent, plain: Bool = false) {
        guard let chars = plain ? event.charactersIgnoringModifiers : event.chordCharacters,
              !chars.isEmpty else { return nil }
        var mods: Mods = []
        let flags = event.modifierFlags
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option)  { mods.insert(.option) }
        if flags.contains(.shift)   { mods.insert(.shift) }
        if flags.contains(.command) { mods.insert(.command) }
        self.init(chars, mods)
    }

    /// The character a chord is, given what `charactersIgnoringModifiers` says (`plain`) and
    /// what the layout makes of the same key under other modifiers (`apply`).
    ///
    /// Many layouts have a second map for ⌘: Latin letters on Russian, Greek, Hebrew or
    /// Arabic, QWERTY on "Dvorak – QWERTY ⌘". AppKit's menus and every other app go by that
    /// one. A layout without its own keeps `plain`, since German and others drop ⇧ under ⌘.
    static func chord(plain: String, flags: NSEvent.ModifierFlags,
                      apply: (NSEvent.ModifierFlags) -> String?) -> String {
        let shift = flags.intersection(.shift)
        // ⌃ and ⌥ chords borrow ⌘'s letters only where the key has no Latin one.
        guard flags.contains(.command) || !flags.isDisjoint(with: [.control, .option]) && !plain.allSatisfy(\.isASCII),
              // An event made by hand holds characters its key code does not.
              apply(shift)?.lowercased() == plain.lowercased(),
              let bare = apply([]), let mapped = apply(.command), mapped != bare,
              let chars = apply(shift.union(.command)), !chars.isEmpty else { return plain }
        return chars
    }

    package var isAssigned: Bool { !key.isEmpty }

    // MARK: Display

    /// Conventional macOS order: ⌃⌥⇧⌘ then the key. `---` when unassigned.
    package var display: String {
        guard isAssigned else { return "---" }
        var out = ""
        if mods.contains(.control) { out += "⌃" }
        if mods.contains(.option)  { out += "⌥" }
        if mods.contains(.shift)   { out += "⇧" }
        if mods.contains(.command) { out += "⌘" }
        return out + Self.label(key)
    }

    /// How a key prints on its own. Everything not in the table is just uppercased, which
    /// is what letters and digits want.
    static func label(_ key: String) -> String {
        guard let s = key.unicodeScalars.first, key.unicodeScalars.count == 1 else {
            return key.uppercased()
        }
        switch s.value {
        case 0x09, 0x19: return "⇥"                       // tab / backtab
        case 0x08, 0x7F: return "⌫"                       // backspace / delete
        case 0x1B:       return "⎋"
        case 0x0D:       return "⏎"
        case 0x03:       return "⌤"                       // numeric-keypad enter
        case 0x20:       return "␣"
        case 0xF700:     return "↑"
        case 0xF701:     return "↓"
        case 0xF702:     return "←"
        case 0xF703:     return "→"
        case 0xF728:     return "⌦"                       // forward delete
        case 0xF729:     return "↖"                       // home
        case 0xF72B:     return "↘"                       // end
        case 0xF72C:     return "⇞"
        case 0xF72D:     return "⇟"
        case 0xF704...0xF726: return "F\(s.value - 0xF704 + 1)"
        default:         return key.uppercased()
        }
    }

    // MARK: Conversions

    /// What `NSMenuItem.keyEquivalent` wants. Shift-tab goes back to being backtab, which
    /// is the spelling AppKit matches on.
    package var menuKeyEquivalent: String {
        key == "\t" && mods.contains(.shift) ? "\u{19}" : key
    }

    package var menuModifierMask: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if mods.contains(.control) { f.insert(.control) }
        if mods.contains(.option)  { f.insert(.option) }
        if mods.contains(.shift)   { f.insert(.shift) }
        if mods.contains(.command) { f.insert(.command) }
        return f
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var f: SwiftUI.EventModifiers = []
        if mods.contains(.control) { f.insert(.control) }
        if mods.contains(.option)  { f.insert(.option) }
        if mods.contains(.shift)   { f.insert(.shift) }
        if mods.contains(.command) { f.insert(.command) }
        return f
    }

    /// Nil when unassigned — `.keyboardShortcut(nil)` is how SwiftUI spells "no shortcut".
    var keyboardShortcut: KeyboardShortcut? {
        guard let c = key.first, key.count == 1 else { return nil }
        return KeyboardShortcut(KeyEquivalent(c), modifiers: eventModifiers)
    }
}

// MARK: - Commands

/// Every rebindable action, by stable id. The raw value is what lands in UserDefaults, so
/// renaming a case renames the user's setting — don't.
package enum Command: String, CaseIterable, Codable, Sendable {
    // File
    case newWindow, newPrivateWindow, newTab, reopenClosedTab, closeTab, closeWindow
    case newEasel, captureToEasel, showEasels
    case newLittleArc
    case printPage, settings
    case openFile, savePageAs, sharePage, capturePage, captureFullPage
    case addToDock
    // View
    case reload, hardReload, openLocation, find, toggleSidebar, toggleToolbar
    case nextFocusArea
    case findNext, findPrevious
    case actualSize, zoomIn, zoomOut, fullScreen
    case copyPageURL, showLibrary
    case showReader, biggerReaderText, smallerReaderText, readerSerif
    case saveForOffline, readingQueue, translatePage
    // History / Archive
    case back, forward, clearHistory
    case viewArchive, viewHistory, showDownloads, clearArchive
    // Bookmarks
    case bookmarkPage
    // Passwords
    case fillPassword, importPasswords, importHistoryAndBookmarks, importFromArc
    case manageSavedPasswords
    // Sites
    case blockAds, addFilterList, makeDefaultBrowser
    case forgetCertificateExceptions, resetMediaPermissions
    // Extensions
    case installExtension
    // Develop
    case showWebInspector, showJavaScriptConsole, viewSource, allowWebInspector, toggleDeveloperMode
    // Profiles
    case newProfile, renameProfile, deleteProfile
    // Spaces
    case newSpace, nextSpace, previousSpace
    case goToSpace1, goToSpace2, goToSpace3, goToSpace4
    case goToSpace5, goToSpace6, goToSpace7, goToSpace8, goToSpace9
    // Tabs
    case nextTab, previousTab
    case tabSwitcher, tabSwitcherBackwards
    case selectTab1, selectTab2, selectTab3, selectTab4
    case selectTab5, selectTab6, selectTab7, selectTab8, selectLastTab
    case pictureInPicture
    case tidyTabs, undoTidyTabs, clearTabs
    case favouriteTab, pinTab
    case muteTab, pauseAllMedia
    case addSplit, removeSplit, nextPane
    case commandPalette, searchTabs
    // Window / Help
    case minimizeWindow
    case vaneHelp, keyboardShortcutsHelp

    enum Category: String, CaseIterable, Sendable {
        case file = "File", view = "View", history = "History", bookmarks = "Bookmarks"
        case passwords = "Passwords", sites = "Sites", extensions = "Extensions"
        case develop = "Develop", profiles = "Profiles", spaces = "Spaces", tabs = "Tabs"
        case window = "Window", help = "Help"
    }

    package var title: String {
        switch self {
        case .newEasel: "New Easel"
        case .captureToEasel: "Capture Page to Easel"
        case .showEasels: "Show Easels"
        case .newWindow: "New Window"
        case .newPrivateWindow: "New Private Window"
        case .newLittleArc: "New Little Vane Window"
        case .newTab: "New Tab"
        case .reopenClosedTab: "Reopen Closed Tab"
        case .closeTab: "Archive Tab"
        case .closeWindow: "Close Window"
        case .printPage: "Print…"
        case .settings: "Settings…"
        case .openFile: "Open File…"
        case .savePageAs: "Save Page As…"
        case .sharePage: "Share…"
        case .addToDock: "Add to Dock…"
        case .capturePage: "Capture a Portion of This Page"
        case .captureFullPage: "Capture Full Page"
        case .reload: "Reload Page"
        case .hardReload: "Reload Ignoring Cache"
        case .openLocation: "Open Location…"
        case .find: "Find…"
        case .findNext: "Find Next"
        case .findPrevious: "Find Previous"
        case .toggleSidebar: "Toggle Sidebar"
        case .toggleToolbar: "Show Toolbar"
        case .nextFocusArea: "Next Focus Area"
        case .actualSize: "Actual Size"
        case .zoomIn: "Zoom In"
        case .zoomOut: "Zoom Out"
        case .fullScreen: "Enter Full Screen"
        case .copyPageURL: "Copy Page URL"
        case .showLibrary: "Show Library"
        case .showReader: "Show Reader"
        case .saveForOffline: "Save for Offline"
        case .translatePage: "Translate Page"
        case .readingQueue: "Reading Queue"
        case .biggerReaderText: "Bigger Reader Text"
        case .smallerReaderText: "Smaller Reader Text"
        case .readerSerif: "Reader Uses Serif"
        case .back: "Back"
        case .forward: "Forward"
        case .clearHistory: "Clear History…"
        case .viewArchive: "View Archive"
        case .viewHistory: "View History"
        case .showDownloads: "Downloads"
        case .clearArchive: "Clear Archive…"
        case .bookmarkPage: "Bookmark This Page"
        case .fillPassword: "Fill Password"
        case .importPasswords: "Import Passwords…"
        case .importHistoryAndBookmarks: "Import History & Bookmarks…"
        case .importFromArc: "Import from Arc…"
        case .manageSavedPasswords: "Manage Saved Passwords…"
        case .blockAds: "Block Ads and Trackers"
        case .addFilterList: "Add Filter List…"
        case .makeDefaultBrowser: "Make Vane the Default Browser"
        case .forgetCertificateExceptions: "Forget Certificate Exceptions…"
        case .resetMediaPermissions: "Reset Site Permissions…"
        case .installExtension: "Install Extension…"
        case .showWebInspector: "Show Web Inspector"
        case .showJavaScriptConsole: "Show JavaScript Console"
        case .toggleDeveloperMode: "Toggle Developer Mode"
        case .viewSource: "View Source"
        case .allowWebInspector: "Allow Web Inspector"
        case .newProfile: "New Profile…"
        case .renameProfile: "Rename Profile…"
        case .deleteProfile: "Delete Profile…"
        case .newSpace: "New Space…"
        case .nextSpace: "Next Space"
        case .previousSpace: "Previous Space"
        case .goToSpace1: "Go to Space 1"
        case .goToSpace2: "Go to Space 2"
        case .goToSpace3: "Go to Space 3"
        case .goToSpace4: "Go to Space 4"
        case .goToSpace5: "Go to Space 5"
        case .goToSpace6: "Go to Space 6"
        case .goToSpace7: "Go to Space 7"
        case .goToSpace8: "Go to Space 8"
        case .goToSpace9: "Go to Space 9"
        case .nextTab: "Next Tab"
        case .previousTab: "Previous Tab"
        case .tabSwitcher: "Tab Switcher"
        case .tabSwitcherBackwards: "Tab Switcher Backwards"
        case .selectTab1: "Select Tab 1"
        case .selectTab2: "Select Tab 2"
        case .selectTab3: "Select Tab 3"
        case .selectTab4: "Select Tab 4"
        case .selectTab5: "Select Tab 5"
        case .selectTab6: "Select Tab 6"
        case .selectTab7: "Select Tab 7"
        case .selectTab8: "Select Tab 8"
        case .selectLastTab: "Select Last Tab"
        case .pictureInPicture: "Picture in Picture"
        case .tidyTabs: "Tidy Tabs"
        case .undoTidyTabs: "Undo Tidy Tabs"
        case .clearTabs: "Clear Tabs"
        case .favouriteTab: "Favourite Tab"
        case .pinTab: "Pin Tab"
        case .muteTab: "Mute Tab"
        case .pauseAllMedia: "Pause All Media"
        case .addSplit: "Add Split View"
        case .removeSplit: "Remove Split"
        case .nextPane: "Next Pane"
        case .commandPalette: "Search…"
        case .searchTabs: "Search Tabs…"
        case .minimizeWindow: "Minimize"
        case .vaneHelp: "Vane Help"
        case .keyboardShortcutsHelp: "Keyboard Shortcuts"
        }
    }

    var category: Category {
        switch self {
        case .newEasel, .captureToEasel, .showEasels, .newWindow, .newPrivateWindow, .newTab, .newLittleArc, .reopenClosedTab,
             .closeTab, .closeWindow, .printPage, .settings, .openFile, .savePageAs,
             .sharePage, .addToDock, .capturePage, .captureFullPage: .file
        case .reload, .hardReload, .openLocation, .find, .findNext, .findPrevious, .nextFocusArea,
             .toggleSidebar, .toggleToolbar, .actualSize,
             .zoomIn, .zoomOut, .fullScreen, .showReader, .biggerReaderText,
             .smallerReaderText, .readerSerif, .saveForOffline, .readingQueue, .translatePage, .copyPageURL, .showLibrary: .view
        case .back, .forward, .clearHistory, .viewArchive, .viewHistory, .showDownloads,
             .clearArchive: .history
        case .bookmarkPage: .bookmarks
        case .fillPassword, .importPasswords, .importHistoryAndBookmarks, .importFromArc,
             .manageSavedPasswords: .passwords
        case .blockAds, .addFilterList, .makeDefaultBrowser, .forgetCertificateExceptions,
             .resetMediaPermissions: .sites
        case .installExtension: .extensions
        case .showWebInspector, .showJavaScriptConsole, .viewSource, .allowWebInspector,
             .toggleDeveloperMode: .develop
        case .newProfile, .renameProfile, .deleteProfile: .profiles
        case .newSpace, .nextSpace, .previousSpace, .goToSpace1, .goToSpace2, .goToSpace3,
             .goToSpace4, .goToSpace5, .goToSpace6, .goToSpace7, .goToSpace8,
             .goToSpace9: .spaces
        case .minimizeWindow: .window
        case .vaneHelp, .keyboardShortcutsHelp: .help
        default: .tabs
        }
    }

    /// What the app ships with. These must stay equal to the key equivalents Menu.swift
    /// and UI.swift hardcode today, or upgrading would silently move somebody's keys.
    package var defaultBinding: Keybinding {
        switch self {
        case .newEasel:         Keybinding("e", [.command, .option])
        case .captureToEasel:   Keybinding("e", [.command, .shift])
        case .showEasels:       .unassigned
        case .newWindow:        Keybinding("n", .command)
        case .newPrivateWindow: Keybinding("n", [.command, .shift])
        // Arc's ⌥⌘N, from any app when `LittleVaneHotKey` is on.
        case .newLittleArc:     Keybinding("n", [.command, .option])
        case .newTab:           Keybinding("t", .command)
        case .reopenClosedTab:  Keybinding("t", [.command, .shift])
        case .closeTab:         Keybinding("w", .command)
        case .closeWindow:      Keybinding("w", [.command, .shift])
        case .printPage:        Keybinding("p", .command)
        case .settings:         Keybinding(",", .command)
        case .reload:           Keybinding("r", .command)
        case .hardReload:       Keybinding("r", [.command, .shift])
        case .openLocation:     Keybinding("l", .command)
        case .openFile:         Keybinding("o", .command)
        // Arc's ⌘S is the sidebar, and Save Page As is one modifier up — see §G.
        case .savePageAs:       Keybinding("s", [.command, .shift])
        case .addToDock:        .unassigned
        // Like ⌘+, store the shifted glyph that charactersIgnoringModifiers sends.
        case .capturePage:      Keybinding("@", .command) // ⌘⇧2 on a US layout
        case .find:             Keybinding("f", .command)
        case .findNext:         Keybinding("g", .command)
        case .findPrevious:     Keybinding("g", [.command, .shift])
        case .toggleSidebar:    Keybinding("s", .command)
        case .toggleToolbar:    Keybinding("d", [.command, .shift])
        case .nextFocusArea:    Keybinding("\u{F709}") // F6, like other browsers
        case .actualSize:       Keybinding("0", .command)
        case .zoomIn:           Keybinding("+", .command)
        case .zoomOut:          Keybinding("-", .command)
        case .fullScreen:       Keybinding("f", [.command, .control])
        case .showReader:       Keybinding("r", [.command, .option])
        case .back:             Keybinding("[", .command)
        case .forward:          Keybinding("]", .command)
        // Arc's ⌘D pins the tab. Bookmarking keeps the adjacent ⌥⌘D it already had, and
        // Favourite ships unbound — Arc gives it no default either, it is a menu item and
        // a right-click. ⇧⌘D is Arc's View › Show Toolbar, and Vane's too.
        case .bookmarkPage:     Keybinding("d", [.command, .option])
        case .pinTab:           Keybinding("d", .command)
        case .clearTabs:        Keybinding("k", [.command, .shift])
        case .copyPageURL:      Keybinding("c", [.command, .shift])
        // ⌘⇧L is Arc's Library; Fill Password moves to the adjacent ⌥⌘L.
        case .showLibrary:      Keybinding("l", [.command, .shift])
        case .fillPassword:     Keybinding("l", [.command, .option])
        case .nextSpace:        Keybinding("\u{F703}", [.command, .option])
        case .previousSpace:    Keybinding("\u{F702}", [.command, .option])
        case .goToSpace1:       Keybinding("1", .control)
        case .goToSpace2:       Keybinding("2", .control)
        case .goToSpace3:       Keybinding("3", .control)
        case .goToSpace4:       Keybinding("4", .control)
        case .goToSpace5:       Keybinding("5", .control)
        case .goToSpace6:       Keybinding("6", .control)
        case .goToSpace7:       Keybinding("7", .control)
        case .goToSpace8:       Keybinding("8", .control)
        case .goToSpace9:       Keybinding("9", .control)
        case .showWebInspector: Keybinding("i", [.command, .option])
        case .showJavaScriptConsole: Keybinding("c", [.command, .option])
        case .toggleDeveloperMode: Keybinding("d", .option)          // Arc's ⌥D
        case .viewSource:       Keybinding("u", [.command, .option])
        // Arc: ⌥⌘↑/↓ walk the sidebar, ⌃⇥ is the switcher and goes *forwards*.
        // The init folds backtab + ⌃⇧ to tab + ⌃⇧.
        case .nextTab:          Keybinding("\u{F701}", [.command, .option])
        case .previousTab:      Keybinding("\u{F700}", [.command, .option])
        case .tabSwitcher:      Keybinding("\t", .control)
        case .tabSwitcherBackwards: Keybinding("\u{19}", [.control, .shift])
        case .selectTab1:       Keybinding("1", .command)
        case .selectTab2:       Keybinding("2", .command)
        case .selectTab3:       Keybinding("3", .command)
        case .selectTab4:       Keybinding("4", .command)
        case .selectTab5:       Keybinding("5", .command)
        case .selectTab6:       Keybinding("6", .command)
        case .selectTab7:       Keybinding("7", .command)
        case .selectTab8:       Keybinding("8", .command)
        case .selectLastTab:    Keybinding("9", .command)
        case .pictureInPicture: Keybinding("p", [.command, .option])
        case .tidyTabs:         Keybinding("t", [.command, .control])
        case .undoTidyTabs:     .unassigned
        case .muteTab:          Keybinding("m", [.command, .option])
        // Arc's three, as they print on a US layout: ⌃⇧= sends "+" and ⌃⇧- sends "_", and
        // `Keybinding.init` folds the shift into the glyph it already produced — the same
        // fold Zoom In's ⌘+ has always relied on.
        case .addSplit:         Keybinding("+", [.control, .shift])
        case .removeSplit:      Keybinding("_", [.control, .shift])
        case .nextPane:         Keybinding("n", [.control, .shift])
        case .commandPalette:   Keybinding("p", [.command, .shift])
        case .searchTabs:       Keybinding("a", [.command, .shift])
        case .viewHistory:      Keybinding("y", .command)
        case .showDownloads:    Keybinding("j", [.command, .shift])
        case .minimizeWindow:   Keybinding("m", .command)
        // Vane Help ships unbound, exactly as Safari's does. ⇧⌘/ — which arrives as ⌘? —
        // is macOS's own "Show Help menu": it opens this menu and puts the caret in its
        // search field from anywhere in the app, and no Apple app spends it on its own help
        // item. `reserved` refuses it so nobody can bind it either.
        // Everything else ships unbound — it is a menu item with no key equivalent today.
        default: .unassigned
        }
    }
}

// MARK: - Store

/// The model a Shortcuts pane binds to: read a binding, rebind it, reset it, and route a
/// key event to whatever action the app registered.
@MainActor package enum Keybindings {

    /// Whether the browser or the page gets first refusal on a key.
    package enum Priority: String, Codable, Sendable { case browser, page }

    /// Swapped out under `check()` so assertions never touch the user's real preferences.
    package static var defaults: UserDefaults = .vane
    package static let storeKey = "keybindings.v1"

    package struct Saved: Codable {
        package var bindings: [String: Keybinding] = [:]
        package var priorities: [String: Priority] = [:]
        /// Optional so a blob written before migrations existed still decodes; nil is 0.
        var migrated: Int?
        package init(bindings: [String: Keybinding] = [:], priorities: [String: Priority] = [:], migrated: Int? = nil) {
            self.bindings = bindings; self.priorities = priorities; self.migrated = migrated
        }
    }

    // MARK: Migration

    /// Defaults that moved after they had already shipped, and what they used to be.
    /// A *saved* binding equal to the old default is not a decision anybody made about
    /// those keys — it is the default they were handed, written down by a pane that stores
    /// whatever it records — so it is dropped and the new default takes over. A binding
    /// the user actually chose is left exactly where it is, even if that now collides.
    package nonisolated static let movedDefaults: [Command: Keybinding] = [
        .nextTab: Keybinding("\u{19}", [.control, .shift]),
        .previousTab: Keybinding("\t", .control),
        .favouriteTab: Keybinding("d", .command),
        .pinTab: Keybinding("d", [.command, .shift]),
    ]

    /// The version a saved table is stamped with, so each migration runs once per user.
    /// A future move is a *new* step, never an edit to an old one: bump this and add a
    /// matching `from < N` block to `migrate`, leaving the blocks already there as they are —
    /// they belong to the tables that were saved before them.
    package nonisolated static let migration = 3

    /// Pure, so `selfcheck --pure` can prove the rule without a defaults suite. `from` is the
    /// version the table was saved at: each step runs only for a table old enough to need it,
    /// so a table already at 2 comes back untouched.
    package nonisolated static func migrate(_ bindings: [String: Keybinding],
                                    moved: [Command: Keybinding],
                                    from: Int) -> [String: Keybinding] {
        var out = bindings
        if from < 1 {
            for (command, old) in moved where out[command.rawValue] == old {
                out[command.rawValue] = nil
            }
        }
        // Anything `reserved` refuses today. ⌘C and its neighbours were bindable before the
        // table in Standard.swift existed, and a saved one still wins: the key monitor runs
        // ahead of AppKit, so that binding takes Copy away from every text field in the app
        // and from every page. Dropping it puts the command back on its shipped default, and
        // the pane will not let it be chosen again. A deliberate *unbinding* is not reserved,
        // so it survives.
        if from < 2 {
            for (id, binding) in out where reserved(binding) != nil {
                out[id] = nil
            }
        }
        // Show Toolbar arrived on ⇧⌘D, which was free. Somebody who had already put another
        // command there chose it; the new default must not take it, and `command(for:)` would
        // hand it to whichever comes first. Show Toolbar steps aside, unbound. Runs after
        // step 1, so Pin Tab's old ⇧⌘D default — dropped there — is no claim.
        if from < 3 {
            let toolbar = Command.toggleToolbar.rawValue
            let keys = Keybinding("d", [.command, .shift])
            if out[toolbar] == nil, out.contains(where: { $0.key != toolbar && $0.value == keys }) {
                out[toolbar] = .unassigned
            }
        }
        return out
    }

    package static var cached: Saved?
    package static var state: Saved {
        get {
            if let cached { return cached }
            var s = defaults.data(forKey: storeKey)
                .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
            if (s.migrated ?? 0) < migration {
                s.bindings = migrate(s.bindings, moved: movedDefaults, from: s.migrated ?? 0)
                s.migrated = migration
                // Not `state = s`: this is the getter, and the setter would re-enter it.
                if let d = try? JSONEncoder().encode(s) { defaults.set(d, forKey: storeKey) }
            }
            cached = s
            return s
        }
        set {
            cached = newValue
            if let d = try? JSONEncoder().encode(newValue) { defaults.set(d, forKey: storeKey) }
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Adopt a portable table written by iCloud through the same defaults owner.
    package static func reloadICloudPreferences() {
        cached = nil
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// Some command's keys changed: whatever shows them outside a menu reads them again.
    package static let changed = Notification.Name("VaneKeybindingsChanged")

    // MARK: Bindings

    package static func binding(for command: Command) -> Keybinding {
        state.bindings[command.rawValue] ?? command.defaultBinding
    }

    // MARK: Priority

    package static func priority(for command: Command) -> Priority {
        state.priorities[command.rawValue] ?? .browser
    }

    // MARK: Reserved

    /// A reason the system (or Vane's own app menu) will take this combination first, or
    /// nil if it is free. Returning the reason lets the UI warn instead of just refusing.
    ///
    /// Pure and `nonisolated`: `migrate` is the other caller, and it runs wherever the store
    /// is first read.
    package nonisolated static func reserved(_ binding: Keybinding) -> String? {
        guard binding.isAssigned else { return nil }
        let m = binding.mods
        let isFunctionKey = binding.key.unicodeScalars.first.map {
            (0xF704...0xF726).contains($0.value)
        } ?? false
        // A binding with no ⌘/⌃/⌥ fires while you are typing into a text field.
        if m.isDisjoint(with: [.command, .control, .option]), !isFunctionKey {
            return "Needs at least one of ⌘, ⌃ or ⌥ — otherwise it fires while you type."
        }
        switch (binding.key, m) {
        case ("q", [.command]):                  return "⌘Q quits Vane."
        case ("q", [.command, .shift]):          return "⌘⇧Q logs you out of macOS."
        case ("q", [.command, .control]):        return "⌃⌘Q locks the screen."
        case ("\t", [.command]), ("\t", [.command, .shift]):
            return "macOS keeps ⌘⇥ for the app switcher; apps never see it."
        case (" ", [.command]), (" ", [.control]), (" ", [.command, .option]):
            return "macOS keeps this for Spotlight and input-source switching."
        case ("\u{1b}", [.command, .option]):    return "⌥⌘⎋ opens Force Quit."
        case ("3", [.command, .shift]), ("4", [.command, .shift]), ("5", [.command, .shift]):
            return "macOS keeps this for screenshots."
        case ("h", [.command]):                  return "⌘H hides Vane."
        case ("m", [.command]):                  return "⌘M minimises the window."
        // ⇧⌘/ arrives as "?" — the shifted glyph carries its own shift. macOS keeps it for
        // "Show Help menu", which opens the Help menu and puts the caret in its search field
        // from anywhere in any app; no Mac app binds its own help item to it.
        case ("?", [.command]):
            return "macOS keeps ⇧⌘/ for the Help menu's search."
        default:                                 break
        }
        // The chords AppKit answers for itself — Copy, Paste, Undo, Select All. Vane's key
        // monitor runs *ahead* of the menu, so a command bound onto one of these would not
        // merely shadow a menu item: it would take ⌘C away from every text field in the app
        // and from every page. See Standard.swift for the table.
        if let row = Standard.rows.first(where: { $0.key == binding }), row.selectorName != nil {
            return "\(binding.display) is macOS's \u{201C}\(row.title)\u{201D}, "
                + "and belongs to whatever you are typing in."
        }
        return nil
    }

    // MARK: Routing

    /// Populated from Menu.swift. A command with no entry simply does not fire, which is
    /// what keeps this file from importing the rest of the app.
    package static var actions: [Command: @MainActor () -> Void] = [:]

    package static func command(for binding: Keybinding) -> Command? {
        guard binding.isAssigned else { return nil }
        // Two commands may share keys (the pane only warns): the one the user gave them to
        // wins over the one that merely ships with them, whichever is listed first.
        let chosen = state.bindings
        return Command.allCases.first { chosen[$0.rawValue] == binding }
            ?? Command.allCases.first { chosen[$0.rawValue] == nil && $0.defaultBinding == binding }
    }

    /// A shortcut recorded before chords followed the layout's ⌘ letters was saved as the
    /// letter on the key, "й", and keeps working — unless the chord is one the system owns.
    static func recorded(_ chord: Keybinding, plain: Keybinding) -> Keybinding {
        guard plain != chord, !plain.key.allSatisfy(\.isASCII),
              reserved(chord) == nil, command(for: plain) != nil else { return chord }
        return plain
    }

    /// A second chord for a command, on top of the one the menu shows and the Shortcuts pane
    /// rebinds. Arc binds Back and Forward to both ⌘[ / ⌘] and ⌘← / ⌘→, and the arrows are
    /// the pair most people reach for.
    ///
    /// It is also how Vane honours the standard chords Arc spends elsewhere: ⇧⌘[ and ⇧⌘]
    /// walk the tabs in every other Mac browser, and ⌘= zooms in on a keyboard where ⌘+
    /// needs a shift — none of which Arc's own ⌥⌘↑/↓ and ⌘+ can give up.
    ///
    /// ponytail: a small table read only by `handle`, rather than a second binding per
    /// command everywhere. `binding(for:)` still answers with the one chord a menu item can
    /// display, `conflicts` still compares the one the user can change, and rebinding Back
    /// leaves the arrows where Arc has them. Ceiling: the alias is not rebindable and not
    /// listed in the Shortcuts pane.
    ///
    /// A chord a text field could want must not be claimed by the browser while one is being
    /// typed into — that is `caretAliases` below, and the guard in
    /// `alias(_:fieldEditor:pageEditable:)`.
    ///
    /// ⇧⌘[ and ⇧⌘] are matched as the glyphs a US-ish layout sends — `{` and `}` out of
    /// `charactersIgnoringModifiers` — and then by place, for the others: `tabAlias`.
    package nonisolated static let aliases: [Command: Keybinding] = [
        .back: Keybinding("\u{F702}", .command),
        .forward: Keybinding("\u{F703}", .command),
        // The three every other Mac browser answers to, on top of Arc's own. ⇧⌘[ and ⇧⌘]
        // arrive as ⌘{ and ⌘} and ⌘= is the unshifted twin of ⌘+ — all three are the shifted
        // glyph the keyboard actually sends, folded by `Keybinding.init` the way ⌘+ has
        // always been. Arc's ⌥⌘↑/↓ and ⌘+ are untouched and still what the menu shows.
        .previousTab: Keybinding("{", .command),
        .nextTab: Keybinding("}", .command),
        .zoomIn: Keybinding("=", .command),
        .nextFocusArea: Keybinding("\u{F709}", .shift),
    ]

    /// ⇧⌘[ and ⇧⌘] by their place, the two keys after P, as Chrome has them on every keyboard:
    /// Turkish has ğ and ü there, German ü and +, French the ^ accent and $.
    nonisolated static func tabAlias(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Keybinding? {
        guard flags.intersection([.command, .shift, .option, .control]) == [.command, .shift] else { return nil }
        return keyCode == 33 ? aliases[.previousTab] : keyCode == 30 ? aliases[.nextTab] : nil
    }

    /// The alias chords a caret could want for itself. ⌘← and ⌘→ move the insertion point in
    /// every text field on macOS, so they are the browser's only while nothing is being typed
    /// into; ⌘{, ⌘} and ⌘= are nobody's editing keys, and holding them back while a comment
    /// box has the focus would only mean a tab you cannot switch away from.
    package nonisolated static let caretAliases: Set<Keybinding> = [
        Keybinding("\u{F702}", .command),
        Keybinding("\u{F703}", .command),
    ]

    /// Which command an alias chord fires, or nil when something that types should keep the
    /// keystroke: a field editor in the chrome (the url bar, a rename field, the find bar), or
    /// an input, textarea or contenteditable on the page. One rule said about the two places
    /// a caret can be — ⌘← belongs to the caret wherever there is one, and navigating away
    /// from a half-filled form is the one outcome nobody means. Only the chords in
    /// `caretAliases` are held back that way; ⌘{, ⌘} and ⌘= are nobody's editing keys.
    ///
    /// Pure, so `selfcheck --pure` can prove the guards with no page and no first responder.
    package nonisolated static func alias(_ b: Keybinding, fieldEditor: Bool,
                                  pageEditable: Bool) -> Command? {
        guard let hit = aliases.first(where: { $0.value == b })?.key else { return nil }
        guard !caretAliases.contains(b) || (!fieldEditor && !pageEditable) else { return nil }
        return hit
    }

    /// Whether one of Vane's own commands may run at all right now.
    ///
    /// A modal session owns the app — the "Quit Vane?" card, an alert, a print or save panel
    /// — and nothing of Vane's may run behind one. Both routes into a command have to ask.
    /// The key monitor still sees every keystroke a modal session gets, so ⌘W archived a tab
    /// under the quit card's scrim and ⌘T opened one behind it; and AppKit still offers key
    /// equivalents to the main menu while a session is up, where a closure-backed item answers
    /// its own action — so the menu has to refuse them too (`Act.validateMenuItem`).
    ///
    /// Refusing rather than swallowing: the dialog in front is what the keystroke is for. The
    /// same question `Standard.minimizeTarget` already asks for ⌘M.
    ///
    /// Pure, so `selfcheck --pure` proves it with no dialog on screen.
    package nonisolated static func runs(modal: Bool, sheet: Bool = false) -> Bool { !modal && !sheet }

    /// A sheet owns its window the way a modal session owns the app: the Edit Capture
    /// sheet, a save panel or an alert slid down over the browser. ⌘1–9 switched tabs
    /// behind the capture editor, because a sheet is not `NSApp.modalWindow`.
    static var sheetIsUp: Bool {
        guard let key = NSApp.keyWindow else { return false }
        return key.isSheet || key.attachedSheet != nil
    }

    /// ⌘D in a focused Easel is Duplicate, the Easel's own key (`EaselEditor.handleKey`),
    /// not Arc's Pin Tab — but only while the canvas holds the keyboard and has an item
    /// selected (`EaselSession.duplicate`). The monitor runs the Easel's duplicate itself
    /// rather than passing the key on, so the main menu's ⌘D item can't take it first.
    /// Anywhere else, the sidebar included, ⌘D stays the bound command.
    static let easelDuplicate = Keybinding("d", .command)
    static func easelDuplicate(_ binding: Keybinding, in window: NSWindow?) -> (() -> Void)? {
        guard binding == easelDuplicate, let window,
              let session = TabStore.all.first(where: { $0.window === window })?.active?.easelSession,
              let duplicate = session.duplicate else { return nil }
        var view = window.firstResponder as? NSView
        while let v = view {
            if v is NSText || v is WKWebView { return nil }  // a text field or live web item
            if let host = v as? any EaselPageHost { return host.session === session ? duplicate : nil }
            view = v.superview
        }
        return nil
    }

    /// The view holding the keyboard, when it has ⌘ keys of its own (`TakesCommandKeys`), gets
    /// them ahead of the browser's.
    static func overlayTakes(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        var view = window?.firstResponder as? NSView
        while let v = view {
            if v is any TakesCommandKeys { return v.performKeyEquivalent(with: event) }
            view = v.superview
        }
        return false
    }

    /// Arc's ⌘Z after a close: the tab closed a moment ago comes back, but only while ⌘Z
    /// has nothing else to undo — no address bar or rename field, no caret in the page
    /// (`PageFocus`), and nothing on the focused responder's undo stack. Anywhere else ⌘Z
    /// is the field's and the page's, exactly as before. ⇧⌘T still reopens at any time.
    ///
    /// ponytail: a page that runs its own undo in JavaScript with no caret anywhere (a
    /// canvas editor) loses ⌘Z for `Look.undoClose` seconds after a close. Ceiling: a JS
    /// keydown listener reporting `defaultPrevented`, as `handle` notes below.
    static let undoClose = Keybinding("z", .command)
    package static func undoesClose(closedAgo: TimeInterval?, typing: Bool, canUndo: Bool) -> Bool {
        guard let closedAgo else { return false }
        return closedAgo >= 0 && closedAgo < Look.undoClose && !typing && !canUndo
    }
    private static func reopensJustClosed(in window: NSWindow?) -> Bool {
        // The window's own sidebar store only: Little Vane and a Peek have no Reopen of their
        // own and would hand the tab to some other window.
        guard let store = Windows.main, let window, store.window === window else { return false }
        let profileID = store.isPrivate ? nil : store.profileID
        // The tab Reopen Closed Tab will actually pop: a close in Work is not undone in Personal.
        let last = ClosedTabs.stack.last { profileID == nil || $0.profileID == profileID }
        let responder = window.firstResponder
        let tab = focusedTab(in: window)
        // Zap mode keeps the page focused and spends ⌘Z on the last Zap in page script.
        let zapping = tab.flatMap { SiteBoostEditor.sessions[$0.id]?.zapping } == true
        // An Easel keeps its own undo: what was drawn after the close is what ⌘Z takes back.
        let drawn = last.map { store.active?.easelSession?.canUndo(since: $0.closed) == true } ?? false
        guard undoesClose(closedAgo: last.map { Date.now.timeIntervalSince($0.closed) },
                          typing: responder is NSText || tab?.editableFocused == true || zapping,
                          canUndo: drawn || responder?.undoManager?.canUndo == true),
              let closed = ClosedTabs.pop(profileID: profileID) else { return false }
        closed.reopen(in: store)
        return true
    }

    /// Install with:
    ///   NSEvent.addLocalMonitorForEvents(matching: .keyDown) { Keybindings.handle($0) ? nil : $0 }
    /// True means "consumed" — the caller must swallow the event.
    package static func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let placed = tabAlias(keyCode: event.keyCode, flags: event.modifierFlags)
        var typed = Keybinding(event: event)
        // An accent key has no character of its own, and some layouts ("Canadian French – PC")
        // make it a plain [ or ] with ⌘, in spite of ⇧.
        if let placed, typed == nil || typed?.key == "[" || typed?.key == "]" { typed = placed }
        guard let chord = typed,
              let plain = Keybinding(event: event, plain: true) ?? placed else { return false }
        let b = recorded(chord, plain: plain)
        guard runs(modal: NSApp.modalWindow != nil, sheet: sheetIsUp) else { return false }
        // The global shortcut monitor runs before a popup's local event handler.
        // Never archive the underlying tab when the action popup owns the key.
        if let popup = (event.window ?? NSApp.keyWindow)?.delegate as? ExtensionWindowPresentation,
           popup.usesActionAnchor, let command = command(for: b), command == .closeTab || command == .closeWindow {
            popup.close()
            return true
        }
        if overlayTakes(event, in: event.window ?? NSApp.keyWindow) { return true }
        if let duplicate = easelDuplicate(b, in: event.window ?? NSApp.keyWindow) { duplicate(); return true }
        if b == undoClose, reopensJustClosed(in: event.window ?? NSApp.keyWindow) { return true }
        guard let cmd = command(for: b), let action = actions[cmd] else {
            let window = event.window ?? NSApp.keyWindow
            if alias(b, in: window) { return true }
            // Unless macOS has its own use for what the key types: ⌘? is Help's search on
            // Dvorak, and ⌘` the next window on a Japanese keyboard.
            guard let placed, b != placed, b.key != "`", reserved(b) == nil else { return false }
            return alias(placed, in: window)
        }
        // ponytail: WKWebView gives no synchronous "did the page take it?", so `.page`
        // means "hands off whenever web content has focus" and Vane's action is simply
        // unreachable there. Ceiling: doing better needs a JS keydown listener reporting
        // defaultPrevented back over a message handler, i.e. an async round-trip per key.
        if keepsKeyForResponder(b, in: event.window ?? NSApp.keyWindow) { return false }
        // The shipped keys only: one the user chose may be an earlier menu item's, or an editing key.
        if b == cmd.defaultBinding, offersToPage(cmd, in: event.window ?? NSApp.keyWindow) { return false }
        action()
        return true
    }

    /// ⌘F, ⌘G and ⇧⌘G go to the page first, as in Chrome: Google Docs draws its text on a canvas
    /// and a long list keeps only what is on screen, so only their own find can see it all. A key
    /// the page leaves alone comes back from WebKit, which then lets the main menu have it, and
    /// the Find items there open Vane's. "Prefer Vane" in Settings, once chosen, skips the page.
    static func offersToPage(_ command: Command, in window: NSWindow?) -> Bool {
        [.find, .findNext, .findPrevious].contains(command)
            && state.priorities[command.rawValue] == nil && webContentHasFocus(in: window)
    }

    /// The alias chords, tried only after the real bindings — a user who rebinds something
    /// onto ⌘← gets what they asked for, and Arc's arrows are what is left.
    ///
    /// Both guards are read here, synchronously, because this monitor runs *ahead* of
    /// AppKit's dispatch: without them Vane would win ⌘← before WebKit ever saw it, and a
    /// user typing in a comment box would lose the box. The page's half is a flag the page
    /// keeps up to date on its own — see `PageFocus` — rather than a round trip per key.
    private static func alias(_ b: Keybinding, in window: NSWindow?) -> Bool {
        // Cheapest question first: every keystroke in the app comes through here, and only
        // two chords are worth walking the responder chain for.
        guard aliases.values.contains(b) else { return false }
        let r = window?.firstResponder
        guard let cmd = alias(b, fieldEditor: r is NSText || r is NSTextView,
                              pageEditable: focusedTab(in: window)?.editableFocused == true),
              let action = actions[cmd] else { return false }
        // The alias is the same command, so it obeys the same priority: someone who has given
        // Back to the page has given it both chords, not one.
        if priority(for: cmd) == .page, webContentHasFocus(in: window) { return false }
        action()
        return true
    }

    /// An input method is part-way through a word there, so Escape is its own: it drops the
    /// conversion, and must not also close a Peek or stop a load.
    static func composing(in window: NSWindow?) -> Bool {
        if let tab = focusedTab(in: window) { return tab.composing }
        return (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    /// The tab whose page holds the keyboard, by walking up from the first responder to the
    /// WKWebView it lives inside. Not "the window's current tab": a split view has two live
    /// pages, and only the one being typed in may keep the chord.
    private static func focusedTab(in window: NSWindow?) -> Tab? {
        var view = window?.firstResponder as? NSView
        while let v = view {
            if let web = v as? WKWebView {
                if let popup = WebsitePopupWindow.tab(in: window), popup.existingWeb === web { return popup }
                return TabStore.all.lazy.flatMap(\.tabs).first { $0.existingWeb === web }
            }
            view = v.superview
        }
        return nil
    }

    /// The monitor and AppKit's menu fallback must both stand down for website priority
    /// and text entry. Option-only bindings otherwise take characters and caret commands
    /// from an editor (the shipped Option-D would prevent typing ∂).
    static func keepsKeyForResponder(_ binding: Keybinding, in window: NSWindow?) -> Bool {
        guard let command = command(for: binding)
                ?? aliases.first(where: { $0.value == binding })?.key else { return false }
        let functionKey = binding.key.unicodeScalars.first.map {
            (0xF704...0xF726).contains($0.value)
        } ?? false
        if binding.mods.isDisjoint(with: [.command, .control]), !functionKey {
            let responder = window?.firstResponder
            if responder is NSText || focusedTab(in: window)?.editableFocused == true { return true }
        }
        return priority(for: command) == .page && webContentHasFocus(in: window)
    }

    private static func webContentHasFocus(in window: NSWindow?) -> Bool {
        var view = window?.firstResponder as? NSView
        while let v = view {
            if v is WKWebView { return true }
            view = v.superview
        }
        return false
    }
}

/// A view over the page with ⌘ keys of its own, in `performKeyEquivalent`. `Keybindings.handle`
/// runs before AppKit would ask it: a finished capture's ⌘S is Save, not Toggle Sidebar.
@MainActor package protocol TakesCommandKeys: NSView {}

extension NSEvent {
    /// What a shortcut check compares, in place of `charactersIgnoringModifiers`. Key events
    /// only, as that one. See `Keybinding.chord`.
    package var chordCharacters: String? {
        guard let plain = charactersIgnoringModifiers else { return nil }
        return Keybinding.chord(plain: plain, flags: modifierFlags) { self.characters(byApplyingModifiers: $0) }
    }
}

// MARK: - Is the page being typed into

/// Whether the page has a caret in something of its own — an input, a textarea, a
/// contenteditable — kept on the Tab so a key monitor can ask synchronously.
///
/// WebKit has no synchronous "what is focused" API: `document.activeElement` is an
/// `evaluateJavaScript` away, and a key monitor has to answer before the keystroke moves on.
/// So the page reports its own focus as it changes and Swift caches the last answer — the
/// same shape as `StatusBar`'s hovered link, and for the same reason.
///
/// **Per frame, not per tab.** Each frame reports about itself, so one boolean would be
/// last-writer-wins: clicking from an iframe's field into a top-level one posts `true` from
/// the top frame and then, one turn later, `false` from the iframe's deferred focusout — and
/// the tab would look idle with a caret in it. So a frame identifies itself and the Tab keeps
/// the *set* of frames reporting a caret; anything in it means "typing".
///
/// Its own content world, like `PictureInPicture`: `__vaneEdit` is then not on the page's
/// `window` at all, and a page cannot null out `webkit.messageHandlers` to make Vane believe
/// its field is not focused.
///
/// ponytail: a token per frame and a set per tab, not a description of *what* is focused.
/// The only question anyone asks is "would this keystroke be typing". Ceiling: focus that
/// moves in the same turn as the keystroke is read one event late; a frame torn down without
/// firing `pagehide` leaves its token behind until the next top-level navigation
/// (which clears the set); and a page whose frames block user scripts reports nothing.
@MainActor package enum PageFocus {
    static let messageName = "vaneedit"
    static let composingSuffix = ":ime"

    /// Out of the page's reach — see the note above.
    static let world = WKContentWorld.vane

    /// All frames: a comment box is as likely to be in an iframe as not. `focusout` fires
    /// *before* focus lands, so it re-reads on the next turn rather than trusting
    /// `activeElement` mid-move; the trailing call covers a field focused before the listeners
    /// existed (`autofocus`); `pagehide` takes the frame's token back out when the frame
    /// goes, and `pageshow` restores it when WebKit brings back a cached document.
    package static let script = """
    (function () {
      // Run again in the same document after document.open(), which rich-text editors build
      // their frames with and which removes every listener. Adding one twice does nothing.
      if (window.__vaneEdit) return window.__vaneEdit();
      var frame = "f" + Math.random().toString(36).slice(2) + Date.now().toString(36);
      var last = null;
      var plain = " button submit reset checkbox radio file image range color hidden ";
      function editable(el) {
        if (!el) return false;
        var tag = (el.tagName || "").toLowerCase();
        if (tag === "textarea") return true;
        if (tag === "input") {
          return plain.indexOf(" " + ((el.type || "text").toLowerCase()) + " ") < 0;
        }
        return !!el.isContentEditable;
      }
      function tell(what, v) {
        try {
          webkit.messageHandlers.\(messageName).postMessage({ frame: frame + what, editable: v });
        } catch (e) {}
      }
      function active() {
        var el = document.activeElement;
        while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        return el;
      }
      function post(v) {
        if (v === last) return;
        last = v;
        tell("", v);
      }
      // An input method composing in this frame, told as a frame of its own: the field it is
      // in, since WebKit sends no `compositionend` when the page hides or disables that field.
      var ime = null;
      function compose(el) {
        if (!el !== !ime) tell("\(composingSuffix)", !!el);
        ime = el;
      }
      function composition(e) { if (e.isTrusted) compose(e.type === "compositionstart" ? active() : null); }
      function send() {
        var el = active();
        if (ime && el !== ime) compose(null);
        post(editable(el));
      }
      function later() { setTimeout(send, 0); }
      function key() { if (ime) send(); }
      function leave() { compose(null); post(false); }
      window.__vaneEdit = function () {
        document.addEventListener("focusin", send, true);
        document.addEventListener("focusout", later, true);
        document.addEventListener("compositionstart", composition, true);
        document.addEventListener("compositionend", composition, true);
        // Removing the field sends nothing at all; the next key finds out.
        // ponytail: an editor its page empties keeps the word until it ends or focus moves. WebKit
        // still says `isComposing` there; following the word's text node would tell.
        window.addEventListener("keydown", key, true);
        window.addEventListener("pagehide", leave);
        window.addEventListener("pageshow", send);
        send();
      };
      window.__vaneEdit();
    })();
    """

    /// One frame's report folded into the tab's set: the frame is in it while it says it has
    /// a caret and out of it the moment it says it has not. A body that is not one of our own
    /// messages changes nothing — leaving the set as it was is the only answer that cannot
    /// invent a caret or take a real one away.
    package static func frames(_ body: Any, in set: Set<String>) -> Set<String> {
        guard let msg = body as? [String: Any], let frame = msg["frame"] as? String,
              !frame.isEmpty else { return set }
        let editable = (msg["editable"] as? Bool) ?? (msg["editable"] as? NSNumber)?.boolValue
        guard let editable else { return set }
        var out = set
        if editable { out.insert(frame) } else { out.remove(frame) }
        return out
    }
}
