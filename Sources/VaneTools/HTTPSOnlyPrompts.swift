import AppKit
import vane

/// The cold half of `HTTPSOnly` (Sources/Vane/HTTPSOnly.swift): the alert that writes an
/// exception and the interstitial's markup. `vane` keeps every navigation decision and
/// reaches these through `ToolsHooks.httpsOnlyConfirm` / `httpsOnlyInterstitial`.
@MainActor enum HTTPSOnlyPrompts {
    /// The second gate. The interstitial was the first — its default action is Go Back — so
    /// this is one alert rather than `CertificateTrust`'s two, and it keeps the same shape:
    /// Go Back is the default, the button that proceeds is destructive and has no key
    /// equivalent, so neither Return nor Escape can reach it.
    ///
    /// Returns whether to load, and is the *only* thing in this file that writes an exception.
    @discardableResult
    static func confirmAndRemember(_ url: URL,
                                   profileID: UUID = ProfileManager.activeProfileID) -> Bool {
        guard let host = url.host else { return false }
        let alert = StyledAlert()
        alert.alertStyle = .critical
        alert.symbol = "lock.open.trianglebadge.exclamationmark.fill"
        alert.messageText = "Load “\(host)” without encryption?"
        alert.informativeText = """
            This site does not answer over https, so everything between you and it travels in \
            the clear: anyone on the same network, and every network in between, can read what \
            you send and change what comes back.

            Vane will load this one site without asking for up to a week. Every other site keeps \
            its https-only protection, and Vane will still refuse to fill a saved password here.
            """
        alert.addButton(withTitle: "Go Back")
        let proceed = alert.addButton(withTitle: "Load Insecurely")
        proceed.keyEquivalent = ""
        proceed.hasDestructiveAction = true
        SitePermissionPrompt.hold(proceed)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        HTTPSOnly.allow(host: host, profileID: profileID)
        return true
    }

    // MARK: - The interstitial

    /// Same visual language as `ErrorPage.html` — same tokens, same type, same card — because
    /// they are the same kind of moment and should not look like two different browsers.
    /// The order of the actions is the message: Go Back is the button, continuing is a line
    /// of muted text underneath it. A tab with no history has nowhere to go back to, so no button.
    static func interstitial(for url: URL, sentinel: URL, canGoBack: Bool) -> String {
        let host = url.host ?? url.absoluteString
        let shown = url.absoluteString
        let go = sentinel.absoluteString
        return """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(Export.escape(host)) doesn’t support https</title>
        <style>
        \(PageStyle.css)
          .risky { display: block; margin-top: 1.5rem; font-size: 13px; color: var(--dim); }
          .risky a { color: var(--dim); }
          .code { margin-top: 1.75rem; font-size: 11px; color: var(--dim);
                  font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
        </style>
        </head><body><main>
          <h1>This site doesn’t support a secure connection</h1>
          <p>Vane asked \(Export.escape(host)) for an encrypted connection and did not get one — it
             either sent Vane back to plain http or never answered on the secure port.
             Everything you send here, and everything you read here, would travel in the clear,
             where anyone on the network between you and it can read it or change it on the
             way.</p>
          <code class="url">\(Export.escape(shown))</code>
          \(canGoBack ? "<button onclick=\"history.back()\">Go Back</button>" : "")
          <span class="risky">Sure it’s safe?
            <a href="\(Export.escape(go))">Continue to the insecure site</a> —
            Vane will ask once more, and will remember your answer for \(Export.escape(host)) only.</span>
          <div class="code">HTTPS-only mode</div>
        </main></body></html>
        """
    }
}
