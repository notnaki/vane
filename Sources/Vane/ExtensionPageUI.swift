import AppKit
import WebKit
import VaneCore

/// Retained by the host while options or a popup is presented. Intercept file
/// selection and preserve the SDK's other UI/navigation delegate behavior.
@MainActor final class ExtensionPageUI: NSObject, WKUIDelegate, WKNavigationDelegate {
    weak var context: WKWebExtensionContext?
    // Objective-C capability queries can arrive outside actor isolation. These
    // immutable references are only queried for selectors there; callbacks run on main.
    nonisolated(unsafe) let originalUIDelegate: (any WKUIDelegate)?
    nonisolated(unsafe) let originalNavigationDelegate: (any WKNavigationDelegate)?
    private weak var web: WKWebView?
    var hasView: Bool { web != nil }
    private let requestID = UUID()
    private let isEnabled: () -> Bool
    private let openLink: (URL) -> Void
    private let saveFile: (WKDownload, WKWebView) -> Void
    private let didClose: (ExtensionPageUI) -> Void
    private var observers: [NSObjectProtocol] = []
    private weak var popover: NSPopover?
    private weak var window: NSWindow?
    private var dialog: (alert: StyledAlert, answer: @MainActor (Bool) -> Void)?
    private var dialogPolicy = PageDialogPolicy()

    init(web: WKWebView, context: WKWebExtensionContext, isEnabled: @escaping () -> Bool,
         openLink: @escaping (URL) -> Void,
         saveFile: @escaping (WKDownload, WKWebView) -> Void,
         didClose: @escaping (ExtensionPageUI) -> Void = { _ in }) {
        originalUIDelegate = web.uiDelegate
        originalNavigationDelegate = web.navigationDelegate
        self.web = web
        self.context = context
        self.isEnabled = isEnabled
        self.openLink = openLink
        self.saveFile = saveFile
        self.didClose = didClose
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || originalUIDelegate?.responds(to: selector) == true
            || originalNavigationDelegate?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if originalUIDelegate?.responds(to: selector) == true { return originalUIDelegate }
        if originalNavigationDelegate?.responds(to: selector) == true { return originalNavigationDelegate }
        return super.forwardingTarget(for: selector)
    }

    func observe(_ window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        observeClose(NSWindow.willCloseNotification, object: window)
    }

