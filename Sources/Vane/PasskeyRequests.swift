/// Keeps "Sign in with a passkey" from hanging. A sign-in page also makes a background
/// (`mediation: 'conditional'`) request, meant to suggest passkeys in its username field.
/// Whenever a window becomes active, every web view in it, hidden tabs included, makes
/// WebKit pause and restart the pending one (`makeActiveConditionalAssertion`). With more
/// than one web view in the window that leaves a request whose cancel never finishes, and
/// WebKit holds the real sign-in request, made when the button is clicked, until it does.
///
/// WebKit's Mac web view has no UI for those suggestions, so the background request never
/// reaches it: the page's promise waits, as if no suggestion was picked, until it aborts.
enum PasskeyRequests {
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
