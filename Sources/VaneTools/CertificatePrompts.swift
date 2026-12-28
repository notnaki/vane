import AppKit
import SwiftUI
import vane

/// The dialogs a navigation's authentication challenge raises: the two-step certificate
/// warning, the HTTP sign-in form and the client-certificate chooser. The trust evaluation
/// and the per-tab memory stay in vane's `CertificateTrust`; `CertificateChallenges` decides
/// each challenge and passes `present` (which sheets the alert on the tab's window and drops
/// it when the page moves on); these only build the alerts and read the answers. Once per
/// challenge, never per frame.
@MainActor enum CertificatePrompts {

    /// Two alerts, deliberately. The first defaults to Go Back and its only other button
    /// asks to see the details — clicking through takes a second, separate decision, and
    /// neither Return nor Escape can reach the button that proceeds.
    static func warning(host: String, fault: CertificateTrust.Fault, hints: CertificateTrust.Hints,
                        fingerprint: String,
                        present: @MainActor (StyledAlert) async -> NSApplication.ModalResponse,
                        refuse: @MainActor () -> Void) async -> Bool {
        let first = StyledAlert()
        first.alertStyle = .critical
        first.symbol = "lock.trianglebadge.exclamationmark.fill"
        first.messageText = "Vane can’t verify that this is “\(host)”"
        var detailText = CertificateTrust.detail(fault)
        if fault == .expired, let after = hints.notAfter {
            detailText += "\n\nIt expired on " + after.formatted(date: .abbreviated, time: .omitted) + "."
        }
        first.informativeText = detailText
        first.addButton(withTitle: "Go Back")
        let details = first.addButton(withTitle: "Details…")
        details.keyEquivalent = ""
        let answer = await present(first)
        if answer == .alertFirstButtonReturn { refuse() }
        guard answer == .alertSecondButtonReturn else { return false }

        let second = StyledAlert()
        second.alertStyle = .critical
        second.symbol = "exclamationmark.shield.fill"
        second.messageText = "Visit “\(host)” anyway?"
        second.informativeText = """
            Everything you type on this site — passwords included — will go over a \
            connection Vane cannot vouch for, and anyone able to produce this certificate \
            can read it.

            Vane will not ask again about this one certificate on this one site for up to a \
            week. If the site presents a different certificate, you will be asked again.

            SHA-256: \(CertificateTrust.spaced(fingerprint))
            """
        second.addButton(withTitle: "Go Back")
        let proceed = second.addButton(withTitle: "Visit This Site")
        proceed.keyEquivalent = ""
        proceed.hasDestructiveAction = true
        let proceeding = await present(second)
        if proceeding == .alertFirstButtonReturn { refuse() }
        return proceeding == .alertSecondButtonReturn
    }

    /// HTTP Basic / Digest: the username and password form. Returns the button pressed and
    /// what was typed; `CertificateTrust` decides what the answer means.
    static func signIn(site: String, realm: String?, insecure: Bool, retry: Bool,
                       present: @MainActor (StyledAlert) async -> NSApplication.ModalResponse) async
        -> (response: NSApplication.ModalResponse, user: String, password: String) {
        let alert = StyledAlert()
        alert.symbol = "person.badge.key"
        alert.messageText = "“\(site)” requires a username and password"
        var info = realm.map { $0.isEmpty ? "" : "The site says: “\(CertificateTrust.realmText($0))”\n" } ?? ""
        if insecure {
            alert.accessory = AnyView(
                Label("This connection is not encrypted, so the password is sent in the clear.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true))
        }
        if retry { info += "The last attempt was rejected.\n" }
        alert.informativeText = info.trimmingCharacters(in: .newlines)

        let user = NSTextField(frame: NSRect(x: 0, y: 28, width: 260, height: 22))
        user.autoresizingMask = [.width, .minYMargin]
        user.placeholderString = "Username"
        user.setAccessibilityLabel("Username")
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        password.autoresizingMask = [.width, .maxYMargin]
        password.placeholderString = "Password"
        password.setAccessibilityLabel("Password")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 50))
        box.addSubview(user)
        box.addSubview(password)
        alert.accessoryView = box
        alert.window.initialFirstResponder = user

        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        let response = await present(alert)
        return (response, user.stringValue, password.stringValue)
    }

    /// The client-certificate chooser. `present` answers nil when the challenge went stale
    /// or was refused before the alert could go up. Returns the button and the picked row.
    static func chooseClientCertificate(display: String, isPrivate: Bool, titles: [String],
                                        present: @MainActor (StyledAlert) async -> NSApplication.ModalResponse?) async
        -> (response: NSApplication.ModalResponse, index: Int)? {
        let alert = StyledAlert()
        alert.symbol = "person.text.rectangle"
        alert.messageText = "Choose a certificate for “\(display)”"
        alert.informativeText = "This site wants to verify your identity with a client certificate."
            + (isPrivate ? " Your choice won’t be remembered by Vane." : " Vane will remember your choice for this site during this session.")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
        picker.addItems(withTitles: titles)
        picker.select(nil)
        picker.setAccessibilityLabel("Client certificate")
        alert.accessoryView = picker
        alert.window.initialFirstResponder = picker
        alert.addButton(withTitle: "Continue").keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        guard let answer = await present(alert) else { return nil }
        return (answer, picker.indexOfSelectedItem)
    }
}
