import AppKit
import WebKit
import vane

/// The store page's "Add to Vane" button: its message, checked against the page it came
/// from, starts the store install and reviews it while that page is still in front.
extension ChromeWebStorePage {
    static func authorizedSource(id: String, frameURL: URL?, currentURL: URL?, mainFrame: Bool, privateTab: Bool) -> ChromeWebStore? {
        guard mainFrame, !privateTab, let frameURL, let currentURL,
              let frame = try? ChromeWebStore(input: frameURL.absoluteString),
              let current = try? ChromeWebStore(input: currentURL.absoluteString),
              frame.id == id, current.id == id else { return nil }
        return current
    }

    static func canReview(tab: Tab, web: WKWebView, document: URL?) -> Bool {
        tab.existingWeb === web && !tab.isPrivate && !tab.suspended && web.url == document
            && web.window?.isKeyWindow == true && !web.isHiddenOrHasHiddenAncestor
            && TabStore.all.contains { $0.active === tab && $0.profileVisible }
    }

    static func receive(_ message: WKScriptMessage, tab: Tab) {
        guard let id = message.body as? String, let web = tab.existingWeb,
              message.webView === web, message.frameInfo.securityOrigin.protocol == "https",
              message.frameInfo.securityOrigin.host == "chromewebstore.google.com",
              let source = authorizedSource(id: id, frameURL: message.frameInfo.request.url, currentURL: web.url,
                  mainFrame: message.frameInfo.isMainFrame, privateTab: tab.isPrivate) else { return }
        let host = ExtensionHost.host(for: tab.profileID)
        let document = web.url
        Task { [weak tab, weak web] in
            var result = "cancelled"
            do {
                let accepted = try await host.installStore(source, review: { [weak tab, weak web] review in
                    guard let tab, let web, canReview(tab: tab, web: web, document: document) else { return false }
                    return ExtensionConsent.ask(review)
                })
                result = accepted || host.entries.contains(where: { $0.storeID == id }) ? "added" : "cancelled"
            } catch is CancellationError { }
            catch {
                result = "error"
                if let tab, let web, tab.existingWeb === web, web.url == document {
                    ExtensionHooks.showDetails(error.localizedDescription, "Could not install extension")
                }
            }
            guard let tab, let web, tab.existingWeb === web, web.url == document else { return }
            _ = try? await web.callAsyncJavaScript("globalThis.__vaneStoreComplete?.(id, result)",
                arguments: ["id": id, "result": result], in: nil, contentWorld: world)
        }
    }
}
