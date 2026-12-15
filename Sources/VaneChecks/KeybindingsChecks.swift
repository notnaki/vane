import vane
import VaneCommands
import AppKit

// MARK: - check

extension Keybindings {
    /// Runs `body` against a throwaway defaults suite that is deleted afterwards, with the
    /// cache dropped on the way in and put back on the way out: nothing inside can read — or
    /// write — the user's real preferences. Nil only when the suite cannot be made at all,
    /// which is the one failure a caller has to report rather than swallow.
    static func withScratchDefaults<T>(_ name: String, _ body: () -> T) -> T? {
        let suite = "vane.check.\(name).\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else { return nil }
        let real = defaults
        let realCache = cached
        defaults = scratch
        cached = nil
        defer {
            defaults = real
            cached = realCache
            UserDefaults.dropScratchSuite(suite)
        }
        return body()
    }

    /// Everything asserted here is offline, and none of it touches the user's preferences.
    package static func check() -> [(String, Bool)] {
        withScratchDefaults("keys", checks) ?? [("scratch defaults suite is available", false)]
    }

    private static func checks() -> [(String, Bool)] {
        let t = Keybinding("t", [.command, .shift])
        var out: [(String, Bool)] = [
            ("case does not make two different bindings",
             Keybinding("T", .command) == Keybinding("t", .command)),
            ("backtab is stored as shift-tab", Keybinding("\u{19}", .control).display == "⌃⇧⇥"),
        ]

        // Codable, then the same trip through UserDefaults.
        let encoded = try? JSONEncoder().encode(t)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(Keybinding.self, from: $0) }
        out.append(("a binding round-trips through Codable", decoded == t))

        // Conflicts.
        out.append(("the shipped defaults do not collide with each other",
                    Command.allCases.filter { binding(for: $0).isAssigned }
                        .allSatisfy { conflicts(binding(for: $0)) == [$0] }))
        // The same thing said about `defaultBinding` itself rather than about what the
        // store hands back, so a duplicate cannot hide behind an override.
        let shipped = Command.allCases.map(\.defaultBinding).filter(\.isAssigned)
        out.append(("no two commands ship with the same default binding",
                    Set(shipped).count == shipped.count))
        out.append(("an unassigned binding conflicts with nothing",
                    conflicts(.unassigned).isEmpty))
        set(Keybinding("t", .command), for: .newWindow)
        out.append(("a rebind onto another command's keys is reported",
                    Set(conflicts(Keybinding("t", .command))) == [.newTab, .newWindow]))
        out.append(("the override wins over the default",
                    binding(for: .newWindow).display == "⌘T"))

        // The scratch suite this check runs against is emptied when it returns and its file
        // deleted when the run ends — see `UserDefaults.dropScratchSuite`. Only the path
        // arithmetic is pure enough to assert here; that the file actually goes is proved by
        // the count in ~/Library/Preferences not growing over a run.
        out.append(("a scratch suite's file is the plist cfprefsd writes for it",
                    UserDefaults.suitePlist("vane.check.keys.1", home: "/Users/ada")
                        == "/Users/ada/Library/Preferences/vane.check.keys.1.plist"))

        // Persistence: drop the cache so the read has to come back off the suite.
        cached = nil
        out.append(("an override survives a trip through UserDefaults",
                    binding(for: .newWindow).display == "⌘T"))

