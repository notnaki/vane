import AppKit
import WebKit

/// Web Inspector. `isInspectable` is public and is what puts "Inspect Element" in the
/// page's context menu and exposes the view to Safari's Develop menu — that part is
/// supported and does the heavy lifting.
///
/// There is no public API to *open* the inspector from a menu item, so ⌥⌘I goes through
/// -[WKWebView _inspector] and -[_WKInspector show].
/// ponytail: SPI, so every hop is respondsToSelector-guarded and returns quietly. If Apple
/// drops it the menu item goes inert and right-click → Inspect Element still works; the
/// upgrade path is deleting this enum the day a public equivalent ships.
@MainActor package enum Inspector {
    private static func object(for web: WKWebView) -> AnyObject? {
        guard web.isInspectable, web.responds(to: Selector(("_inspector"))) else { return nil }
        return web.perform(Selector(("_inspector")))?.takeUnretainedValue()
    }

    /// The inspector must be connected before it will show; calling show() on a fresh
    /// _WKInspector opens nothing at all, silently.
    private static func call(_ web: WKWebView, _ name: String) {
        let sel = Selector((name))
        guard let inspector = object(for: web), inspector.responds(to: sel) else { return }
        let connected = inspector.responds(to: Selector(("isConnected")))
            && (inspector.value(forKey: "connected") as? Bool ?? false)
        if !connected, inspector.responds(to: Selector(("connect"))) {
            _ = inspector.perform(Selector(("connect")))
        }
        _ = inspector.perform(sel)
    }

    /// WebKit persists the inspector's dock side and size in the host app's own defaults.
    /// 0 = bottom, 1 = right, 2 = left. Registered rather than set, so dragging the
    /// inspector or resizing it writes a real value that wins from then on.
    /// 500pt is WebKit’s minimum side-docked width; bottom docking starts at 300pt.
    /// `.standard` and not `UserDefaults.vane`: WebKit reads this key out of the host app's
    /// own domain itself, so registering it anywhere else registers it where nobody looks.
    /// It is a default, never a write, so a test instance leaves nothing behind either way.
    package static func configure() {
        UserDefaults.standard.register(defaults: [
            "__WebInspectorPageGroupLevel1__.WebKit2InspectorAttachmentSide": 1,
            "__WebInspectorPageGroupLevel1__.WebKit2InspectorAttachedWidth": 500,
            "__WebInspectorPageGroupLevel1__.WebKit2InspectorAttachedHeight": 300
        ])
    }

    /// WebKit mounts a docked inspector beside its page. Remove that sibling before
    /// the page leaves its host; detached inspector windows can keep inspecting.
    static func hideAttached(to web: WKWebView, in host: NSView) {
        let selector = Selector(("_inspector"))
        guard web.responds(to: selector),
              let inspector = web.perform(selector)?.takeUnretainedValue(),
              inspector.responds(to: Selector(("inspectorWebView"))),
              let frontend = inspector.value(forKey: "inspectorWebView") as? WKWebView,
              frontend.superview === host,
              inspector.responds(to: NSSelectorFromString("hide")) else { return }
        if inspector.responds(to: Selector(("isElementSelectionActive"))),
           inspector.value(forKey: "elementSelectionActive") as? Bool == true,
           inspector.responds(to: Selector(("toggleElementSelection"))) {
            _ = inspector.perform(Selector(("toggleElementSelection")))
        }
        _ = inspector.perform(NSSelectorFromString("hide"))
    }

    package static func show(_ web: WKWebView?)        { web.map { call($0, "show") } }
    package static func showConsole(_ web: WKWebView?) { web.map { call($0, "showConsole") } }

    /// True when the SPI is actually there, so the menu can disable itself rather than
    /// silently doing nothing.
    ///
    /// A `let`, not a computed property: answering it costs a whole WKWebView, and the
    /// command bar now asks on every keystroke while it builds its actions catalogue. The
    /// answer is a property of the OS this process is running on and cannot change under us.
    package static let available: Bool = WKWebView().responds(to: Selector(("_inspector")))
}

/// The handful of preferences that exist so far. ponytail: UserDefaults directly, no
/// settings window and no observable settings object until there is a screen to put it on.
@MainActor package enum Settings {
    /// The Chrome that Vane says it is, to sites and to the Chrome Web Store alike.
    nonisolated package static let chromeVersion = "151.0.0.0"
    package static let userAgents: [(name: String, value: String)] = [
        ("Safari (default)", safariUA),
        ("Chrome", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
            + "(KHTML, like Gecko) Chrome/\(chromeVersion) Safari/537.36"),
        ("Firefox", "Mozilla/5.0 (Macintosh; Intel Mac OS X 14.0; rv:135.0) Gecko/20100101 Firefox/135.0"),
        ("Safari — iPhone", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"),
    ]

    package static var userAgent: String {
        get { BrowserIdentity.resolve(UserDefaults.vane.string(forKey: "userAgent")) }
        set {
            // Persist the choice of default, rather than pinning a Safari version.
            UserDefaults.vane.set(newValue == safariUA ? "" : newValue, forKey: "userAgent")
            apply()
        }
    }

    /// Defaults on: this is a browser, and Chrome does not hide its dev tools either.
    package static var inspectorEnabled: Bool {
        get { UserDefaults.vane.object(forKey: "inspector") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "inspector"); apply() }
    }

    package static func apply() {
        ExtensionHost.applyUserAgent()
        for store in TabStore.all {
            // `everyTab`: the Spaces a window is keeping alive hold real web views too.
            for tab in store.everyTab {
                tab.existingWeb?.customUserAgent = userAgent
                DeveloperMode.apply(to: tab)
            }
        }
    }
}
