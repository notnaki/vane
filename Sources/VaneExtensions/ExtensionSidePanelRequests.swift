import AppKit
import WebKit
import vane

extension ExtensionSidePanelAPI {
    package enum Operation: String { case setOptions, open, close, setPanelBehavior }

    package struct Request: Equatable {
        let operation: Operation
        var options = Options()
        /// The calling page's own report of a user gesture; only `open` reads it.
        var gesture = false

        /// Only the owning extension's bridge URL is a request; anything else is a tab.
        nonisolated init?(_ url: URL?, base: URL) {
            guard let url, url.scheme == base.scheme, url.host == base.host, url.port == base.port,
                  url.path == bridgePath,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard let operation = value("op").flatMap(Operation.init) else { return nil }
            self.operation = operation
            options = Options(path: value("path"), enabled: value("enabled").flatMap(Bool.init))
            gesture = value("gesture") == "true"
        }
    }
}

/// `chrome.sidePanel`'s requests over the bridge. The panels themselves, their options and
/// the dock that draws them stay in `vane`.
extension ExtensionHost {
    /// `sidePanel.open()` answers a user gesture, as in Chrome: the extension's button or
    /// shortcut a moment ago, a click in the calling extension page, WebKit's own record
    /// for the tab, or a real click in the target's key window a moment ago. The last is
    /// Chrome's documented pattern: a button in the page messages the worker, which opens
    /// the panel for `sender.tab.id`.
    // ponytail: advisory, not a security boundary. Any context of the extension can forge
    // the reported click (it is the caller's own `navigator.userActivation`, sent over the
    // bridge), any click in the window counts for every extension, and WebKit's
    // `hasActiveUserGesture(in:)` stays true until the tab navigates. The gate only keeps
    // a panel from opening out of nowhere; the worst a forgery does is show the
    // extension's own page in a panel the header closes. A host-observed gesture token
    // per call is the upgrade if that ever matters.
    func hasSidePanelGesture(_ context: WKWebExtensionContext, tab: Tab?, in store: TabStore,
                                     reported: Bool) -> Bool {
        if reported { return true }
        if let last = sidePanelGestures[ObjectIdentifier(context)], .now - last < .seconds(5) { return true }
        if store.window?.isKeyWindow == true, secondsSinceClick() < 5 { return true }
        return shim(tab).map { context.hasActiveUserGesture(in: $0) } ?? false
    }

    func perform(_ request: ExtensionSidePanelAPI.Request, tab: Tab?, store: TabStore?,
                         for context: WKWebExtensionContext) throws {
        guard ExtensionSidePanelAPI.declared(context.webExtension.manifest) else {
            throw Failure("This extension has not requested the sidePanel permission.")
        }
        let target = tab.flatMap { self.store(holding: $0) } ?? store
        switch request.operation {
        case .setPanelBehavior:
            if request.options.enabled == true { sidePanelsOnAction.insert(ObjectIdentifier(context)) }
            else { sidePanelsOnAction.remove(ObjectIdentifier(context)) }
            ExtensionStartup.update(owner: context.uniqueIdentifier, profileID: profileID) { $0.panelOnAction = request.options.enabled == true }
        case .setOptions:
            let key = ActionKey(context, tab)
            var options = sidePanelOptions[key] ?? .init()
            if let path = request.options.path { options.path = path }
            if let enabled = request.options.enabled { options.enabled = enabled }
            sidePanelOptions[key] = options
            // An open panel follows its options: a disabled one closes, a new path loads.
            for panel in sidePanels where panel.context === context && (tab == nil || panel.tabID == tab?.id) {
                let current = sidePanelPage(context, tab: panel.tab)
                if !current.enabled { closeSidePanel(panel) }
                else if let url = current.url, url != panel.page {
                    panel.page = url
                    panel.web.load(URLRequest(url: url))
                }
            }
        case .open:
            guard let target else { throw Failure("sidePanel.open() needs the tabId or windowId of an open window.") }
            guard hasSidePanelGesture(context, tab: tab ?? target.tabs.first { $0.id == target.current },
                                      in: target, reported: request.gesture) else {
                throw Failure("sidePanel.open() may only be called in response to a user gesture.")
            }
            try openSidePanel(context, tab: tab, in: target)
        case .close:
            for panel in sidePanels where panel.context === context && (target == nil || panel.store === target)
                && (panel.tabID == nil || tab == nil || panel.tabID == tab?.id) { closeSidePanel(panel) }
        }
    }
}
