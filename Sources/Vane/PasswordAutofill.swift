import Foundation
import WebKit

@MainActor package enum Autofill {
    /// Its own content world, like PictureInPicture's. Nothing this script defines is on the
    /// page's `window`, so a hostile page cannot replace `__vaneFill` with a function that
    /// keeps whatever it is handed, and cannot post its own messages to `vanepw`.
    package static let world = WKContentWorld.world(name: "vane-passwords")

    /// Fired on `document` after the page attaches an open shadow root. Only a rescan hint.
    package static let shadowHintEvent = "vane-shadow-root"

    /// Page world, every frame, at document start. An isolated world's MutationObserver
    /// cannot see `attachShadow` on an already-connected host, so this wrapper reports it,
    /// once per microtask, instead of the isolated script walking the DOM on a timer.
    /// Arguments, return value and exceptions pass through untouched.
    static let shadowHint = """
    (function () {
      var proto = Element.prototype, descriptor = Object.getOwnPropertyDescriptor(proto, 'attachShadow');
      if (!descriptor || typeof descriptor.value !== 'function') return;
      var original = descriptor.value, source = Function.prototype.toString.call(original);
      // Already wrapped (a realm the script ran in twice): copying the wrapper's source would
      // stop it reading as native. Function.prototype.toString.call still shows the wrapper.
      if (source.indexOf('[native code]') < 0) return;
      var mode = Object.getOwnPropertyDescriptor(ShadowRoot.prototype, 'mode').get;
      var connected = Object.getOwnPropertyDescriptor(Node.prototype, 'isConnected').get;
      var dispatch = EventTarget.prototype.dispatchEvent, Hint = Event, later = queueMicrotask;
      var target = document, queued = false;
      function hint() { queued = false; dispatch.call(target, new Hint('\(shadowHintEvent)')); }
      // Method syntax: not constructible and length 1, like the native function.
      var wrapper = ({ attachShadow(init) {
        var root = original.apply(this, arguments);
        // A host not yet in the document (components attach in their constructor) is seen
        // by the childList observer when it is inserted; no extra pass for it here.
        if (!queued && mode.call(root) === 'open' && connected.call(this)) { queued = true; later(hint); }
        return root;
      } }).attachShadow;
      // On the wrapper only: Function.prototype stays untouched.
      Object.defineProperty(wrapper, 'toString', { value: function toString() { return source; }, writable: true, configurable: true });
      descriptor.value = wrapper;
      Object.defineProperty(proto, 'attachShadow', descriptor);
    })();
    """

    /// Main frame, `world`, at document start: hands `message` events to the placement answer
    /// (`__vanePlacementMessage`, set by `script`).
    static let placementListener = """
    (function () {
      if (window !== window.top) return;
      window.__vanePlacementListener = true;
      window.addEventListener('message', function (e) {
        var answer = window.__vanePlacementMessage;
        if (typeof answer === 'function') answer(e);
      }, true);
    })();
    """

    /// Injected in every frame; the source lives in VanePasswords (`AutofillScript`).
    package static var script: String { PasswordsHooks.autofillScript() }

    static func anchorJS(target: String) -> String { call("__vaneAnchor", [target]) }

    /// Arms the main frame to answer one placement message carrying `nonce`, for a second.
    static func armPlacementJS(nonce: String) -> String { call("__vaneArmPlacement", [nonce]) }

    /// Has a cross-origin frame post `nonce` to the (armed) main frame.
    static func locateJS(nonce: String) -> String { call("__vaneLocate", [nonce]) }

    static func generateJS(password: String, target: String) -> String {
        call("__vaneGenerate", [password, target])
    }

    /// `origin` is the document the secret was read for. The main frame can commit another
    /// document between that read and this script running, so the script checks first.
    package static func fillJS(account: String, password: String, automatic: Bool = false,
                       target: String? = nil, continuation: Bool = false, focused: Bool = false,
                       origin: PasswordOrigin? = nil) -> String {
        let fill = call("__vaneFill", [account, password, automatic, target as Any? ?? NSNull(), continuation]
                        + (focused ? [true] : []))
        guard let origin else { return fill }
        return "(location.origin === \(Reader.jsString(origin.url.absoluteString)) && (\(fill)))"
    }

    /// A call into the isolated script with JSON-encoded arguments; `false` if they cannot be encoded.
    private static func call(_ name: String, _ args: [Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: args) else { return "false" }
        return "window.\(name) && window.\(name).apply(null, \(String(decoding: data, as: UTF8.self)))"
    }
}