        // Migration: the ⌃⇥ swap and ⌘D moving from Favourite to Pin.
        let stale: [String: Keybinding] = [
            Command.previousTab.rawValue: Keybinding("\t", .control),
            Command.favouriteTab.rawValue: Keybinding("d", .command),
            Command.pinTab.rawValue: Keybinding("f", [.command, .control, .option]),
            Command.newTab.rawValue: Keybinding("t", .command),
        ]
        let migrated = migrate(stale, moved: movedDefaults, from: 0)
        // The other half of the migration: a binding saved before `reserved` refused it.
        // Somebody who put Search Tabs on ⌘C back then still has it, and it still wins over
        // Copy in every text field — the monitor runs ahead of AppKit.
        let hijacked: [String: Keybinding] = [
            Command.searchTabs.rawValue: Keybinding("c", .command),
            Command.commandPalette.rawValue: .unassigned,
            Command.newWindow.rawValue: Keybinding("n", [.command, .option, .shift]),
        ]
        let unhijacked = migrate(hijacked, moved: movedDefaults, from: 0)
        out += [
            ("a binding saved onto ⌘C is dropped, so Copy is the field's again",
             unhijacked[Command.searchTabs.rawValue] == nil),
            ("a deliberate unbinding is not a reserved chord, so it survives",
             unhijacked[Command.commandPalette.rawValue] == .unassigned),
            ("a chord nobody reserves is left alone",
             unhijacked[Command.newWindow.rawValue] == Keybinding("n", [.command, .option, .shift])),
            ("a saved binding that was only the old default is dropped",
             migrated[Command.previousTab.rawValue] == nil
                && migrated[Command.favouriteTab.rawValue] == nil),
            ("a binding the user really chose is not touched",
             migrated[Command.pinTab.rawValue] == Keybinding("f", [.command, .control, .option])),
            ("a command whose default never moved is not touched",
             migrated[Command.newTab.rawValue] == Keybinding("t", .command)),
            ("migrating twice changes nothing more",
             migrate(migrated, moved: movedDefaults, from: 0) == migrated),
            ("every moved default is a binding the app no longer ships",
             movedDefaults.allSatisfy { $0.key.defaultBinding != $0.value }),
        ]
        // …and each step runs only for a table old enough to need it, rather than every step
        // every time: somebody already at 2 gets their table back exactly as they saved it.
        let both = stale.merging(hijacked) { a, _ in a }
        let from0 = migrate(both, moved: movedDefaults, from: 0)
        let from1 = migrate(both, moved: movedDefaults, from: 1)
        out += [
            ("a table saved before any migration goes through both steps",
             from0[Command.favouriteTab.rawValue] == nil
                && from0[Command.searchTabs.rawValue] == nil),
            ("a table already past the moved defaults keeps them, and only loses ⌘C",
             from1[Command.favouriteTab.rawValue] == Keybinding("d", .command)
                && from1[Command.searchTabs.rawValue] == nil),
            ("a table at the current version is handed back untouched",
             migrate(both, moved: movedDefaults, from: migration) == both),
            ("whatever ran, the table is stamped at 3 and has nothing left to run",
             migration == 3 && migrate(both, moved: movedDefaults, from: migration) == both),
        ]
        // Step 3: ⇧⌘D became Show Toolbar's default; a binding already there keeps it.
        let shiftD = Keybinding("d", [.command, .shift])
        let toolbar = Command.toggleToolbar.rawValue
        let claimed = migrate([Command.newTab.rawValue: shiftD], moved: movedDefaults, from: 2)
        let pinOld = migrate([Command.pinTab.rawValue: shiftD], moved: movedDefaults, from: 0)
        let ownToolbar = migrate([toolbar: Keybinding("t", [.command, .option]),
                                  Command.newTab.rawValue: shiftD], moved: movedDefaults, from: 2)
        out += [
            ("a saved ⇧⌘D keeps its command and Show Toolbar is left unbound",
             claimed[Command.newTab.rawValue] == shiftD && claimed[toolbar] == .unassigned),
            ("Pin Tab's old ⇧⌘D default is no claim, so Show Toolbar keeps ⇧⌘D",
             pinOld[Command.pinTab.rawValue] == nil && pinOld[toolbar] == nil),
            ("a Show Toolbar binding the user chose is not touched",
             ownToolbar[toolbar] == Keybinding("t", [.command, .option])),
            ("a table with ⇧⌘D free keeps Show Toolbar on it",
             migrate([:], moved: movedDefaults, from: 2)[toolbar] == nil),
            ("a table already at 3 is not migrated again",
             migrate([Command.newTab.rawValue: shiftD], moved: movedDefaults, from: 3)[toolbar] == nil),
        ]
        // And the same thing through the store, which is where it bites: a table written
        // before this migration existed, read back once.
        let old = Saved(bindings: [Command.searchTabs.rawValue: Keybinding("c", .command)],
                        priorities: [:], migrated: 1)
        if let blob = try? JSONEncoder().encode(old) {
            defaults.set(blob, forKey: storeKey)
            cached = nil
            out.append(("a table saved before the migration comes back with ⌘C gone",
                        binding(for: .searchTabs) == Command.searchTabs.defaultBinding
                            && command(for: Keybinding("c", .command)) == nil))
        } else {
            out.append(("a table saved before the migration comes back with ⌘C gone", false))
        }
        // The iCloud path: an adopted table stamped 2 that holds ⇧⌘D, picked up the way
        // `reloadICloudPreferences` does it — the cache dropped, the getter migrating.
        let synced = Saved(bindings: [Command.newTab.rawValue: shiftD], priorities: [:], migrated: 2)
        if let blob = try? JSONEncoder().encode(synced) {
            defaults.set(blob, forKey: storeKey)
            reloadICloudPreferences()
            out.append(("an adopted iCloud table holding ⇧⌘D keeps it, with Show Toolbar unbound",
                        command(for: shiftD) == .newTab
                            && binding(for: .toggleToolbar) == .unassigned
                            && conflicts(shiftD) == [.newTab]))
        } else {
            out.append(("an adopted iCloud table holding ⇧⌘D keeps it, with Show Toolbar unbound", false))
        }
        reset(.newTab)
        reset(.toggleToolbar)

