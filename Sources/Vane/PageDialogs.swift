import AppKit
import WebKit

/// What a tab remembers about page dialogs. Sheets block their window, so a page that
/// keeps calling alert() could otherwise lock the user out of it.
///
/// ponytail: suppression lasts until the tab closes, rather than ending on navigation, so
/// a page can't escape it by reloading. Ceiling: a site stays silenced in that tab.
package struct PageDialogPolicy {
    private static let repeatInterval: Duration = .seconds(10)
    private var suppressed: Set<String> = []
    private var lastDismissed: [String: ContinuousClock.Instant] = [:]
    package init() {}

    package func isSuppressed(_ site: String) -> Bool { suppressed.contains(site) }

    package func offersSuppression(_ site: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let last = lastDismissed[site] else { return false }
        return now - last < Self.repeatInterval
    }

    package mutating func dismissed(_ site: String, suppress: Bool, now: ContinuousClock.Instant = .now) {
        lastDismissed[site] = now
        if suppress { suppressed.insert(site) }
    }
}

/// alert(), confirm() and prompt() as sheets on the requesting tab's window. WebKit answers
/// all three on its own when a delegate doesn't, so confirm() would silently be false.
/// The sheets themselves are VaneTools' `PageDialogSheets`, reached through `ToolsHooks`
/// once per page dialog (and on navigation or teardown), never per frame.
@MainActor package enum PageDialogs {
    private static let maxMessageCharacters = 1024
    private static let maxMessageLines = 24

    /// Long enough to read, but short enough that a page can't push the buttons off screen.
    package static func clipped(_ message: String) -> String {
        let lines = message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let kept = lines.prefix(maxMessageLines).joined(separator: "\n")
        let clipped = String(kept.prefix(maxMessageCharacters))
        return clipped.count < message.count ? clipped + "…" : message
    }

    package static func sourceLabel(host: String, mainFrame: Bool, topLevelURL: URL?, profileID: UUID) -> String {
        guard mainFrame else {
            let origin = SitePermissions.Scope(url: topLevelURL, profileID: profileID)?.origin
            return origin.map { "An embedded page on “\($0)” says" } ?? "An embedded page says"
        }
        return host.isEmpty ? "A page with an opaque origin says" : "\(host) says"
    }

    /// Calls back exactly once. It answers false without a sheet when the tab can't show
    /// one, such as a tab in the background or a window already showing a sheet.
    static func present(message: String, frame: WKFrameInfo, tab: Tab, web: WKWebView,
                        cancellable: Bool, field: NSTextField? = nil,
                        completion: @escaping @MainActor (Bool) -> Void) {
        ToolsHooks.presentPageDialog(message, frame, tab, web, cancellable, field, completion)
    }

    /// Resolves WebKit once when navigation, teardown or a closing window ends the dialog.
    /// `moved`: by a navigation.
    static func cancel(tabID: UUID, moved: Bool = false) { ToolsHooks.cancelPageDialog(tabID, moved) }
}

extension Tab {
    /// WebKit has no public delegate call for `window.print()`, and without one it does nothing.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func printFrame(_ webView: WKWebView, frame: AnyObject, firstPage: CGSize,
                    completionHandler: @escaping @MainActor () -> Void) {
        ToolsHooks.printFrame(self, webView, frame, completionHandler)
    }

    package func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        PageDialogs.present(message: message, frame: frame, tab: self, web: webView,
                            cancellable: false) { _ in completionHandler() }
    }

    package func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        PageDialogs.present(message: message, frame: frame, tab: self, web: webView,
                            cancellable: true, completion: completionHandler)
    }

    package func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        let field = NSTextField(string: defaultText ?? "")
        PageDialogs.present(message: prompt, frame: frame, tab: self, web: webView,
                            cancellable: true, field: field) { accepted in
            completionHandler(accepted ? field.stringValue : nil)
        }
    }
}