    private func observeClose(_ name: NSNotification.Name, object: AnyObject) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                SitePermissionPrompt.uncoveredAt = .now // a question under it starts its wait again
                guard let self else { return }
                self.invalidate()
                self.didClose(self)
            }
        })
    }

    func cancel() {
        FileUploads.cancel(tabID: requestID)
        guard let sheet = dialog?.alert.window else { return }
        endDialog(false)
        sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
        sheet.orderOut(nil)
    }

    func invalidate() {
        cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        popover = nil
        window = nil
        if web?.uiDelegate === self { web?.uiDelegate = originalUIDelegate }
        if web?.navigationDelegate === self { web?.navigationDelegate = originalNavigationDelegate }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        guard web === webView, isEnabled() else { completionHandler(nil); return }
        FileUploads.choose(parameters: parameters, id: requestID, web: webView,
            isCurrent: { [weak self, weak webView] in
                guard let self, let webView else { return false }
                return self.web === webView && self.isEnabled()
                    && (self.popover == nil || self.popover?.isShown == true)
            }, completion: completionHandler)
    }

    /// alert(), confirm() and prompt() as sheets, as a tab shows them (`PageDialogs`). WebKit's
    /// own popup delegate has none, and then confirm() is silently false. Answers exactly once.
    private func ask(_ message: String, _ frame: WKFrameInfo, cancellable: Bool = true, field: NSTextField? = nil,
                     answer: @escaping @MainActor (Bool) -> Void) {
        let host = frame.securityOrigin.host
        guard isEnabled(), dialog == nil, let context, let window = web?.window, window.isVisible,
              window.attachedSheet == nil, !dialogPolicy.isSuppressed(host) else { answer(false); return }
        let alert = StyledAlert()
        // Names the frame's own site, so an embedded page can't pass as the extension.
        let name = host.lowercased() == context.baseURL.host?.lowercased() ? context.webExtension.displayName ?? "This extension" : host
        alert.messageText = name.isEmpty ? "An embedded page says" : "\(name) says"
        alert.informativeText = PageDialogs.clipped(message)
        alert.symbol = cancellable ? (field == nil ? "questionmark.bubble" : "character.cursor.ibeam") : "text.bubble"
        alert.addButton(withTitle: "OK")
        if cancellable { alert.addButton(withTitle: "Cancel") }
        if let field {
            field.frame = CGRect(x: 0, y: 0, width: 280, height: 24)
            field.setAccessibilityLabel(alert.informativeText)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        if dialogPolicy.offersSuppression(host) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this page show more dialogs"
        }
        dialog = (alert, answer)
        alert.beginSheetModal(for: window) { [weak self] response in
            SitePermissionPrompt.uncoveredAt = .now
            self?.dialogPolicy.dismissed(host, suppress: alert.suppressionButton?.state == .on)
            self?.endDialog(response == .alertFirstButtonReturn)
        }
    }

    private func endDialog(_ accepted: Bool) {
        guard let answer = dialog?.answer else { return }
        dialog = nil
        answer(accepted)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        ask(message, frame, cancellable: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        ask(message, frame, answer: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        let field = NSTextField(string: WebAppRules.fieldText(defaultText))
        ask(prompt, frame, field: field) { accepted in completionHandler(accepted ? field.stringValue : nil) }
    }

    /// Whether the extension's own page asks, not a website in a frame of it.
    private func isOwn(_ action: WKNavigationAction) -> Bool {
        guard let host = context?.baseURL.host?.lowercased() else { return false }
        return (action.sourceFrame as WKFrameInfo?)?.securityOrigin.host.lowercased() == host
    }

    /// A plain `window.open` is a tab, as in Chrome: WebKit's delegate for an action popup
    /// opens a browser window for each. One that asks for a small window stays that delegate's;
    /// an options window has none, and WebKit drops the link. A website in a frame of an action
    /// popup opens either only behind a click, as it would in a tab.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let original = originalUIDelegate.flatMap {
            $0.responds(to: NSSelectorFromString("webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:")) ? $0 : nil
        }
        let own = isOwn(action), clicked = Popup.userInitiated(action)
        let small = Popup.placement(features: windowFeatures, userInitiated: true) == .window
        // A side panel's own delegate opens a website's as tabs already.
        if let original, own ? small : original is ExtensionSidePanel || small && clicked {
            return original.webView?(webView, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures)
        }
        guard isEnabled(), let url = action.request.url else { return nil }
        if own || original != nil && clicked && ["http", "https"].contains(url.scheme?.lowercased() ?? "") { openLink(url) }
        return nil
    }

    /// "Save and close" in an options window. A popup and a side panel close themselves.
    func webViewDidClose(_ webView: WKWebView) {
        if let original = originalUIDelegate, original.responds(to: NSSelectorFromString("webViewDidClose:")) {
            original.webViewDidClose?(webView)
        } else { webView.window?.close() }
    }

    /// "Export settings": a link with the download attribute is a file to save. No delegate
    /// under this one saves any, and allowed, it would load in place of the page.
    private func savesFile(_ action: WKNavigationAction) -> Bool {
        action.shouldPerformDownload && action.targetFrame != nil && isOwn(action)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        saveFile(download, webView)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if savesFile(action) { decisionHandler(.download); return }
        if action.targetFrame?.isMainFrame == true { cancel() }
        if let original = originalNavigationDelegate,
           original.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")) {
            original.webView?(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
        } else { decisionHandler(.allow) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if savesFile(action) {
            decisionHandler(.download, action.targetFrame?.isMainFrame == false ? WKWebpagePreferences() : preferences)
            return
        }
        // WebKit can defer starting navigation until the open-panel reply. Cancel at
        // policy admission and forward exactly one of the original policy variants.
        if action.targetFrame?.isMainFrame == true { cancel() }
        if let original = originalNavigationDelegate,
           original.responds(to: #selector(WKNavigationDelegate.webView(_:decidePolicyFor:preferences:decisionHandler:))) {
            original.webView?(webView, decidePolicyFor: action, preferences: preferences, decisionHandler: decisionHandler)
        } else if let original = originalNavigationDelegate,
                  original.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")) {
            let preferences = action.targetFrame?.isMainFrame == false ? WKWebpagePreferences() : preferences
            original.webView?(webView, decidePolicyFor: action) { decisionHandler($0, preferences) }
        } else {
            // The extension pages' default preferences carry Vane's user agent, and WebKit
            // raises when a subframe's decision hands a custom one back.
            decisionHandler(.allow, action.targetFrame?.isMainFrame == false ? WKWebpagePreferences() : preferences)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        cancel()
        originalNavigationDelegate?.webView?(webView, didStartProvisionalNavigation: navigation)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        cancel()
        originalNavigationDelegate?.webView?(webView, didCommit: navigation)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        cancel()
        originalNavigationDelegate?.webViewWebContentProcessDidTerminate?(webView)
    }

    isolated deinit {
        cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}