        // Reset.
        reset(.newWindow)
        out.append(("reset restores the default", binding(for: .newWindow).display == "⌘N"))
        set(.unassigned, for: .newTab)
        out.append(("unbinding is a real choice, not a reset",
                    binding(for: .newTab).display == "---"))
        resetAll()
        out.append(("reset all restores every default",
                    binding(for: .newTab).display == "⌘T" && binding(for: .newWindow).display == "⌘N"))

        // Search.
        out += [
            ("an empty query lists everything", search("  ").count == Command.allCases.count),
            ("search by name", search("new tab").first == .newTab),
            ("search by name is fuzzy and case-insensitive", search("RLDIGN").first == .hardReload),
            ("search by shortcut glyphs", search("⌘T").contains(.newTab)),
            ("search by spelled-out shortcut", search("cmd t").contains(.newTab)),
            ("search by shortcut with a plus", search("command+t").contains(.newTab)),
            ("every spelling of a shortcut ranks the same command first",
             search("⌘T").first == .newTab && search("cmd t").first == .newTab
                && search("command+t").first == .newTab),
            ("…including the option key's three names",
             search("⌥⌘i").first == .showWebInspector
                && search("option cmd i").first == .showWebInspector
                && search("alt+command+i").first == .showWebInspector),
            ("modifiers are order-insensitive in a query",
             search("shift cmd t").contains(.reopenClosedTab)
                && search("cmd shift t").contains(.reopenClosedTab)),
            ("a shortcut query does not return the wrong modifiers",
             !search("cmd t").contains(.reopenClosedTab)),
            ("named keys can be typed", search("ctrl tab").contains(.tabSwitcher)),
            ("a modifiers-only query lists everything using them",
             search("⌥⌘").contains(.showWebInspector) && !search("⌥⌘").contains(.newTab)),
            ("a plain word is not mistaken for a shortcut",
             !search("options").contains(.newTab)),
            ("a query matching nothing returns nothing", search("zzzz").isEmpty),
        ]

