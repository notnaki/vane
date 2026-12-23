import AppKit
import WebKit

/// Keyboard commands are user gestures. Route them only from their originating browser
/// window, after Vane shortcuts. Editors retain text-insertion chords while modified
/// extension commands remain available for workflows such as password autofill.
@MainActor package enum ExtensionCommands {
    package static func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.isARepeat,
              NSApp.modalWindow == nil, let window = event.window, window.isKeyWindow,
              window.attachedSheet == nil,
              let store = TabStore.all.first(where: { $0.window === window && !$0.isParked && !$0.isLittle }),
              let tab = store.active, !store.isTabLocked(tab.id),
              let key = Keybinding(event: event),
              browserConflict(for: key) == nil else { return false }
        // Option and Shift can produce text (including accents). Command/Control
        // chords are intentional shortcuts and must work inside login fields too.
        if isTextEntry(in: window),
           !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) { return false }
        let host = ExtensionHost.host(for: store.profileID)
        // Sorting by the persistent installation path keeps duplicate shortcuts stable
        // across restart. Details disclose the collision for both extensions.
        // A private window runs only the extensions let into private browsing, as its toolbar shows.
        for (_, context) in host.loaded.sorted(by: { $0.path < $1.path })
            where context.isLoaded && (!store.isPrivate || context.hasAccessToPrivateData) {
            guard let command = command(for: event, in: context) else { continue }
            host.sync()
            // The action's shortcut is a press of its button: the popup, `onClicked`, or
            // the side panel of an extension that set `openPanelOnActionClick`.
            if ["_execute_action", "_execute_browser_action", "_execute_page_action"].contains(command.id) {
                host.run(context, for: tab, from: nil)
                return true
            }
            host.noteSidePanelGesture(context)
            context.performCommand(command)
            return true
        }
        return false
    }

    /// The command `event` is the shortcut of. Not WebKit's `command(for:)`: that takes any
    /// chord with the shortcut's modifiers among its own, so ⌥⇧S ran the ⌥S command, and
    /// compares the shifted character, so a shortcut on ⇧1 never ran.
    static func command(for event: NSEvent, in context: WKWebExtensionContext) -> WKWebExtension.Command? {
        let all: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        // The key alone, as typed, and as ⌘ makes it: Latin on a Cyrillic or Greek layout.
        let keys = [event.characters(byApplyingModifiers: []), event.charactersIgnoringModifiers,
                    event.characters(byApplyingModifiers: .command)].compactMap { $0?.lowercased() }
        return context.commands.first { command in
            guard let key = command.activationKey?.lowercased(), !key.isEmpty else { return false }
            return command.modifierFlags.intersection(all) == event.modifierFlags.intersection(all) && keys.contains(key)
        }
    }

    private static func isTextEntry(in window: NSWindow) -> Bool {
        if window.firstResponder is NSText || window.firstResponder is NSTextField { return true }
        var view = window.firstResponder as? NSView
        while let current = view {
            if let web = current as? WKWebView {
                return TabStore.all.lazy.flatMap(\.tabs).first { $0.existingWeb === web }?.editableFocused == true
            }
            view = current.superview
        }
        return false
    }

    package static func browserConflict(for binding: Keybinding) -> String? {
        guard binding.isAssigned else { return nil }
        if let command = Keybindings.command(for: binding)
            ?? Keybindings.aliases.first(where: { $0.value == binding })?.key {
            return "Vane’s \(command.title) shortcut takes precedence."
        }
        // Reserve responder-chain editing equivalents even before the app menu has
        // been assembled, or when a menu item is temporarily absent.
        if let row = Standard.rows.first(where: { $0.selectorName != nil && $0.key == binding }) {
            return "Vane’s \(row.title) shortcut takes precedence."
        }
        // Unregistered standard AppKit equivalents also precede extension commands.
        func match(_ menu: NSMenu?) -> String? {
            guard let menu else { return nil }
            for item in menu.items {
                let key = Keybinding(item.keyEquivalent, flags(item.keyEquivalentModifierMask))
                if !item.keyEquivalent.isEmpty, key == binding { return "Vane’s \(item.title) shortcut takes precedence." }
                if let result = match(item.submenu) { return result }
            }
            return nil
        }
        return match(NSApp.mainMenu)
    }

    private static func flags(_ flags: NSEvent.ModifierFlags) -> Keybinding.Mods {
        var result: Keybinding.Mods = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }
}
