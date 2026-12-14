import SwiftUI
import vane

extension PasswordsHooks {
    package static func install() {
        autofillScript = { AutofillScript.source }
        pane = { AnyView(PasswordsPane(settingsProfileID: $0)) }
        lockPane = { PasswordPaneLock.shared.lock() }
        clearClipboardOnTerminate = { PasswordClipboard.clearOnTerminate() }
        pendingDeletionFailures = { PasswordPendingDeletion.shared.failures }
        finishPendingDeletionForQuit = { await PasswordPendingDeletion.shared.finishForQuit(failuresAtStart: $0) }
        paneCheck = { PasswordsPane.check() }
    }
}