        // Reserved.
        out += [
            ("⌘Q is refused", reserved(Keybinding("q", .command)) != nil),
            ("⌘⇧Q is refused", reserved(Keybinding("q", [.command, .shift])) != nil),
            ("⌘⇥ is refused", reserved(Keybinding("\t", .command)) != nil),
            ("⌘Space is refused", reserved(Keybinding(" ", .command)) != nil),
            ("a bare key with no ⌘/⌃/⌥ is refused", reserved(Keybinding("t")) != nil),
            ("a bare function key is allowed", reserved(Keybinding("\u{F704}")) == nil),
            ("an ordinary binding is allowed", reserved(Keybinding("t", .command)) == nil),
            ("unassigned is not reserved", reserved(.unassigned) == nil),
            // Rebinding one of these would take the keystroke off every text field and every
            // page in the app, because the monitor runs ahead of the menu.
            ("⌘C, ⌘V, ⌘X, ⌘Z and ⌘A are refused: they are the page's and the field's",
             ["c", "v", "x", "z", "a"].allSatisfy { reserved(Keybinding($0, .command)) != nil }),
            ("⌘Z reopens a tab closed a moment ago when nothing is being typed or undone",
             undoesClose(closedAgo: 2, typing: false, canUndo: false)),
            ("…but never over a field, a page caret or an undo stack, nor long after the close",
             !undoesClose(closedAgo: 2, typing: true, canUndo: false)
                && !undoesClose(closedAgo: 2, typing: false, canUndo: true)
                && !undoesClose(closedAgo: 30, typing: false, canUndo: false)
                && !undoesClose(closedAgo: nil, typing: false, canUndo: false)),
            ("…and so is ⌥⇧⌘V",
             reserved(Keybinding("v", [.command, .option, .shift])) != nil),
            // ⇧⌘/ reaches the app as ⌘?, the shifted glyph carrying its own shift.
            ("⌘? is refused: ⇧⌘/ opens the Help menu's search in every Mac app",
             reserved(Keybinding("?", [.command, .shift])) != nil
                && reserved(Keybinding("?", .command)) != nil),
            ("a chord Vane itself ships on is not reserved — that is a conflict to warn about, not a refusal",
             reserved(Keybinding("t", .command)) == nil
                && reserved(Keybinding("l", .command)) == nil),
        ]

        // A modal session owns the app: neither route into a command may fire behind one.
        out += [
            ("nothing of Vane's own runs while a modal session is up — the quit card, an "
             + "alert, a save panel — so ⌘W cannot archive a tab under the scrim",
             !runs(modal: true)),
            ("with no session up, commands run as usual", runs(modal: false)),
            ("nothing of Vane's own runs behind a sheet either, so ⌘1–9 cannot switch tabs "
             + "behind the Edit Capture sheet", !runs(modal: false, sheet: true)),
        ]

        // Priority.
        out.append(("commands default to browser priority", priority(for: .find) == .browser))
        setPriority(.page, for: .find)
        cached = nil
        out.append(("page priority round-trips through UserDefaults", priority(for: .find) == .page))
        out.append(("priority is per command", priority(for: .newTab) == .browser))
        reset(.find)
        out.append(("reset clears the priority too", priority(for: .find) == .browser))

