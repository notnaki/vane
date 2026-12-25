import vane

/// Editing the keybinding table: rebind, reset, priority, and the Shortcuts pane's search.
/// Moved out of Keybindings.swift; the key monitor and the stored table stay in `vane`.
extension Keybindings {

    // MARK: Bindings

    /// Setting `.unassigned` is a real choice (unbind it), not a reset — it is stored.
    package static func set(_ binding: Keybinding, for command: Command) {
        state.bindings[command.rawValue] = binding
    }

    package static func reset(_ command: Command) {
        state.bindings[command.rawValue] = nil
        state.priorities[command.rawValue] = nil
    }

    package static func resetAll() {
        // Stamped, or the next launch migrates it as an old table and drops new choices.
        state = Saved(migrated: migration)
    }

    /// Every command already holding these keys. Unassigned collides with nothing —
    /// forty unbound commands are not forty conflicts.
    package static func conflicts(_ binding: Keybinding) -> [Command] {
        guard binding.isAssigned else { return [] }
        return Command.allCases.filter { Keybindings.binding(for: $0) == binding }
    }

    // MARK: Priority

    package static func setPriority(_ p: Priority, for command: Command) {
        state.priorities[command.rawValue] = p
    }

    // MARK: Search

    /// Matches a command by name *or* by shortcut, so "new tab", "⌘T", "cmd t" and
    /// "command+t" all land on New Tab. Pure — no defaults, no AppKit.
    package static func search(_ query: String) -> [Command] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Command.allCases }
        // Shortcut matches first: typing "cmd t" is a deliberate spelling of ⌘T, and it
        // would otherwise lose to a fuzzy name hit ("Command Palette" contains c, m, d…).
        var hits: [Command] = []
        if let wanted = parseShortcut(q) {
            hits = Command.allCases.filter { c in
                let b = binding(for: c)
                guard b.isAssigned else { return false }
                // A modifiers-only query ("⌥⌘") lists everything using them.
                return wanted.isAssigned ? b == wanted : b.mods.isSuperset(of: wanted.mods)
            }
        }
        // Then names, best-ranked: the palette's matcher already does this well and a
        // second fuzzy scorer would be a second thing to keep honest.
        hits += Palette.rank(q, Command.allCases, key: \.title).filter { !hits.contains($0) }
        return hits
    }

    private static let modWords: [(String, Keybinding.Mods)] = [
        ("command", .command), ("cmd", .command),
        ("control", .control), ("ctrl", .control),
        ("option", .option), ("opt", .option), ("alt", .option),
        ("shift", .shift),
    ]
    private static let modSymbols: [Character: Keybinding.Mods] = [
        "⌘": .command, "⌃": .control, "⌥": .option, "⇧": .shift,
    ]
    private static let keyWords: [String: String] = [
        "tab": "\t", "space": " ", "esc": "\u{1b}", "escape": "\u{1b}",
        "return": "\r", "enter": "\r", "delete": "\u{7f}", "backspace": "\u{7f}",
        "up": "\u{F700}", "down": "\u{F701}", "left": "\u{F702}", "right": "\u{F703}",
    ]

    /// "cmd shift t" / "⇧⌘T" / "control+tab" → a binding. Nil when the text does not read
    /// as a shortcut at all, which is the common case ("new tab") and means "name search
    /// only".
    private static func parseShortcut(_ query: String) -> Keybinding? {
        var rest = Substring(query.lowercased())
        var mods: Keybinding.Mods = []
        func trimSeparators() {
            while let c = rest.first, c == " " || c == "+" || c == "-", rest.count > 1 {
                rest.removeFirst()
            }
        }
        var consumed = true
        while consumed {
            consumed = false
            trimSeparators()
            if let c = rest.first, let m = modSymbols[c] {
                mods.insert(m); rest.removeFirst(); consumed = true; continue
            }
            for (word, m) in modWords where rest.hasPrefix(word) {
                // "optionally" is a word, not ⌥ + "ally": require a separator after it.
                let after = rest.dropFirst(word.count)
                guard after.isEmpty || after.first == " " || after.first == "+"
                        || after.first == "-" else { continue }
                mods.insert(m); rest = after; consumed = true; break
            }
        }
        trimSeparators()
        let tail = String(rest)
        if tail.isEmpty { return mods.isEmpty ? nil : Keybinding("", mods) }
        if let named = keyWords[tail] { return Keybinding(named, mods) }
        if tail.count >= 2, tail.first == "f", let n = Int(tail.dropFirst()), (1...20).contains(n) {
            return Keybinding(String(UnicodeScalar(0xF704 + n - 1)!), mods)
        }
        return tail.count == 1 ? Keybinding(tail, mods) : nil
    }
}
