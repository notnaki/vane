import AppKit
import Carbon.HIToolbox
import vane

/// Settings › Links › "New Little Vane from any app": the New Little Vane Window shortcut,
/// while another app is in front. Off by default: with it on, that app never sees the chord,
/// and ⌥⌘N is New Smart Folder in the Finder.
///
/// Carbon's hot keys, since they need no permission. An event tap is a keylogger as far as
/// macOS is concerned, and asks for Accessibility or Input Monitoring.
@MainActor package enum LittleVaneHotKey {
    package static let prefKey = "littleVaneFromAnyApp"
    private static var key: EventHotKeyRef?

    /// At launch. In front, Vane's own key monitor answers the chord, with a page's first
    /// refusal and the Shortcuts pane's recorder; so it is held only while another app is.
    package static func start() {
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { LittleVaneHotKey.pressed() }
            return noErr
        }, 1, &kind, nil, nil)
        let update: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { LittleVaneHotKey.update() } }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, Keybindings.changed] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: update)
        }
        // The key a letter is on moves with the keyboard layout.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil,
            queue: .main, using: update)
        self.update()
    }

    private static func update() {
        if let key { UnregisterEventHotKey(key) }
        key = nil
        guard !NSApp.isActive, UserDefaults.vane.bool(forKey: prefKey),
              let chord = chord(for: Keybindings.binding(for: .newLittleArc)) else { return }
        RegisterEventHotKey(UInt32(chord.code), UInt32(chord.modifiers), EventHotKeyID(signature: 0x5661_6E65, id: 1),
                            GetApplicationEventTarget(), 0, &key)
    }

    private static func pressed() {
        // Behind a dialog of Vane's own, the shortcut only brings that forward.
        if Keybindings.runs(modal: NSApp.modalWindow != nil) { LittleArc.open(nil) }
        // Not `activate()`: from the background macOS may turn that down.
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The key and Carbon modifiers that type `binding` on the current layout, found by asking
    /// what each key would be to Vane's own monitor.
    static func chord(for binding: Keybinding) -> (code: CGKeyCode, modifiers: Int)? {
        guard binding.isAssigned else { return nil }
        // "+" and its like are kept without the ⇧ they may need.
        for mods in [binding.mods, binding.mods.union(.shift)] {
            var flags: CGEventFlags = [], modifiers = 0
            for (mod, flag, carbon) in [(Keybinding.Mods.command, CGEventFlags.maskCommand, cmdKey),
                                        (.option, .maskAlternate, optionKey), (.shift, .maskShift, shiftKey),
                                        (.control, .maskControl, controlKey)] where mods.contains(mod) {
                flags.insert(flag)
                modifiers |= carbon
            }
            for code in CGKeyCode(0)..<128 {
                guard let press = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { continue }
                press.flags = flags
                if let event = NSEvent(cgEvent: press), Keybinding(event: event) == binding { return (code, modifiers) }
            }
        }
        return nil
    }
}
