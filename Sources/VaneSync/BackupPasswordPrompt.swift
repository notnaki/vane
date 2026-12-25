import vane
import VaneAI
import VaneCore
import VanePasswords
import AppKit
import SwiftUI

/// Passwords live only in the modal controls and the in-flight backup operation;
/// they are never written to preferences, Keychain, or a recovery point.
@MainActor enum BackupPasswordPrompt {
    static let minimumPasswordLength = 8
    enum ExportChoice { case encrypted(String), unencrypted, cancelled }

    static func export() -> ExportChoice {
        let alert = StyledAlert()
        alert.symbol = "lock.doc"
        alert.width = 520  // three buttons side by side, none wrapping
        alert.messageText = "Protect your backup"
        alert.informativeText = "Use a long, unique password to protect your browsing data."
        alert.addButton(withTitle: "Export Encrypted")
        alert.addButton(withTitle: "Export Without Password")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let password = field("Backup password"), confirmation = field("Confirm password")
        let stack = NSStackView(views: [password, confirmation])
        stack.orientation = .vertical; stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 56)
        for field in [password, confirmation] { field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        alert.accessoryView = stack
        let error = InlineError()
        alert.accessory = AnyView(VStack(alignment: .leading, spacing: 8) {
            InlineErrorText(error: error)
            StyledAlertRows(rows: [
                .init("exclamationmark.triangle", "Keep it somewhere safe; Vane cannot recover it", tint: .orange),
                .init("info.circle", "Local recovery points are not encrypted"),
            ])
        })
        alert.window.initialFirstResponder = password
        // A bad password keeps the card open and says why under the fields.
        // Weak: the alert holds this closure.
        alert.shouldClose = { [weak window = alert.window] response in
            guard response == .alertFirstButtonReturn else { return true }
            if password.stringValue.isEmpty {
                error.text = "Enter a password, or choose Export Without Password."
                return false
            }
            if password.stringValue.count < Self.minimumPasswordLength {
                error.text = "Use at least \(Self.minimumPasswordLength) characters, or choose Export Without Password."
                return false
            }
            if password.stringValue != confirmation.stringValue {
                error.text = "The passwords do not match. Try again."
                confirmation.stringValue = ""
                window?.makeFirstResponder(confirmation)
                return false
            }
            return true
        }
        defer { password.stringValue = ""; confirmation.stringValue = "" }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .encrypted(password.stringValue)
        case .alertSecondButtonReturn: return .unencrypted
        default: return .cancelled
        }
    }

    static func unlock(message: String?) -> String? {
        let alert = StyledAlert()
        alert.symbol = "lock"
        alert.messageText = "Unlock backup"
        alert.informativeText = message ?? "Enter the password used when this backup was exported."
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        let password = field("Backup password")
        alert.accessoryView = password
        alert.window.initialFirstResponder = password
        defer { password.stringValue = "" }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return password.stringValue
    }

    /// The export card's error line. It holds its height while empty, so the card does not
    /// grow under the pointer when a mistake appears.
    @MainActor final class InlineError: ObservableObject {
        @Published var text = "" { didSet { axAnnounce(text) } }
    }

    private struct InlineErrorText: View {
        @ObservedObject var error: InlineError
        var body: some View {
            Text(error.text.isEmpty ? " " : error.text)
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
                .accessibilityHidden(error.text.isEmpty)
                .contentTransition(.opacity)
                .animation(Motion.reduced ? nil : Look.feedback, value: error.text)
        }
    }

    private static func field(_ label: String) -> NSSecureTextField {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        return field
    }
}
