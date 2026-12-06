import AppKit

/// The shortcuts every Mac app is expected to honour, written down once.
///
/// Two kinds of row, because a browser answers a standard chord in two ways.
///
/// A `.selector` row is one AppKit already implements — Copy, Paste, Undo, Hide, Zoom. The
/// menu item carries the standard selector and no target, so it is dispatched *down the
/// responder chain*: it reaches the address bar's field editor, a rename field, and the
/// WKWebView's own editing machinery without Vane knowing anything about any of them, and it
/// greys itself out when nothing down there answers. That responder-chain dispatch is the
/// whole reason these are not Vane commands with closures behind them.
///
/// A `.command` row is one of Vane's own rebindable commands that happens to sit on a chord
/// the platform (or every other browser) has already spent — ⌘T, ⌘L, ⌘R, ⌘M. The table's job
/// there is to say what the shipped default has to be, so a rearrangement of Vane's own
/// shortcuts cannot quietly take ⌘M away.
///
/// Everything here is a pure value — no window server.
enum Standard {

    /// What answers the chord.
    enum Answer: Equatable, Sendable {
        /// An AppKit selector, dispatched down the responder chain from a targetless item.
        case selector(String)
        /// One of Vane's rebindable commands, whose *default* binding this row pins.
        case command(Command)
    }

    struct Row: Sendable {
        let title: String
        let key: Keybinding
        let answer: Answer

        var selectorName: String? {
            if case .selector(let name) = answer { return name }
            return nil
        }
    }

    private static func app(_ title: String, _ key: String, _ mods: Keybinding.Mods,
                            _ selector: String) -> Row {
        Row(title: title, key: Keybinding(key, mods), answer: .selector(selector))
    }

    /// A standard item that carries no chord of its own — Show All, Zoom, Bring All to Front.
    /// Still in the table: "the Window menu has a Zoom" is exactly the kind of thing that goes
    /// missing when a menu is built by hand.
    private static func app(_ title: String, _ selector: String) -> Row {
        Row(title: title, key: .unassigned, answer: .selector(selector))
    }

    private static func vane(_ command: Command, _ key: String, _ mods: Keybinding.Mods) -> Row {
        Row(title: command.title, key: Keybinding(key, mods), answer: .command(command))
    }

    /// The set, in menu order. A chord appears exactly once.
    static let rows: [Row] = [
        // MARK: Vane
        app("About Vane", "showAboutVane:"),
        vane(.settings, ",", .command),
        app("Hide Vane", "h", .command, "hide:"),
        app("Hide Others", "h", [.command, .option], "hideOtherApplications:"),
        app("Show All", "unhideAllApplications:"),
        app("Quit Vane", "q", .command, "terminate:"),

        // MARK: File
        vane(.newWindow, "n", .command),
        vane(.newTab, "t", .command),
        vane(.reopenClosedTab, "t", [.command, .shift]),
        vane(.openLocation, "l", .command),
        vane(.openFile, "o", .command),
        vane(.closeTab, "w", .command),
        vane(.closeWindow, "w", [.command, .shift]),
        vane(.printPage, "p", .command),

        // MARK: Edit — the six that must reach a text field *and* a web page
        app("Undo", "z", .command, "undo:"),
        app("Redo", "z", [.command, .shift], "redo:"),
        app("Cut", "x", .command, "cut:"),
        app("Copy", "c", .command, "copy:"),
        app("Paste", "v", .command, "paste:"),
        app("Paste and Match Style", "v", [.command, .option, .shift], "pasteAsPlainText:"),
        app("Select All", "a", .command, "selectAll:"),
        app("Emoji & Symbols", " ", [.command, .control], "orderFrontCharacterPalette:"),
        app("Show Spelling and Grammar", ":", .command, "showGuessPanel:"),
        app("Check Document Now", ";", .command, "checkSpelling:"),
        app("Use Selection for Find", "e", .command, "performTextFinderAction:"),
        vane(.find, "f", .command),
        vane(.findNext, "g", .command),
        vane(.findPrevious, "g", [.command, .shift]),

        // MARK: View
        vane(.reload, "r", .command),
        vane(.hardReload, "r", [.command, .shift]),
        vane(.actualSize, "0", .command),
        vane(.zoomIn, "+", .command),
        vane(.zoomOut, "-", .command),
        vane(.fullScreen, "f", [.command, .control]),
        vane(.showWebInspector, "i", [.command, .option]),

        // MARK: Archive
        vane(.back, "[", .command),
        vane(.forward, "]", .command),

        // MARK: Tabs
        vane(.selectTab1, "1", .command),
        vane(.selectTab2, "2", .command),
        vane(.selectTab3, "3", .command),
        vane(.selectTab4, "4", .command),
        vane(.selectTab5, "5", .command),
        vane(.selectTab6, "6", .command),
        vane(.selectTab7, "7", .command),
        vane(.selectTab8, "8", .command),
        vane(.selectLastTab, "9", .command),
        // Arc spends ⌘D on pinning rather than on a bookmark; it is still the chord that
        // must not move.
        vane(.pinTab, "d", .command),

        // MARK: Window
        vane(.minimizeWindow, "m", .command),
        app("Zoom", "performZoom:"),
        app("Bring All to Front", "arrangeInFront:"),

        // MARK: Help
        // No row: Vane Help carries no chord, exactly as Safari's does. ⇧⌘/ — which reaches
        // the app as ⌘? — is macOS's own "Show Help menu", and no Apple app spends it on its
        // help item. `Keybindings.reserved` refuses it so nobody can bind it either.
    ]

