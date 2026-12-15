import AppKit
import WebKit
import vane

/// What the Extensions page lists of an extension's keyboard commands: each one's shortcut
/// and whatever takes precedence over it. `ExtensionCommands.handle` routes the key presses.
extension ExtensionCommands {
    package struct Descriptor: Identifiable {
        package let id: String
        package let title: String
        package let shortcut: String
        package let conflict: String?
    }

    package static func descriptors(for context: WKWebExtensionContext) -> [Descriptor] {
        context.commands.map { command in
            let binding = binding(for: command)
            return Descriptor(id: command.id, title: command.title.isEmpty ? command.id : command.title,
                              shortcut: binding.isAssigned ? binding.display : "Not assigned",
                              conflict: conflict(for: command))
        }
    }

    private static func binding(for command: WKWebExtension.Command) -> Keybinding {
        var mods: Keybinding.Mods = []
        if command.modifierFlags.contains(.command) { mods.insert(.command) }
        if command.modifierFlags.contains(.control) { mods.insert(.control) }
        if command.modifierFlags.contains(.option) { mods.insert(.option) }
        if command.modifierFlags.contains(.shift) { mods.insert(.shift) }
        return Keybinding(command.activationKey ?? "", mods)
    }

    private static func conflict(for command: WKWebExtension.Command) -> String? {
        let key = binding(for: command)
        guard key.isAssigned else { return nil }
        if let conflict = browserConflict(for: key) { return conflict }
        guard let context = command.webExtensionContext,
              let controller = context.webExtensionController else { return nil }
        let others = controller.extensionContexts.filter { $0 !== context && $0.isLoaded }
        if let other = others.first(where: { $0.commands.contains { binding(for: $0) == key } }) {
            return "Also used by \(other.webExtension.displayName ?? "another extension"). Only one extension receives this shortcut."
        }
        return nil
    }
}