        // Arc's second chord for Back and Forward, and the two guards on it.
        let left = Keybinding("\u{F702}", .command), right = Keybinding("\u{F703}", .command)
        out += [
            ("Back and Forward also answer to ⌘← and ⌘→",
             aliases[.back]?.display == "⌘←" && aliases[.forward]?.display == "⌘→"),
            ("the arrows are a second chord, not a rebind: ⌘[ and ⌘] still stand",
             binding(for: .back).display == "⌘[" && binding(for: .forward).display == "⌘]"),
            ("no command ships bound to the alias chords, so nothing is shadowed",
             aliases.values.allSatisfy { command(for: $0) == nil }),
            ("⌥⌘← is still Previous Space, not Back",
             command(for: Keybinding("\u{F702}", [.command, .option])) == .previousSpace
                && command(for: Keybinding("\u{F703}", [.command, .option])) == .nextSpace),
            ("with nothing typing, ⌘← goes back and ⌘→ goes forward",
             alias(left, fieldEditor: false, pageEditable: false) == .back
                && alias(right, fieldEditor: false, pageEditable: false) == .forward),
            ("a field editor in the chrome keeps ⌘← for the caret",
             alias(left, fieldEditor: true, pageEditable: false) == nil
                && alias(right, fieldEditor: true, pageEditable: false) == nil),
            ("a text field on the page keeps it too — navigating out of a half-typed form is the one outcome nobody means",
             alias(left, fieldEditor: false, pageEditable: true) == nil
                && alias(right, fieldEditor: false, pageEditable: true) == nil),
            ("both at once is still nothing",
             alias(left, fieldEditor: true, pageEditable: true) == nil),
            ("a chord that is not an alias is not one however the guards stand",
             alias(Keybinding("t", .command), fieldEditor: false, pageEditable: false) == nil),
            // The standard chords Arc's own keys had spent elsewhere, answered as second
            // chords. ⇧⌘[ sends "{", ⇧⌘] sends "}" and ⌘= is ⌘+ without the shift — on a
            // layout that sends those glyphs, which is the ceiling noted on `aliases`.
            ("⇧⌘[ and ⇧⌘] walk the tabs on a layout that sends { and }",
             alias(Keybinding("{", .command), fieldEditor: false, pageEditable: false) == .previousTab
                && alias(Keybinding("}", .command), fieldEditor: false,
                         pageEditable: false) == .nextTab),
            ("…and keep working while a page's text box has the caret: they are not editing keys",
             alias(Keybinding("}", .command), fieldEditor: true, pageEditable: true) == .nextTab),
            ("⌘= zooms in as well as ⌘+",
             alias(Keybinding("=", .command), fieldEditor: false, pageEditable: false) == .zoomIn),
            ("the arrows are still the only chords a caret takes back",
             caretAliases == [Keybinding("\u{F702}", .command), Keybinding("\u{F703}", .command)]),
            ("no alias chord is one a command already ships on",
             aliases.values.allSatisfy { command(for: $0) == nil }),
            ("no two commands share an alias chord",
             Set(aliases.values).count == aliases.count),
        ]

        // The page's half of the guard, as it arrives over the message handler. Per frame,
        // because each frame only ever speaks for itself.
        func report(_ frame: String, _ editable: Bool, _ set: Set<String>) -> Set<String> {
            PageFocus.frames(["frame": frame, "editable": editable], in: set)
        }
        let top = "f-top", inner = "f-iframe"
        out += [
            ("a frame reporting a caret puts itself in the set",
             report(top, true, []) == [top]),
            ("…and reporting a blur takes itself back out",
             report(top, false, [top]).isEmpty),
            // The ordering that a single flag got wrong: focus moves from an iframe's field to
            // a top-level one, and the iframe's deferred focusout lands *after* the top
            // frame's focusin.
            ("a frame's blur does not clear another frame's caret", {
                var live: Set<String> = [inner]        // typing in the iframe
                live = report(top, true, live)         // clicked into a top-level field
                live = report(inner, false, live)      // the iframe's deferred focusout
                return live == [top]
            }()),
            ("two frames with carets both have to go quiet before the tab is idle", {
                var live = report(top, true, [])
                live = report(inner, true, live)
                live = report(top, false, live)
                return live == [inner]
            }()),
            ("the same frame saying it twice is still one frame",
             report(top, true, [top]) == [top]),
            ("a body that is not one of our messages changes nothing",
             PageFocus.frames("yes", in: [top]) == [top]
                && PageFocus.frames(["frame": top], in: [top]) == [top]
                && PageFocus.frames(["editable": true], in: [top]) == [top]
                && PageFocus.frames(["frame": "", "editable": true], in: []).isEmpty),
            ("the script identifies its frame and uses the page-cache lifecycle for focus",
             PageFocus.script.contains("focusin") && PageFocus.script.contains("focusout")
                && PageFocus.script.contains("isContentEditable")
                && PageFocus.script.contains("pagehide") && PageFocus.script.contains("pageshow")
                && !PageFocus.script.contains("\"unload\"")
                && PageFocus.script.contains("frame: frame")),
        ]

        // Routing, minus the NSEvent (which needs an app to be meaningful).
        out.append(("a binding resolves to its command", command(for: Keybinding("t", .command)) == .newTab))
        out.append(("an unassigned binding resolves to nothing", command(for: .unassigned) == nil))
        out.append(("an unbound key resolves to nothing",
                    command(for: Keybinding("j", [.command, .control, .option])) == nil))

        resetAll()
        return out
    }
}