    /// The rows the window answers rather than the menu bar. ⌘1–⌘8 and ⌘9 are hidden
    /// zero-size SwiftUI buttons beside the sidebar (`Shortcuts` in UI.swift) reading the same
    /// registry binding, which is where Arc keeps them too: no browser lists "Select Tab 4"
    /// in a menu, and nine more rows in the Tabs menu would bury the four anybody opens it
    /// for. They are in this table all the same, because the chord still has to be Vane's and
    /// still has to be exactly ⌘N — and `installed` proves no menu item quietly takes it away
    /// from the window.
    static let inWindow: Set<Command> = [
        .selectTab1, .selectTab2, .selectTab3, .selectTab4, .selectTab5,
        .selectTab6, .selectTab7, .selectTab8, .selectLastTab,
    ]

    /// The row a menu item is built from, by the title the menu shows.
    static func row(_ title: String) -> Row? {
        rows.first { $0.title == title }
    }

    /// A standard menu item: the selector from the table, no target, so AppKit dispatches it
    /// down the responder chain. A title the table does not know gets a dead item rather than
    /// a wrong one — `installed` then reports the row as missing, which is the point.
    @MainActor static func item(_ title: String) -> NSMenuItem {
        guard let row = row(title), let name = row.selectorName else {
            return NSMenuItem(title: title, action: nil, keyEquivalent: "")
        }
        let entry = NSMenuItem(title: row.title, action: NSSelectorFromString(name),
                               keyEquivalent: row.key.menuKeyEquivalent)
        entry.keyEquivalentModifierMask = row.key.menuModifierMask
        return entry
    }

    // MARK: - ⌘M

    /// Which window ⌘M puts in the Dock.
    ///
    /// `performMiniaturize:` on a window that cannot be miniaturised does nothing at all, and
    /// a Peek — a link opened over the page, borderless, key, and a child of the window it
    /// covers (see Peek.swift) — is exactly that. With one up, ⌘M reached a window with no
    /// minimise button and the keystroke died there; the menu item greyed out for the same
    /// reason. A child window minimises with its parent anyway, so the parent is the honest
    /// answer.
    enum MinimizeTarget: Equatable, Sendable {
        /// The key window itself.
        case key
        /// The window the key one is a child of — a Peek.
        case parent
        /// There is no key window at all: the frontmost browser window instead.
        case browser
        /// Nothing to minimise, and doing nothing is the answer.
        case none
    }

    /// Pure, so `selfcheck --pure` proves the ladder without a window server.
    nonisolated static func minimizeTarget(hasKey: Bool, keyMiniaturizable: Bool,
                                           keyHasParent: Bool, hasBrowser: Bool,
                                           modal: Bool) -> MinimizeTarget {
        // A modal session owns the app. The "Quit Vane?" card runs `NSApp.runModal(for:)` on
        // the very window it dims (its scrim is a view inside it — see QuitDialog.swift), so
        // minimising anything here puts a window in the Dock that still holds the modal loop:
        // the only thing that can answer the question is no longer on screen.
        if modal { return .none }
        if hasKey {
            if keyMiniaturizable { return .key }
            // A key window that cannot be miniaturised and hangs off nothing is its own
            // answer: the Extensions window is `[.titled, .closable, .resizable]`, and ⌘M
            // over it used to minimise the browser window *behind* it, which is not the
            // window the user was looking at.
            return keyHasParent ? .parent : .none
        }
        return hasBrowser ? .browser : .none
    }

    // MARK: - check

    /// The table checked against the registry beside it: a standard chord is either one of
    /// Vane's own commands — in which case this is the chord that command has to *ship* on —
    /// or it is nobody's, so the keystroke reaches AppKit.
    ///
    /// `Command.defaultBinding` throughout, never `Keybindings.binding(for:)`. What a user
    /// has since chosen in Settings ▸ Shortcuts is their business; what the app hands them on
    /// day one is this file's.
    nonisolated static func shipped() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        for row in rows where row.key.isAssigned {
            switch row.answer {
            case .command(let command):
                out.append(("\(row.title) ships on \(row.key.display)",
                            command.defaultBinding == row.key))
            case .selector:
                out.append(("\(row.key.display) is left to AppKit — no Vane command ships on it",
                            !Command.allCases.contains { $0.defaultBinding == row.key }))
            }
        }
        // Said once more from the registry's end, so a command shipping on a standard chord
        // cannot hide behind a row that does not mention it.
        out.append(("no Vane command ships on a standard chord that is not its own",
                    Command.allCases.allSatisfy { command in
                        let binding = command.defaultBinding
                        guard binding.isAssigned,
                              let row = rows.first(where: { $0.key == binding }) else { return true }
                        return row.answer == .command(command)
                    }))
        return out
    }
}
