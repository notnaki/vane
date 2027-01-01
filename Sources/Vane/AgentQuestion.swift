import AppKit

/// A question of Vane's own that holds a tab until someone answers it, for the agent working
/// there (`PageDriver.waiting`): its words, and the answers the agent may give. What grants a
/// site something, or takes a password, is only the person's to accept.
@MainActor package struct AgentQuestion {
    package let text: String
    package let sheet: NSWindow
    package var accept: (() -> Void)?
    package var dismiss: (() -> Void)?

    /// `yes` is the button that goes on; nil when that one is the person's.
    init(_ text: String, sheet: NSWindow, on window: NSWindow, yes: NSApplication.ModalResponse?, no: NSApplication.ModalResponse) {
        self.text = text
        self.sheet = sheet
        accept = yes.map { yes in { window.endSheet(sheet, returnCode: yes) } }
        dismiss = { window.endSheet(sheet, returnCode: no) }
    }
}

extension Tab {
    package var openQuestion: AgentQuestion? {
        if let (alert, window) = navigationState.resubmission {
            return AgentQuestion(alert.messageText, sheet: alert.window, on: window, yes: .alertSecondButtonReturn, no: .alertFirstButtonReturn)
        }
        if let (alert, window) = AutoDownloads.question(id) {
            return AgentQuestion(alert.messageText, sheet: alert.window, on: window, yes: .alertSecondButtonReturn, no: .alertFirstButtonReturn)
        }
        if let memory = CertificateTrust.memories.object(forKey: self), let alert = memory.prompt, let window = memory.window {
            return AgentQuestion(alert.messageText, sheet: alert.window, on: window, yes: nil, no: .abort)
        }
        return nil
    }

    /// The status the page on screen came with: nil for one that no server sent, or the cache's.
    package var httpStatus: Int? { navigationState.status }

    /// Vane's own page is up instead of the site's: the load failed, or was stopped for safety.
    package var showsFailure: Bool {
        existingWeb?.backForwardList.currentItem.map(navigationState.simulatedItems.contains) ?? false
    }
}
