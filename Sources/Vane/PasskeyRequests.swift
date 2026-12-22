import WebKit

/// Keeps "Sign in with a passkey" from hanging. A sign-in page also makes a background
/// (`mediation: 'conditional'`) request, meant to suggest passkeys in its username field.
/// Whenever a window becomes active, every web view in it, hidden tabs included, has WebKit
/// pause or restart the pending one (`makeActiveConditionalAssertion`). With more than one
/// web view in the window that can leave a request whose cancel never finishes, and WebKit
/// holds the real sign-in request, made when the button is clicked, until it does.
///
/// WebKit's Mac web view has no UI for those suggestions, so the background request never
/// reaches it: the page's promise waits, as if no suggestion was picked, until it aborts.
@MainActor package enum PasskeyRequests {
    /// Every frame: sign-in forms are often in an iframe (App Store Connect's is).
    package static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
    }

    static let script = #"""
    (() => {
      const container = window.CredentialsContainer && CredentialsContainer.prototype;
      if (!container) return;
      const native = container.get;
      container.get = {get(options) {
        if (!options || options.mediation !== 'conditional' || !options.publicKey) return native.apply(this, arguments);
        const signal = options.signal;
        return new Promise((_, reject) => {
          if (!signal) return;
          if (signal.aborted) reject(signal.reason);
          else signal.addEventListener('abort', () => reject(signal.reason), {once: true});
        });
      }}.get;
    })();
    """#
}

extension WKUserContentController {
    /// Removes only `gone`. Removing and re-adding the rest would put them behind the content
    /// scripts WebKit adds for extensions, and `PasskeyRequests` has to run before a password
    /// extension that wraps `navigator.credentials.get`. WebKit has no public call for it.
    package func removeScripts(_ gone: [WKUserScript]) {
        let remove = NSSelectorFromString("_removeUserScript:")
        if responds(to: remove) { gone.forEach { perform(remove, with: $0) }; return }
        let others = userScripts.filter { script in !gone.contains { $0 === script } }
        removeAllUserScripts()
        others.forEach(addUserScript)
    }
}
