// Hooks the VanePasswords module fills (`PasswordsHooks.install()`); see docs/agents/modules.md.
import SwiftUI

@MainActor package enum PasswordsHooks {
    /// The autofill script injected into every frame (`Autofill.script`).
    package static var autofillScript: () -> String = { "" }
    /// Settings ▸ Passwords for a profile.
    package static var pane: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Locks the Passwords list, so coming back to it asks again.
    package static var lockPane: () -> Void = {}
    /// Clears a password Vane copied, if it is still on the clipboard.
    package static var clearClipboardOnTerminate: () -> Void = {}
    /// Failed undoable deletes so far, read before quitting starts.
    package static var pendingDeletionFailures: () -> Int = { 0 }
    /// Runs an undoable delete still on its toast; false if it failed.
    package static var finishPendingDeletionForQuit: (Int) async -> Bool = { _ in true }
    /// `vane selfcheck`'s Passwords pane checks.
    package static var paneCheck: () -> [(String, Bool)] = { [] }
    /// The defaults key for "ask before showing saved passwords" (`PasswordPaneLock`).
    package nonisolated static let paneLockRequiredKey = "passwordsRequireAuthentication"
}
