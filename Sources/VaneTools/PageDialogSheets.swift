import AppKit
import WebKit
import vane

/// The sheets behind vane's `PageDialogs`: alert(), confirm() and prompt() on the requesting
/// tab's window. Reached through `ToolsHooks` once per page dialog, never per frame.
@MainActor package enum PageDialogSheets {
    private static let promptFieldSize = CGSize(width: 280, height: 24)

    @MainActor private final class Pending {
        let alert = StyledAlert()
        weak var window: NSWindow?
        let completion: @MainActor (Bool) -> Void
        var closeObserver: NSObjectProtocol?

        init(window: NSWindow, completion: @escaping @MainActor (Bool) -> Void) {
            self.window = window; self.completion = completion
        }

        func stopObserving() {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
        }
    }
    private static var pending: [UUID: Pending] = [:]

    /// Calls back exactly once. It answers false without a sheet when the tab can't show
    /// one, such as a tab in the background or a window already showing a sheet.
    static func present(message: String, frame: WKFrameInfo, tab: Tab, web: WKWebView,
                        cancellable: Bool, field: NSTextField? = nil,
                        completion: @escaping @MainActor (Bool) -> Void) {
        let site = frame.securityOrigin.host
        guard tab.existingWeb === web, let window = web.window, window.isVisible,
              !web.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil,
              pending[tab.id] == nil, !tab.dialogPolicy.isSuppressed(site) else {
            completion(false); return
        }
        let request = Pending(window: window, completion: completion)
        let alert = request.alert
        // Names the frame's own site, so an embedded frame can't pass as the page around it.
        alert.messageText = PageDialogs.sourceLabel(host: site, mainFrame: frame.isMainFrame,
            topLevelURL: web.backForwardList.currentItem?.url ?? web.url, profileID: tab.profileID)
        alert.informativeText = PageDialogs.clipped(message)
        alert.symbol = cancellable ? (field == nil ? "questionmark.bubble" : "character.cursor.ibeam") : "text.bubble"
        alert.addButton(withTitle: "OK")
        if cancellable { alert.addButton(withTitle: "Cancel") }
        if let field {
            field.frame = CGRect(origin: .zero, size: promptFieldSize)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        if tab.dialogPolicy.offersSuppression(site) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this site show more dialogs in this tab"
        }
        pending[tab.id] = request
        let id = tab.id
        request.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                Task { @MainActor in
                    if pending[id] === request { cancel(tabID: id) }
                }
            }
        alert.beginSheetModal(for: window) { [weak tab] response in
            guard pending[id] === request else { return }
            pending.removeValue(forKey: id)
            request.stopObserving()
            tab?.dialogPolicy.dismissed(site, suppress: alert.suppressionButton?.state == .on)
            completion(response == .alertFirstButtonReturn)
        }
    }

    /// Answers the page dialog showing for a tab, as its OK or Cancel would; `text` fills a
    /// prompt() first. Only a page dialog: false when the tab has none up.
    package static func answer(tabID: UUID, accept: Bool, text: String?) -> Bool {
        guard let request = pending[tabID], let window = request.window else { return false }
        if let text, let field = request.alert.accessoryView as? NSTextField { field.stringValue = text }
        window.endSheet(request.alert.window, returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        return true
    }

    /// Whether a page dialog is up in the tab, waiting for an answer.
    package static func showing(tabID: UUID) -> Bool { pending[tabID] != nil }

    /// Resolves WebKit once when navigation, teardown or a closing window ends the dialog.
    static func cancel(tabID: UUID) {
        guard let request = pending.removeValue(forKey: tabID) else { return }
        request.stopObserving()
        request.window?.endSheet(request.alert.window, returnCode: .abort)
        request.alert.window.orderOut(nil)
        request.completion(false)
    }
}
