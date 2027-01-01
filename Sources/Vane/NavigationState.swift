import AppKit
import WebKit

/// Per-tab navigation ownership. URLs are not document identities: a reload, a form
/// response and an error page can all have the same URL and different lifetimes.
@MainActor final class NavigationState {
    var active: WKNavigation?
    private let retired = NSHashTable<WKNavigation>.weakObjects()
    var finished = true
    var simulated: WKNavigation?
    let simulatedItems = NSHashTable<WKBackForwardListItem>.weakObjects()
    var lastHistoryURL: URL?
    var restoringHistory = false
    var receivedResponse = false
    private struct PDFTitleResponse {
        let navigation: WKNavigation
        let url: URL
        let filename: String
    }
    private var pendingPDFTitle: PDFTitleResponse?
    private var committedPDFTitle: (url: URL, filename: String)?
    private var generation = UUID()
    var policyGeneration: UUID { generation }
    private var prompt: NSAlert?
    private weak var promptWindow: NSWindow?
    /// "Send this form again?", while it is up.
    var resubmission: (NSAlert, NSWindow)? { prompt.flatMap { alert in promptWindow.map { (alert, $0) } } }
    private var pendingStatus: Int?
    private(set) var status: Int?

    func isRetired(_ navigation: WKNavigation) -> Bool { retired.contains(navigation) }

    func accepts(_ navigation: WKNavigation?) -> Bool {
        guard let navigation else { return false }
        return active === navigation && !finished
    }

    /// Claim commands before WebKit has delivered their start callback. Redirect policy
    /// actions carry the same identity and must not retire their own navigation.
    @discardableResult func expect(_ navigation: WKNavigation?) -> Bool {
        guard let navigation, !retired.contains(navigation), active !== navigation else { return false }
        if let active { retired.add(active) }
        cancelPrompt()
        active = navigation
        finished = false
        receivedResponse = false
        pendingPDFTitle = nil
        return true
    }

    func begin(_ navigation: WKNavigation?) -> Bool {
        guard let navigation, !retired.contains(navigation) else { return false }
        if active === navigation { return !finished }
        return expect(navigation)
    }

    func invalidate(preservingDocument: Bool = false) {
        if let active { retired.add(active) }
        cancelPrompt()
        active = nil
        finished = true
        pendingPDFTitle = nil
        if !preservingDocument { committedPDFTitle = nil }
    }

    /// Response metadata is provisional until this exact navigation commits its final URL.
    func receiveDocumentResponse(_ response: URLResponse, navigation: WKNavigation?) {
        guard let navigation, accepts(navigation) else { return }
        pendingPDFTitle = nil
        pendingStatus = (response as? HTTPURLResponse)?.statusCode
        guard let url = response.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              response.mimeType?.lowercased() == "application/pdf",
              let filename = response.suggestedFilename,
              !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingPDFTitle = PDFTitleResponse(navigation: navigation, url: url, filename: filename)
    }

    func commitDocumentResponse(_ navigation: WKNavigation?, at url: URL?) {
        guard let navigation, accepts(navigation) else { return }
        let response = pendingPDFTitle
        pendingPDFTitle = nil
        status = pendingStatus
        pendingStatus = nil
        // A new document replaces the old response even when its URL is unchanged.
        committedPDFTitle = nil
        guard let response, let url, response.navigation === navigation,
              Self.sameResponseDocument(response.url, url) else { return }
        committedPDFTitle = (url, response.filename)
    }

    func suggestedFilename(for url: URL?) -> String? {
        guard let url, let committedPDFTitle,
              Self.sameResponseDocument(committedPDFTitle.url, url) else { return nil }
        return committedPDFTitle.filename
    }

    private static func sameResponseDocument(_ first: URL, _ second: URL) -> Bool {
        var a = URLComponents(url: first, resolvingAgainstBaseURL: false)
        var b = URLComponents(url: second, resolvingAgainstBaseURL: false)
        a?.fragment = nil; b?.fragment = nil
        return a != nil && a == b
    }

    func cancelPrompt() {
        generation = UUID()
        if let prompt, let window = promptWindow {
            window.endSheet(prompt.window, returnCode: .abort)
        }
        prompt = nil
        promptWindow = nil
    }

    static func needsResubmissionConsent(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .formResubmitted { return true }
        // macOS 27 reports POST reloads as .reload rather than .formResubmitted.
        let method = action.request.httpMethod?.uppercased() ?? "GET"
        return [.reload, .backForward].contains(action.navigationType)
            && !["GET", "HEAD"].contains(method)
            // Back looks in the cache first and sends nothing; not there, WebKit asks again as .formResubmitted.
            && action.request.cachePolicy != .returnCacheDataDontLoad
    }

    /// The input a "Send this form again?" was cancelled with: a page calling `reload()` or
    /// `history.back()` again gets no sheet until you click or type.
    private var resubmissionRefusedAt: TimeInterval?

    func confirmResubmission(tab: Tab, web: WKWebView, requestGeneration: UUID, to url: URL? = nil) async -> Bool {
        guard generation == requestGeneration, prompt == nil, tab.existingWeb === web, let window = web.window,
              !web.isOutOfSight, window.attachedSheet == nil,
              resubmissionRefusedAt != AutoDownloads.lastInput else { return false }
        let generation = requestGeneration
        let presentation = tab.presentationGeneration
        let alert = NSAlert()
        // Where the form goes: a page's `history.back()` can land on another site's form.
        let site = url.flatMap { SitePermissions.Scope(url: $0, profileID: tab.profileID)?.origin }
        alert.messageText = site.map { "Send this form to \($0) again?" } ?? "Send this form again?"
        alert.informativeText = "This page was created by submitting a form. Continuing will send the form again and may repeat a purchase or another action."
        alert.addButton(withTitle: "Cancel")
        let send = alert.addButton(withTitle: "Send Again")
        send.keyEquivalent = ""
        // A page can raise this without a click: not clickable until it has been up a moment.
        SitePermissionPrompt.hold(send)
        prompt = alert
        promptWindow = window
        let answer = await alert.beginSheetModal(for: window)
        if prompt === alert { prompt = nil; promptWindow = nil }
        if answer == .alertFirstButtonReturn { resubmissionRefusedAt = AutoDownloads.lastInput }
        return answer == .alertSecondButtonReturn && self.generation == generation
            && tab.presentationGeneration == presentation && tab.existingWeb === web
            && web.window === window && !web.isOutOfSight
    }
}
