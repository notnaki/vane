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
        /// "Leave this page?" about a close or a quit, whatever page the tab has by then.
        let closing: Bool
        var closeObserver: NSObjectProtocol?

        init(window: NSWindow, closing: Bool = false, completion: @escaping @MainActor (Bool) -> Void) {
            self.window = window; self.closing = closing; self.completion = completion
        }

        func stopObserving() {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
        }
    }
    private static var pending: [UUID: Pending] = [:]

    /// A page's dialog that came while its window was asking something else: shown once that is
    /// over, never answered "no" for the user. One per tab, as a page asks one thing at a time.
    private struct Queued { let message: String; let completion: @MainActor (Bool) -> Void; let turn: Task<Void, Never> }
    private static var queued: [UUID: Queued] = [:]

    private static func queue(_ tab: Tab, behind window: NSWindow, _ message: String, completion: @escaping @MainActor (Bool) -> Void,
                              show: @escaping @MainActor () -> Void) {
        // Looked at, not told: the notification that a sheet ended can have come already, while the
        // sheet is still going, and a page that missed it would wait for good.
        let turn = Task { @MainActor [weak window, id = tab.id] in
            while window?.attachedSheet != nil { guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return } }
            if queued.removeValue(forKey: id) != nil { show() }
        }
        queued[tab.id] = Queued(message: message, completion: completion, turn: turn)
    }

    /// Calls back exactly once. It answers false without a sheet when the tab can't show
    /// one, such as a tab in the background, and waits for a window already showing a sheet.
    /// `waited`: it comes up on its own after another, so its OK isn't ready at once for a
    /// click or Return meant for that one.
    static func present(message: String, frame: WKFrameInfo, tab: Tab, web: WKWebView,
                        cancellable: Bool, field: NSTextField? = nil, waited: Bool = false,
                        completion: @escaping @MainActor (Bool) -> Void) {
        let site = frame.securityOrigin.host
        guard tab.existingWeb === web, let window = web.window, window.isVisible,
              !web.isOutOfSight, queued[tab.id] == nil,
              pending[tab.id] == nil, !tab.dialogPolicy.isSuppressed(site) else {
            completion(false); return
        }
        guard window.attachedSheet == nil else {
            queue(tab, behind: window, message, completion: completion) { [weak tab, weak web] in
                guard let tab, let web else { completion(false); return }
                present(message: message, frame: frame, tab: tab, web: web, cancellable: cancellable, field: field, waited: true, completion: completion)
            }
            return
        }
        let request = Pending(window: window, completion: completion)
        let alert = request.alert
        // Names the frame's own site, so an embedded frame can't pass as the page around it.
        alert.messageText = PageDialogs.sourceLabel(host: site, mainFrame: frame.isMainFrame,
            topLevelURL: web.backForwardList.currentItem?.url ?? web.url, profileID: tab.profileID)
        alert.informativeText = PageDialogs.clipped(message)
        alert.symbol = cancellable ? (field == nil ? "questionmark.bubble" : "character.cursor.ibeam") : "text.bubble"
        let ok = alert.addButton(withTitle: "OK")
        if waited { SitePermissionPrompt.hold(ok) }
        if cancellable { alert.addButton(withTitle: "Cancel") }
        if let field {
            field.frame = CGRect(origin: .zero, size: promptFieldSize)
            field.setAccessibilityLabel(alert.informativeText)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        if tab.dialogPolicy.offersSuppression(site) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this site show more dialogs in this tab"
        }
        show(request, for: tab, site: site)
    }

    private static func show(_ request: Pending, for tab: Tab, site: String?) {
        guard let window = request.window else { return }
        let alert = request.alert
        pending[tab.id] = request
        let id = tab.id
        request.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                Task { @MainActor in
                    if pending[id] === request { cancel(tabID: id) }
                }
            }
        alert.beginSheetModal(for: window) { [weak tab] response in
            SitePermissionPrompt.uncoveredAt = .now
            guard pending[id] === request else { return }
            pending.removeValue(forKey: id)
            request.stopObserving()
            if let site { tab?.dialogPolicy.dismissed(site, suppress: alert.suppressionButton?.state == .on) }
            request.completion(response == .alertFirstButtonReturn)
        }
    }

    /// "Leave this page?", in the browser's own words: a page chooses that it is asked, never
    /// what it says. True leaves. See `LeavePrompt`.
    static func askToLeave(_ tab: Tab, names: [String?], navigating: Bool,
                           completion: @escaping @MainActor (Bool) -> Void) {
        // Nowhere to ask it: the page goes, as every page did before Vane asked.
        guard let window = navigating ? tab.existingWeb?.window : LeavePrompt.bringForward(tab),
              !navigating || window.isVisible else { completion(true); return }
        // Something is being asked already, so nothing can be answered here. Lose nothing: a page
        // moving on waits for it, and a tab stays open.
        guard pending[tab.id] == nil, queued[tab.id] == nil, navigating || window.attachedSheet == nil else { completion(false); return }
        guard window.attachedSheet == nil else {
            queue(tab, behind: window, "Leave this page?", completion: completion) { [weak tab] in
                guard let tab else { completion(false); return }
                askToLeave(tab, names: names, navigating: navigating, completion: completion)
            }
            return
        }
        // Only a page moving on by itself can keep asking; closing a tab always asks.
        let site = navigating ? "leave " + (tab.currentURL?.host() ?? "") : nil   // apart from its alerts
        if let site, tab.dialogPolicy.isSuppressed(site) { completion(true); return }
        let request = Pending(window: window, closing: !navigating, completion: completion)
        let alert = request.alert
        // Over a sheet AppKit turns a logout down by itself, unless the sheet says otherwise.
        alert.window.preventsApplicationTerminationWhenModal = false
        alert.messageText = names.count == 1 ? "Leave this page?" : "Leave \(names.count) pages?"
        alert.informativeText = leaveText(names)
        alert.symbol = "pencil.and.outline"
        let leave = alert.addButton(withTitle: "Leave")
        alert.addButton(withTitle: "Stay").keyEquivalent = "\u{1b}"
        if navigating {
            // It can come up while the user is typing in the page: not Return's until seen.
            SitePermissionPrompt.hold(leave)
        }
        if let site, tab.dialogPolicy.offersSuppression(site) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this site ask again in this tab"
        }
        show(request, for: tab, site: site)
    }

    static func leaveText(_ names: [String?]) -> String {
        let shown = names.compactMap { $0 }.prefix(4).map { "“\(PageDialogs.clipped(String($0.prefix(60))))”" }
        let others = names.count - shown.count
        guard !shown.isEmpty else { return "Changes you made may not be saved." }
        let list = shown + (others > 0 ? ["\(others) more"] : [])
        return "Changes you made on \(list.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) may not be saved."
    }

    /// Answers the page dialog showing for a tab, as its OK or Cancel would; `text` fills a
    /// prompt() first. Only a page dialog: false when the tab has none up.
    package static func answer(tabID: UUID, accept: Bool, text: String?) -> Bool {
        guard let request = pending[tabID], let window = request.window else { return false }
        if let text, let field = request.alert.accessoryView as? NSTextField { field.stringValue = text }
        window.endSheet(request.alert.window, returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        return true
    }

    /// Whether a page dialog is up in the tab, or waiting to be: the page runs no script until it is answered.
    package static func showing(tabID: UUID) -> Bool { pending[tabID] != nil || queued[tabID] != nil }

    /// What it asks, and its buttons; `waits` when another question is in front of it.
    package static func question(tabID: UUID) -> (title: String, message: String, buttons: [String], takesText: Bool, waits: Bool)? {
        if let held = queued[tabID] { return (PageDialogs.clipped(held.message), "", [], false, true) }
        return pending[tabID].map { ($0.alert.messageText, $0.alert.informativeText, $0.alert.buttons.map(\.title), $0.alert.accessoryView is NSTextField, false) }
    }

    /// Resolves WebKit once when navigation, teardown or a closing window ends the dialog.
    /// `moved`: a navigation, which leaves a question about closing up. A page that reloads
    /// itself each time it is asked would otherwise answer Stay, and never close.
    static func cancel(tabID: UUID, moved: Bool = false) {
        if let held = queued.removeValue(forKey: tabID) {
            held.turn.cancel()
            held.completion(false)
        }
        guard let request = pending[tabID], !(moved && request.closing) else { return }
        pending.removeValue(forKey: tabID)
        request.stopObserving()
        request.window?.endSheet(request.alert.window, returnCode: .abort)
        request.alert.window.orderOut(nil)
        request.completion(false)
    }
}
