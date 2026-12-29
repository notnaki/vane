import AVFoundation
import SwiftUI
import WebKit
import VisionKit
import QuickLook

/// Per-site page settings Safari keeps too: text size and desktop mode, by host.
enum SitePrefs {
    static let zoomSteps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 3]
    static func zoom(_ url: URL) -> CGFloat {
        (UserDefaults.standard.dictionary(forKey: "pageZoom")?[url.host() ?? ""] as? Double).map { CGFloat($0) } ?? 1
    }
    static func setZoom(_ zoom: CGFloat, for url: URL) {
        var all = UserDefaults.standard.dictionary(forKey: "pageZoom") ?? [:]
        all[url.host() ?? ""] = zoom == 1 ? nil : Double(zoom)
        UserDefaults.standard.set(all, forKey: "pageZoom")
    }
    /// The next size along, smaller or larger; nil is back to 100%.
    nonisolated static func zoom(from current: CGFloat, step: Int?) -> CGFloat {
        guard let step else { return 1 }
        let index = zoomSteps.firstIndex { $0 >= current - 0.001 } ?? 3
        return zoomSteps[max(0, min(zoomSteps.count - 1, index + step))]
    }
    /// Kept: a world nothing holds is made anew for the next call, without what it had.
    @MainActor private static let world = WKContentWorld.world(name: "vane")
    /// Text only where the page allows it, as the aA menu promises: pages with a mobile viewport ignore `pageZoom`.
    @MainActor static func applyZoom(_ zoom: CGFloat, to web: WKWebView) {
        // Unset at 100%, which is the page's own size: a page brought back by Back still has the last one.
        let size = "\(Int((zoom * 100).rounded()))%"
        // An iPad's desktop pages ignore the percentage and undo a zoom's effect on text unless adjusting is off.
        // ponytail: whatever is `100vw` wide then runs past the edge; `pageZoom` would not, but its text does not wrap.
        let desktop = UIDevice.current.userInterfaceIdiom == .pad ? "navigator.platform === 'MacIntel'" : "false"
        let style = zoom == 1 ? "''" : """
            \(desktop) ? ':root { zoom: \(size) !important; -webkit-text-size-adjust: none !important }'
                : ':root { -webkit-text-size-adjust: \(size) !important }'
            """
        // A style sheet of Vane's own, from Vane's own world: nothing on the page changes.
        web.evaluateJavaScript("""
            { const style = \(style)
              if (style || globalThis.vaneTextSize) {
                globalThis.vaneTextSize ??= new CSSStyleSheet();
                vaneTextSize.replaceSync(style);
                if (!document.adoptedStyleSheets.includes(vaneTextSize)) document.adoptedStyleSheets.push(vaneTextSize);
              } }
            """, in: nil, in: world)
    }
    /// The site you asked for: desktop, mobile, or nil for whichever this device gets by itself.
    static func desktop(_ url: URL) -> Bool? {
        let site = Self.site(url.host() ?? "")
        func has(_ key: String) -> Bool { UserDefaults.standard.stringArray(forKey: key)?.contains { Self.site($0) == site } == true }
        return has("desktopSites") ? true : has("mobileSites") ? false : nil
    }
    /// `m.facebook.com` sends a desktop browser to `www.facebook.com`, which sends a phone back:
    /// one choice for both, or the two go round for good.
    nonisolated static func site(_ host: String) -> String {
        let labels = host.lowercased().split(separator: ".")
        return (labels.dropLast(2).filter { !["www", "m", "mobile"].contains($0) } + labels.suffix(2)).joined(separator: ".")
    }
    static func setDesktop(_ on: Bool, for url: URL) {
        guard let host = url.host() else { return }
        let site = Self.site(host)
        for (key, member) in [("desktopSites", on), ("mobileSites", !on)] {
            var all = Set(UserDefaults.standard.stringArray(forKey: key) ?? []).filter { Self.site($0) != site }
            if member { all.insert(site) }
            UserDefaults.standard.set(all.sorted(), forKey: key)
        }
    }
    /// WebKit's `.recommended` is the desktop site on every iPad but the mini (744 or 768 points across).
    @MainActor static func desktopByDefault(_ web: WKWebView) -> Bool {
        guard web.traitCollection.userInterfaceIdiom == .pad, let screen = web.window?.screen.bounds else { return false }
        return min(screen.width, screen.height) > 768
    }
    /// Sites you chose to open over plain http, asked once per host.
    static func insecureAllowed(_ host: String) -> Bool { UserDefaults.standard.stringArray(forKey: "insecureSites")?.contains(host) == true }
    static func allowInsecure(_ host: String) {
        var all = Set(UserDefaults.standard.stringArray(forKey: "insecureSites") ?? [])
        all.insert(host)
        UserDefaults.standard.set(all.sorted(), forKey: "insecureSites")
    }
    /// Every list here names sites you visited, so clearing history clears them: text sizes and
    /// desktop or mobile choices go back to normal, and an http site asks again.
    static func forget() {
        for key in ["pageZoom", "desktopSites", "mobileSites", "insecureSites"] { UserDefaults.standard.removeObject(forKey: key) }
    }
    /// Addresses on your own network (a router, a printer, a dev server) load over http
    /// without asking: they rarely have certificates, and there's no one in between to warn about.
    nonisolated static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.contains(":") {
            // IPv6: loopback, link-local (fe80::/10) or unique local (fc00::/7) only.
            let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if host == "::1" { return true }
            guard !host.hasPrefix(":"), let first = UInt16(host.prefix { $0 != ":" }, radix: 16) else { return false }
            return first & 0xffc0 == 0xfe80 || first & 0xfe00 == 0xfc00
        }
        if host == "localhost" || !host.contains(".") || host.hasSuffix(".local") || host.hasSuffix(".localhost") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }
}

/// The tab's navigation delegate: files become downloads, a site's desktop mode and text size apply.
@MainActor final class PageDelegate: NSObject, WKNavigationDelegate {
    weak var tab: Tab?
    /// Schemes the page itself loads; any other link (mailto:, tel:, App Store…) goes to its app once you say so.
    static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "javascript", "file"]
    /// WebKit's "allow without trying app links", as Firefox for iOS uses: a tapped YouTube or
    /// Reddit link stays in Vane, as it did before the tab had a navigation delegate.
    private static let allowHere = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2)!

    enum AppLink: Equatable { case ask, cancel }

    /// The questions a page can raise (open another app, download). One at a time, and once
    /// you cancel one, the page asks nothing more until it commits a new page or you tap:
    /// a page that keeps asking would otherwise stack alerts you can only cancel one by one.
    struct Questions: Equatable {
        private(set) var showing = false
        private(set) var hushed = false
        func wouldAsk(tapped: Bool) -> Bool { !showing && (tapped || !hushed) }
        mutating func mayAsk(tapped: Bool) -> Bool {
            guard wouldAsk(tapped: tapped) else { return false }
            showing = true
            return true
        }
        mutating func answered(yes: Bool) { showing = false; hushed = !yes }
        /// One the hush isn't about (alert(), a sign-in) is done: a page can't lift the hush with an alert().
        mutating func closed() { showing = false }
        mutating func committed() { hushed = false }
    }
    private var questions = Questions()
    /// You opened the network's login page and this tab hasn't committed since: its redirects lead there.
    private var portalChain = false
    /// The site whose https load failed before the login page: it never comes back over http unasked.
    private var portalAvoid: String?
    /// A plain http address is tried over https first, as on the Mac and in Safari: most sites an old
    /// link leads to have it. Where the try goes, and the sites tried since a page last came.
    struct Upgrade: Equatable { var to: URL; var hosts: Set<String> }
    private var upgrade: Upgrade?
    /// Nil when only asking is left: that site sends https back to http, or it is a form, which can't be sent again.
    nonisolated static func upgrade(_ request: URLRequest, after tried: Upgrade?) -> Upgrade? {
        guard request.httpMethod ?? "GET" == "GET", let url = request.url, let host = url.host()?.lowercased(),
              tried?.hosts.contains(host) != true,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "https"
        if parts.port == 80 { parts.port = nil }
        guard let to = parts.url else { return nil }
        return Upgrade(to: to, hosts: (tried?.hosts ?? []).union([host]))
    }
    /// Main-frame loads started, so a late answer acts only on the load it was about.
    private var loads = 0
    /// The main-frame load on its way: a late end of the one before it doesn't end this one.
    private var started: WKNavigation?
    /// Where that load said it was going when it started.
    private var address: URL?
    /// Sites whose dialogs you turned off, until the tab closes, and when the last one closed.
    private var silenced: Set<String> = []
    private var lastDialog = Date.distantPast
    /// Sites whose sign-in you cancelled, until you go somewhere yourself.
    private var declined: Set<String> = []
    /// The page load under way began with a tap (or in the address bar), so a download it turns into asks even after a Cancel.
    private(set) var tapped = false
    /// The same for the last load in a frame: many sites download through a hidden one.
    private(set) var frameTapped = false
    /// Another app only opens once you say so, as in Safari's "Open in …?". A tap always gets
    /// the question, even after a Cancel; a page sending itself there (a script, a redirect)
    /// asks only until you cancel once. A frame that nobody activated never does. "Tapped" is a
    /// link, form or button the user pressed (`userInitiated`), wherever the server sends it
    /// on to: a script's `a.click()` is a link navigation too, but counts as the page's own.
    nonisolated static func appLink(tapped: Bool, fromMainFrame: Bool, toMainFrame: Bool) -> AppLink {
        tapped || toMainFrame ? .ask : .cancel
    }

    /// Whether a user gesture is behind this navigation: WebKit's own flag, read through its SPI
    /// accessor's IMP as the Mac's `PopupPolicy.userInitiated` does (never KVC, which can't
    /// find a `_isKey` getter and raises). Without the accessor nothing counts as a gesture,
    /// so a page asks before opening another app rather than opening it unprompted.
    nonisolated static func userInitiated(_ action: NSObject) -> Bool { flag("_isUserInitiated", of: action) }
    /// A server redirect of the navigation before it, read the same way.
    nonisolated static func isRedirect(_ action: NSObject) -> Bool { flag("_isRedirect", of: action) }
    nonisolated private static func flag(_ getter: String, of action: NSObject) -> Bool {
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let sel = NSSelectorFromString(getter)
        guard action.responds(to: sel), let imp = action.method(for: sel) else { return false }
        return unsafeBitCast(imp, to: Getter.self)(action, sel)
    }
    /// Same scheme, host and port: WebKit hands back `http://site.com` as `http://site.com/`.
    nonisolated static func sameSite(_ a: URL, _ b: URL?) -> Bool {
        guard let b, let scheme = a.scheme?.lowercased(), scheme == b.scheme?.lowercased() else { return false }
        let port = { (u: URL) in u.port ?? (scheme == "https" ? 443 : 80) }
        // Not percent-encoded: an international name as typed and as WebKit writes it are then the same.
        return a.host(percentEncoded: false)?.lowercased() == b.host(percentEncoded: false)?.lowercased() && port(a) == port(b)
    }
    static func tapped(_ action: WKNavigationAction) -> Bool {
        // `.other`: a button whose script goes there (`location.href = …`). WebKit carries your tap along with it.
        [.linkActivated, .formSubmitted, .other].contains(action.navigationType) && userInitiated(action)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.allow, preferences) }
        if !Self.webSchemes.contains(url.scheme?.lowercased() ?? "") {
            appLink(url, from: action)
            return decisionHandler(.cancel, preferences)
        }
        // ⌘-click, a mouse's wheel click or a two-finger tap (WebKit adds ⌘ to it), as in Safari: the link gets a tab of its own, behind this one, or in front with ⇧, as on the Mac.
        if action.navigationType == .linkActivated, !action.shouldPerformDownload, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           Self.userInitiated(action), action.modifierFlags.contains(.command) || action.buttonNumber.contains(.button(3)) {
            decisionHandler(.cancel, preferences)
            return PopupOpener.shared.openInNewTab(url, action.modifierFlags.contains(.shift))
        }
        // Anything else this tab loads (a link, the page's own script) ends what you typed, so its
        // failure can't be offered over http. A redirect of the typed load is still that load.
        if action.targetFrame?.isMainFrame != false, !Self.isRedirect(action), !Self.sameSite(url, tab?.typed) {
            tab?.typed = nil; tab?.guessed = false
        }
        // What you typed, reloaded or tapped open in a new window asks as a tap does. Spent on this
        // load: one that never commits (a cancelled download) would leave the page free to ask again.
        if action.targetFrame?.isMainFrame != false, !Self.isRedirect(action) {
            let vouched = [.other, .reload, .formResubmitted, .backForward].contains(action.navigationType) && Self.sameSite(url, tab?.typed)
            if vouched { tab?.typed = nil }
            tapped = vouched || Self.tapped(action)
            if tapped { declined = [] }
        } else if action.targetFrame?.isMainFrame == false, !Self.isRedirect(action) {
            frameTapped = Self.tapped(action)
        }
        // Only the portal check and its redirects skip the question: anything else this tab loads ends the chain.
        if action.targetFrame?.isMainFrame != false, !Self.isRedirect(action), url.host()?.lowercased() != CaptivePortal.probe.host() {
            portalChain = false
        }
        // Any load but that try, and where it is sent on to, ends it.
        if action.targetFrame?.isMainFrame != false, !Self.isRedirect(action), url != upgrade?.to { upgrade = nil }
        if action.targetFrame?.isMainFrame != false, url.scheme?.lowercased() == "http",
           let host = url.host()?.lowercased(), !insecureAllowed(host) {
            decisionHandler(.cancel, preferences)
            // A frame's link to a new window gets a tab, as its https links do: it may not take the page it sits in along.
            if action.targetFrame == nil, !action.sourceFrame.isMainFrame, action.request.httpMethod ?? "GET" == "GET" {
                return PopupOpener.shared.openInNewTab(url, true)
            }
            // A page that takes itself from https back to http is asked about, or the two would go round for good.
            let from = webView.backForwardList.currentItem?.url
            let sentBack = !tapped && from?.scheme?.lowercased() == "https" && Self.related(host, from?.host())
            // Nor on a network still waiting for its login: every https load fails there. Going back is no new page.
            if !sentBack, action.navigationType != .backForward, !CaptivePortal.active, let next = Self.upgrade(action.request, after: upgrade) {
                upgrade = next
                // The load below no longer carries the tap that asked for it.
                if tapped { tab?.typed = next.to; tab?.guessed = false }
                var request = action.request
                request.url = next.to
                request.mainDocumentURL = next.to
                // As on the Mac: a site that never answers there would take a minute to say so.
                request.timeoutInterval = 15
                webView.load(request)
                return
            }
            // A plain http page asks first, rather than load without a word or fail.
            // A page's own navigation is hushed after a Cancel; yours always asks.
            askInsecure(host, tapped: tapped) { [weak webView] in webView?.load(action.request) }
            return
        }
        if action.targetFrame?.isMainFrame != false {
            let desktop = tab?.desktop ?? SitePrefs.desktop(url)
            preferences.preferredContentMode = desktop.map { $0 ? .desktop : .mobile } ?? .recommended
            // WebKit appends the phone suffix to its Mac user agent too, so a desktop request
            // sends Safari's Mac one whole instead.
            // An iPad asked for the mobile site needs "Safari" in it too, which iPhones always send.
            let agent = desktop == true ? Tab.desktopUserAgent
                : desktop == false && UIDevice.current.userInterfaceIdiom == .pad ? Tab.padUserAgent : nil
            if webView.customUserAgent != agent { webView.customUserAgent = agent }
        }
        if action.targetFrame?.isMainFrame != false, !Self.isRedirect(action), Self.sendsFormAgain(action) {
            return sendFormAgain(action, in: webView) { decisionHandler($0 ? Self.allowHere : .cancel, preferences) }
        }
        guard action.shouldPerformDownload else { return decisionHandler(Self.allowHere, preferences) }
        // The name it saves under (the link's download attribute, the server's Content-Disposition)
        // is only known once the download starts: the question waits for it (see `didBecome`).
        decisionHandler(questions.wouldAsk(tapped: Self.tappedDownload(action)) ? .download : .cancel, preferences)
    }
    /// As on the Mac (`NavigationState`): iOS 27 reports a form's page loaded again as a reload.
    private static func sendsFormAgain(_ action: WKNavigationAction) -> Bool {
        action.navigationType == .formResubmitted
            || action.navigationType == .reload && !["GET", "HEAD"].contains(action.request.httpMethod?.uppercased() ?? "GET")
    }
    /// A form's page loaded again sends the form again, an order twice: only once you say so. One iOS
    /// ended or put away comes back by its address, with no question; so does one that may not ask now.
    private func sendFormAgain(_ action: WKNavigationAction, in webView: WKWebView, then answer: @escaping @MainActor (Bool) -> Void) {
        guard tab?.returning != true, webView.window != nil, questions.mayAsk(tapped: tapped) else {
            answer(false)
            // Not a page that reloads itself, which has not started a load yet: what it shows, a receipt say, stays.
            if let url = action.request.url,
               tab?.returning == true || !questions.showing && (tab?.provisional == true || url != webView.url) { webView.load(URLRequest(url: url)) }
            return
        }
        let ask = UIAlertController(title: "Send this form again?",
                                    message: "This page was created by submitting a form. Continuing will send the form again and may repeat a purchase or another action.",
                                    preferredStyle: .alert)
        let done = Once { [weak self] yes in self?.questions.answered(yes: yes); answer(yes) }
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { done(false) } })
        ask.addAction(UIAlertAction(title: "Send Again", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
        Self.show(ask, done)
    }
    private static func tappedDownload(_ action: WKNavigationAction) -> Bool {
        action.navigationType == .linkActivated && userInitiated(action)
    }
    /// A link only another app opens: that app, a question, or nothing.
    func appLink(_ url: URL, from action: WKNavigationAction) {
        let tapped = Self.tapped(action)
        // A tab opened for a page that sent it straight on to the app has nothing to show.
        let sentOn = Self.isRedirect(action)
        switch Self.appLink(tapped: tapped,
                            fromMainFrame: action.sourceFrame.isMainFrame,
                            toMainFrame: action.targetFrame?.isMainFrame != false) {
        case .cancel: break
        case .ask:
            guard questions.mayAsk(tapped: tapped) else { break }
            let site = action.sourceFrame.securityOrigin.host
            let ask = UIAlertController(title: "Open in another app?",
                                        message: "\(site.isEmpty ? "This page" : site) wants to open \(url.scheme ?? "a link") in another app.",
                                        preferredStyle: .alert)
            let done = Once { [weak self] yes in
                self?.questions.answered(yes: yes)
                if yes { self?.openApp(url, sentOn: sentOn) } else if sentOn { self?.closeIfEmpty() }
            }
            ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { done(false) } })
            ask.addAction(UIAlertAction(title: "Open", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
            Self.show(ask, done)
        }
    }
    private func openApp(_ url: URL, sentOn: Bool) {
        Task {
            // iOS has its own word on its own apps' links, and says no to a call you cancelled too.
            let own = ["tel", "sms", "facetime", "facetime-audio", "mailto", "webcal"].contains(url.scheme?.lowercased() ?? "")
            if !(await UIApplication.shared.open(url)), !own {
                let sorry = UIAlertController(title: "Can’t Open Link", message: "No app here opens “\(url.scheme ?? "")” links.", preferredStyle: .alert)
                sorry.addAction(UIAlertAction(title: "OK", style: .cancel))
                MacBackupImport.present(sorry)
            }
            if sentOn { closeIfEmpty() }
        }
    }
    /// Every download asks first, as in Safari, so a page can't fill the Files app on its
    /// own. One question at a time (`questions`): what a page starts while it's up is dropped.
    /// WebKit needs its answer even if the question never made it on screen.
    private final class Once: @unchecked Sendable {
        var answer: (@MainActor (Bool) -> Void)?
        init(_ answer: @escaping @MainActor (Bool) -> Void) { self.answer = answer }
        @MainActor func callAsFunction(_ yes: Bool) { let a = answer; answer = nil; a?(yes) }
        deinit { if let answer { MainActor.assumeIsolated { answer(false) } } }
    }
    /// Shows a question; one that goes without a tap (with the sheet it sat on, or never shown)
    /// counts as Cancel. Watched for, because UIKit keeps a dismissed alert alive.
    private static func show(_ ask: UIAlertController, _ done: Once) {
        MacBackupImport.present(ask)
        Task {
            // It may be waiting for the window, or for another screen to finish leaving.
            for _ in 0..<10 where ask.presentingViewController == nil { try? await Task.sleep(for: .seconds(0.5)) }
            while ask.presentingViewController != nil { try? await Task.sleep(for: .seconds(0.5)) }
            // A tapped button answers once the alert is gone; it comes first.
            try? await Task.sleep(for: .seconds(0.5))
            done(false)
        }
    }
    /// A tab opened straight onto what you just declined has nothing left to show.
    private func closeIfEmpty() {
        if let tab, tab.webView.backForwardList.currentItem == nil { tab.onDownloadOnly() }
    }
    /// `site` is the frame that asked: an ad frame's download must not read as the page's.
    private func confirmDownload(_ name: String, from site: String?, tapped: Bool = false,
                                 then answer: @escaping @MainActor (Bool) -> Void) {
        guard questions.mayAsk(tapped: tapped) else { return answer(false) }
        let ask = UIAlertController(title: "Download “\(name.isEmpty ? "file" : name)”?",
                                    message: site.flatMap { $0.isEmpty ? nil : "From \($0)" }, preferredStyle: .alert)
        let done = Once { [weak self] yes in self?.questions.answered(yes: yes); answer(yes) }
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            MainActor.assumeIsolated {
                done(false)
                self?.closeIfEmpty()
            }
        })
        ask.addAction(UIAlertAction(title: "Download", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
        Self.show(ask, done)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let attachment = ((response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().hasPrefix("attachment")
        guard attachment || !response.canShowMIMEType else { return decisionHandler(.allow) }
        // Sites download through a hidden frame too; that one goes by where the file comes from.
        let main = response.isForMainFrame, asked = main ? tapped : frameTapped
        if !main { frameTapped = false }   // one tap, one question: a page can hold many frames ready
        confirmDownload(Downloads.suggested(response.response.suggestedFilename),
                        from: (main ? webView.url : response.response.url)?.host(), tapped: asked) { decisionHandler($0 ? .download : .cancel) }
    }
    /// A link's download asks once WebKit names the file, so the question shows the name it saves under.
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        let site = navigationAction.sourceFrame.securityOrigin.host, tapped = Self.tappedDownload(navigationAction)
        // Held until answered: closing a tab opened onto the file waits for the answer.
        Downloads.shared.start(download, store: webView.configuration.websiteDataStore, tapped: tapped) { name in
            let yes = await withCheckedContinuation { done in
                self.confirmDownload(name, from: site, tapped: tapped) { done.resume(returning: $0) }
            }
            if yes, webView.backForwardList.currentItem == nil, let tab = self.tab { tab.onDownloadOnly() }
            return yes
        }
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        Downloads.shared.start(download, store: webView.configuration.websiteDataStore,
                               approved: Downloads.suggested(navigationResponse.response.suggestedFilename))
        // A tab opened straight onto a file has nothing to show: it goes, as in Safari.
        if webView.backForwardList.currentItem == nil, let tab { tab.onDownloadOnly() }
    }
    /// Who a page's dialog is from, as on the Mac: a frame inside the page can't pass as the page.
    nonisolated static func speaker(host: String, page: String, mainFrame: Bool) -> String {
        if mainFrame { return host.isEmpty ? "This page says" : "\(host) says" }
        return page.isEmpty ? "An embedded page says" : "An embedded page on “\(page)” says"
    }
    /// alert(), confirm() and prompt(): nil for Cancel, else what was typed (nothing, without a
    /// field). One right after another offers to turn the site's dialogs off, so a page that
    /// keeps opening them can't hold the tab.
    func dialog(_ message: String, from frame: WKFrameInfo, in webView: WKWebView, cancellable: Bool = true, field: String? = nil,
                then answer: @escaping @MainActor (String?) -> Void) {
        let page = tab?.url.host() ?? ""
        guard webView.window != nil, !silenced.contains(page), questions.mayAsk(tapped: true) else { return answer(nil) }
        let text = WebAppRules.dialogText(message)
        let ask = UIAlertController(title: Self.speaker(host: frame.securityOrigin.host, page: page, mainFrame: frame.isMainFrame),
                                    message: text, preferredStyle: .alert)
        if let field { ask.addTextField { $0.text = field; $0.accessibilityLabel = text } }
        let done = Once { [weak self, weak ask] yes in
            self?.questions.closed()
            self?.lastDialog = .now
            answer(yes ? ask?.textFields?.first?.text ?? "" : nil)
        }
        if cancellable { ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { done(false) } }) }
        ask.addAction(UIAlertAction(title: "OK", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
        if Date.now.timeIntervalSince(lastDialog) < 10 {
            ask.addAction(UIAlertAction(title: "Block Dialogs from This Site", style: .destructive) { [weak self] _ in
                MainActor.assumeIsolated { self?.silenced.insert(page); done(false) }
            })
        }
        Self.show(ask, done)
    }
    /// A site's own username and password prompt (a router, a staging site). Only for the page's
    /// own address: a picture from elsewhere can't ask for a password here. Anything not answered
    /// falls to WebKit, which shows the site's refusal.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let site = URL(string: "\(space.protocol ?? "")://\(space.host.contains(":") ? "[\(space.host)]" : space.host):\(space.port)")
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod),
              !space.isProxy(), let site, Self.sameSite(site, webView.url) else { return completionHandler(.performDefaultHandling, nil) }
        // A tab opened behind the page on screen asks once it is shown.
        // Not a page's pop-up: only WebKit has its address.
        if webView.window == nil, webView.backForwardList.currentItem == nil, tab?.opener == nil {
            tab?.recoverWhenShown = true
            // Refusing alone would show the site's own refusal.
            webView.stopLoading()
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        guard webView.window != nil, !declined.contains(space.host), questions.mayAsk(tapped: true) else { return completionHandler(.performDefaultHandling, nil) }
        let notes = [challenge.previousFailureCount > 0 ? "That username or password wasn't accepted." : nil,
                     space.protocol == "http" ? "This connection isn't secure, so others on this network could see your password." : nil]
        let ask = UIAlertController(title: "Sign in to \(space.host)", message: notes.compactMap { $0 }.joined(separator: "\n"), preferredStyle: .alert)
        ask.addTextField { $0.placeholder = "Username"; $0.textContentType = .username; $0.autocapitalizationType = .none; $0.autocorrectionType = .no }
        ask.addTextField { $0.placeholder = "Password"; $0.textContentType = .password; $0.isSecureTextEntry = true }
        let done = Once { [weak self, weak ask] yes in
            self?.questions.closed()
            guard yes, let fields = ask?.textFields, let user = fields[0].text, !(user.isEmpty && (fields[1].text ?? "").isEmpty) else {
                self?.declined.insert(space.host)
                return completionHandler(.performDefaultHandling, nil)
            }
            completionHandler(.useCredential, URLCredential(user: user, password: fields[1].text ?? "", persistence: .forSession))
        }
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { done(false) } })
        ask.addAction(UIAlertAction(title: "Sign In", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
        Self.show(ask, done)
    }
    private func insecureAllowed(_ host: String) -> Bool {
        // The portal check and the login page it redirects to are http by nature: no question for those.
        (portalChain && !Self.related(host, portalAvoid)) || host == CaptivePortal.probe.host() || SitePrefs.isLocal(host) || (tab?.insecureHosts.contains(host) ?? false) || (tab?.isPrivate != true && SitePrefs.insecureAllowed(host))
    }
    /// Hosts of one site, its www, parent and other subdomains included: they share cookies.
    nonisolated static func related(_ host: String, _ other: String?) -> Bool {
        guard let other else { return false }
        func site(_ host: String) -> String { WebAppRules.registrableDomain(host.lowercased().trimmingCharacters(in: ["."])) }
        return site(host) == site(other)
    }
    private func allowInsecure(_ host: String) {
        if tab?.isPrivate == true { tab?.insecureHosts.insert(host) } else { SitePrefs.allowInsecure(host) }
    }
    /// Asks before a page loads over plain http; Continue remembers the site (this tab only in Incognito).
    private func askInsecure(_ host: String, title: String = "This site isn't secure", tapped: Bool,
                             then load: @escaping @MainActor () -> Void) {
        guard questions.mayAsk(tapped: tapped) else { return }
        // Gone without an answer counts as Cancel (see `show`).
        let done = Once { [weak self] yes in
            self?.questions.answered(yes: yes)
            if yes { self?.allowInsecure(host); load() }
        }
        let ask = UIAlertController(title: title,
                                    message: "\(host) doesn't use a secure connection, so others on this network could see or change what you send and receive.",
                                    preferredStyle: .alert)
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            MainActor.assumeIsolated { done(false); self?.closeIfEmpty() }
        })
        ask.addAction(UIAlertAction(title: "Continue", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
        Self.show(ask, done)
    }
    /// An address typed without a scheme, or a plain http link, goes to https first. When nothing answers there (the
    /// site has no https at all), offer its plain http version, as Safari does. Only then: an
    /// https link, a bookmark or a restored tab that fails stays failed.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if navigation === started { started = nil; tab?.provisional = false }
        // Replaced by a newer load (typed, or a policy change): the markers are that load's now.
        let e = error as NSError
        if (e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        // Spent on the first failure, so the http load WebKit upgrades back to https (HSTS) can't fall back again.
        let guessed = tab?.guessed == true, upgraded = upgrade
        tab?.typed = nil; tab?.guessed = false; upgrade = nil
        portalChain = false
        let tapped = tapped
        // The check takes up to 5 s: by then you may have gone elsewhere, and this tab is left alone.
        let load = loads
        let still = { [weak self, weak webView] () -> WKWebView? in
            guard let self, let webView, self.loads == load, !webView.isLoading else { return nil }
            return webView
        }
        // Wi-Fi that wants a login first fails every https load: offer its login page, and ask
        // before loading it.
        let failed = ((error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host()?.lowercased()
        CaptivePortal.check(after: error, open: { [weak self] portal in
            guard let self, still() != nil, self.questions.mayAsk(tapped: true) else { return false }
            let done = Once { [weak self] yes in
                self?.questions.answered(yes: yes)
                guard yes, let self, let webView = still() else { return }
                self.portalChain = true
                self.portalAvoid = failed
                webView.load(URLRequest(url: portal))
            }
            let ask = UIAlertController(title: "Sign in to this network?",
                                        message: "This Wi-Fi network may need you to sign in before pages load. Open its login page?",
                                        preferredStyle: .alert)
            ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { done(false) } })
            ask.addAction(UIAlertAction(title: "Open Login Page", style: .default) { _ in MainActor.assumeIsolated { done(true) } })
            Self.show(ask, done)
            return true
        }, otherwise: { [weak self] in
            guard let self, let webView = still() else { return }
            let http = failed.map { upgraded?.hosts.contains($0) == true } ?? false
            if !(guessed || http) || !self.offerHTTP(after: e, in: webView, linked: http, tapped: tapped) { self.tellFailed(e, in: webView, tapped: tapped) }
        })
    }
    /// The page never came: say why, rather than leave a blank or unchanged page. Hushed like a
    /// download after the first, so a page sending itself to dead addresses can't keep it coming.
    private func tellFailed(_ error: NSError, in webView: WKWebView, tapped: Bool) {
        // A tab opened behind the page on screen: tried again, and told, once it is shown.
        if error.domain == NSURLErrorDomain, webView.window == nil, webView.backForwardList.currentItem == nil { tab?.recoverWhenShown = true }
        guard error.domain == NSURLErrorDomain, webView.window != nil, questions.mayAsk(tapped: tapped) else { return }
        let host = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host()
        let tell = UIAlertController(title: "Couldn’t open \(host ?? "this page")", message: error.localizedDescription, preferredStyle: .alert)
        // Nothing was declined: only a page's own failed load hushes what it asks next.
        let done = Once { [weak self] _ in self?.questions.answered(yes: tapped) }
        tell.addAction(UIAlertAction(title: "OK", style: .default) { _ in MainActor.assumeIsolated { done(false) } })
        Self.show(tell, done)
    }
    /// The plain http address to go to after `error`, or nil when that isn't worth trying. `linked`: http is what
    /// was asked for, so a certificate error leads there too, as it does for a router, whose own certificate no
    /// phone trusts. A port that was typed answers one or the other, so not then.
    nonisolated static func httpVersion(after error: NSError, linked: Bool) -> URL? {
        guard error.domain == NSURLErrorDomain,
              let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, url.scheme?.lowercased() == "https",
              let host = url.host(), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let anyFailure = linked || (url.port == nil && SitePrefs.isLocal(host))
        guard anyFailure ? CaptivePortal.mayBePortal(error) : httpFallbackCodes.contains(error.code) else { return nil }
        parts.scheme = "http"
        if parts.port == 443 { parts.port = nil }
        return parts.url
    }
    private func offerHTTP(after error: NSError, in webView: WKWebView, linked: Bool, tapped: Bool) -> Bool {
        guard let http = Self.httpVersion(after: error, linked: linked), let host = http.host()?.lowercased() else { return false }
        // Asked first, never swapped without a word.
        if SitePrefs.isLocal(host) { webView.load(URLRequest(url: http)); return true }
        askInsecure(host, title: "Open the not secure version?", tapped: tapped) { [weak webView] in webView?.load(URLRequest(url: http)) }
        return true
    }
    /// Nothing answered on https. Not a certificate error: that's someone answering, maybe not the site.
    nonisolated static let httpFallbackCodes: Set<Int> = [
        NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorSecureConnectionFailed,
    ]
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loads += 1
        started = navigation; tab?.provisional = true
        address = webView.url
    }
    /// The new page is on screen: now its address shows (see Tab's url observer).
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        started = nil; tab?.provisional = false
        questions.committed()
        tab?.typed = nil; tab?.guessed = false; upgrade = nil
        portalChain = false
        tab?.recoverWhenShown = false; tab?.returning = false
        // A new page starts with the bar out, whatever the last one's scroll left it at.
        tab?.collapsed = false
        // Its url already names a load asked for since this one started; the list has this page,
        // also after a redirect.
        let url = webView.url == address ? webView.url : webView.backForwardList.currentItem?.url ?? webView.url
        guard let url else { return }
        tab?.commit(url, title: webView.title)
        // Before the page draws, or its text changes size under your eyes once the last advert is in.
        SitePrefs.applyZoom(tab?.zoom ?? SitePrefs.zoom(url), to: webView)
    }
    /// The page's web content process went away (memory pressure, a crash): the tab on screen
    /// reloads now; one out of view reloads when it's next shown, rather than staying blank.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        started = nil; tab?.provisional = false
        if webView.window != nil { tab?.recover() } else { tab?.recoverWhenShown = true }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        CaptivePortal.recheck()
        guard let url = webView.url else { return }
        SitePrefs.applyZoom(tab?.zoom ?? SitePrefs.zoom(url), to: webView)
    }
}

/// Files saved from pages, into Vane's folder in the Files app (On My iPhone › Vane › Downloads).
@MainActor @Observable final class Downloads {
    static let shared = Downloads()
    static let folder = URL.documentsDirectory.appending(path: "Downloads")
    /// What has arrived of a file so far, each in a folder of its own: a file cut short never
    /// looks like a whole one in the Files app.
    static let partial = FileManager.default.temporaryDirectory.appending(path: "Downloads")
    /// Those of a Vane that was closed meanwhile can't go on.
    private init() { try? FileManager.default.removeItem(at: Self.partial) }
    struct Item: Identifiable {
        let id = UUID()
        var name: String
        var progress = 0.0
        var file: URL?
        var failed = false
        /// Continues a failed one where it stopped, or asks for it again from the start.
        var retry: (@MainActor () -> Void)?
    }
    /// The latest one, shown above the bar until it's opened or dismissed.
    var current: Item?
    /// What asking for a download again takes, kept from its start: by the time it fails its tab may be gone.
    private struct Running {
        let item: UUID, request: URLRequest?, store: WKWebsiteDataStore, watch: NSKeyValueObservation
        var file: URL?
        /// The name you agreed to: asked for again, the server may suggest another.
        var approved: String?
        /// For a continued one, what it was continued from and how much of the file there was.
        var data: Data?, had = 0
    }
    @ObservationIgnored private var running: [ObjectIdentifier: Running] = [:]
    /// Downloads still to be confirmed under the name WebKit picked; shown only once you agree.
    @ObservationIgnored private var asks: [ObjectIdentifier: (question: @MainActor (String) async -> Bool, store: WKWebsiteDataStore, tapped: Bool)] = [:]
    /// Those whose question is up, and whether the download failed meanwhile.
    @ObservationIgnored private var asking: [ObjectIdentifier: Bool] = [:]
    @ObservationIgnored private lazy var delegate = DownloadDelegate(self)
    /// The time iOS gives to go on after you leave Vane or lock the phone.
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid

    /// `file` is the one a continued download goes on with: WebKit doesn't ask for it again.
    func start(_ download: WKDownload, store: WKWebsiteDataStore, request: URLRequest? = nil, resuming file: URL? = nil, from data: Data? = nil, had: Int = 0,
               approved: String? = nil, tapped: Bool = false, ask: (@MainActor (String) async -> Bool)? = nil) {
        download.delegate = delegate
        if let ask { asks[ObjectIdentifier(download)] = (ask, store, tapped); return }
        let request = request ?? download.originalRequest
        let approved = approved.flatMap { $0.isEmpty ? nil : $0 }
        let name = file?.lastPathComponent ?? approved ?? Self.name(request?.url)
        let item = Item(name: name.isEmpty ? "Download" : name, file: file)
        current = item
        if background == .invalid {
            background = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { Downloads.shared.endBackground() } }
        }
        let key = ObjectIdentifier(download)
        let watch = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            // All of it is `finished`'s to say.
            let value = min(progress.fractionCompleted, 0.99)
            // Heard a turn later, when it may have ended: that stays.
            Task { @MainActor in if self?.current?.id == item.id, self?.running[key] != nil { self?.current?.progress = value } }
        }
        running[ObjectIdentifier(download)] = Running(item: item.id, request: request, store: store, watch: watch, file: file, approved: approved, data: data, had: had)
    }

    nonisolated static func safeName(_ name: String) -> String { FileName.safe(name) }
    /// The server's name for a file, never a path.
    nonisolated static func suggested(_ name: String?) -> String { safeName(((name ?? "") as NSString).lastPathComponent) }
    /// The name in a link, until the response gives the real one. A file the page made itself has none there.
    nonisolated static func name(_ url: URL?) -> String {
        guard let url, !["blob", "data"].contains(url.scheme?.lowercased() ?? "") else { return "" }
        return safeName(url.lastPathComponent)
    }

    private static func size(_ file: URL?) -> Int {
        file.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
    }
    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    fileprivate func finished(_ download: WKDownload) {
        // A server that won't go on answers too, and WebKit takes that answer for the file.
        let was = running[ObjectIdentifier(download)]
        if let was, Self.size(was.file) < was.had { return failed(download, resumeData: nil) }
        if let file = was?.file {
            guard let saved = Self.keep(file) else { return failed(download, resumeData: nil) }
            update(download) { $0.name = saved.lastPathComponent; $0.file = saved }
        }
        if isCurrent(download) { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        update(download) { $0.progress = 1 }
        end(download)
    }
    /// Whole now: into Downloads, under a name nothing there has yet.
    private static func keep(_ file: URL) -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (stem, ext) = FileName.parts(file.lastPathComponent)
        var saved = folder.appending(path: stem + ext), n = 2
        while FileManager.default.fileExists(atPath: saved.path) { saved = folder.appending(path: "\(stem) \(n)\(ext)"); n += 1 }
        guard (try? FileManager.default.moveItem(at: file, to: saved)) != nil else { return nil }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        return saved
    }
    fileprivate func failed(_ download: WKDownload, resumeData: Data?) {
        // Failed before there was a name to ask about: a link you tapped says so and offers
        // Retry, a page's own goes without a word.
        if let ask = asks.removeValue(forKey: ObjectIdentifier(download)), ask.tapped {
            start(download, store: ask.store, approved: Self.name(download.originalRequest?.url))
        }
        // Told once you answer (see `destination`).
        if asking[ObjectIdentifier(download)] != nil { asking[ObjectIdentifier(download)] = true; return }
        guard let was = running[ObjectIdentifier(download)] else { return }
        // Continued once, it keeps that data: what WebKit gives the next time counts the first
        // part twice and asks for bytes past the end. The first goes on from what is there.
        let resumeData = resumeData == nil ? nil : was.data ?? resumeData
        // Only a plain request can be asked again; a page's own blob: is gone with the page.
        let again = was.request?.httpMethod ?? "GET" == "GET" && ["http", "https"].contains(was.request?.url?.scheme?.lowercased() ?? "")
        // Can't be continued, so what arrived is no use.
        if resumeData == nil, let file = was.file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        update(download) { item in
            item.failed = true; item.file = nil
            guard resumeData != nil || again else { return }
            item.retry = { [weak self] in self?.retry(was, from: resumeData) }
        }
        end(download)
    }
    private func retry(_ was: Running, from data: Data?) {
        current?.retry = nil
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = was.store
        // Kept by the closures until the download has started; from then on it needs no web view.
        let web = WKWebView(frame: .zero, configuration: configuration)
        let file = data == nil ? nil : was.file
        // Now: by the time it says it has started, a refusal may already have taken the file's place.
        let had = Self.size(file)
        let started: @MainActor (WKDownload) -> Void = { [weak self] download in
            self?.start(download, store: was.store, request: was.request, resuming: file, from: file == nil ? nil : data, had: had, approved: was.approved)
            withExtendedLifetime(web) {}
        }
        if let data, file != nil { web.resumeDownload(fromResumeData: data, completionHandler: started) }
        else if let request = was.request { web.startDownload(using: request, completionHandler: started) }
    }

    fileprivate func destination(_ download: WKDownload, response: URLResponse, suggestedFilename: String) async -> URL? {
        if let file = running[ObjectIdentifier(download)]?.file { return file }
        // What comes with an error is the site's own page about it, not the file: as on the Mac.
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 { failed(download, resumeData: nil); return nil }
        let last = Self.suggested(suggestedFilename)
        let name = running[ObjectIdentifier(download)]?.approved ?? (last.isEmpty ? "Download" : last)
        if let ask = asks.removeValue(forKey: ObjectIdentifier(download)) {
            asking[ObjectIdentifier(download)] = false
            let yes = await ask.question(name), broke = asking.removeValue(forKey: ObjectIdentifier(download)) == true
            guard yes else { return nil }
            start(download, store: ask.store, approved: name)
            // Broken off while the question was up: nothing more comes of this one, only its Retry.
            if broke { failed(download, resumeData: nil); return nil }
        }
        let (stem, ext) = FileName.parts(name)
        let file = Self.partial.appending(path: UUID().uuidString).appending(path: stem + ext)
        // Without its folder WebKit would drop the download and never say so.
        guard (try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil else {
            failed(download, resumeData: nil); return nil
        }
        running[ObjectIdentifier(download)]?.file = file
        running[ObjectIdentifier(download)]?.approved = name
        update(download) { $0.name = file.lastPathComponent }
        return file
    }
    /// Finished or failed: stop watching it.
    private func end(_ download: WKDownload) {
        running[ObjectIdentifier(download)] = nil
        if running.isEmpty { endBackground() }
    }
    private func isCurrent(_ download: WKDownload) -> Bool { running[ObjectIdentifier(download)].map { $0.item == current?.id } ?? false }
    private func update(_ download: WKDownload, _ change: (inout Item) -> Void) {
        guard isCurrent(download) else { return }
        change(&current!)
    }
}

/// WebKit's download callbacks, kept apart so `Downloads` stays a plain observable model.
private final class DownloadDelegate: NSObject, WKDownloadDelegate {
    weak var downloads: Downloads?
    init(_ downloads: Downloads) { self.downloads = downloads }
    @MainActor func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        await downloads?.destination(download, response: response, suggestedFilename: suggestedFilename)
    }
    @MainActor func downloadDidFinish(_ download: WKDownload) {
        downloads?.finished(download)
    }
    @MainActor func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloads?.failed(download, resumeData: resumeData)
    }
}

/// The latest download above the bar: progress while it runs, then tap to open it.
struct DownloadPill: View {
    @Environment(Browser.self) private var browser
    @State private var downloads = Downloads.shared
    @State private var preview: URL?
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        ZStack { content }.animation(.smooth(duration: 0.3), value: downloads.current?.id)
    }
    @ViewBuilder private var content: some View {
        if let item = downloads.current {
            let done = item.progress >= 1 && item.file != nil
            // No percentage until there is one: a server need not say how long the file is.
            let status: String = item.failed ? item.retry == nil ? "Download failed" : "Download failed · Retry" : done ? "Saved to Downloads · Open"
                : item.progress > 0 ? "Downloading… \(Int(item.progress * 100))%" : "Downloading…"
            // On several lines a capsule would round off into the text.
            let shape = type.isAccessibilitySize ? AnyShape(RoundedRectangle(cornerRadius: 26, style: .continuous)) : AnyShape(Capsule())
            HStack(spacing: 10) {
                Image(systemName: item.failed ? "exclamationmark.circle" : done ? "doc.fill" : "arrow.down.circle")
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.subheadline.weight(.medium)).lineLimit(type.isAccessibilitySize ? 2 : 1)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                // The pill's tap is a gesture, not a button: give VoiceOver and Full Keyboard Access the same open/retry.
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(done || item.retry != nil ? .isButton : [])
                .accessibilityAction { tapped(item) }
                Spacer(minLength: 4)
                Button { downloads.current = nil } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)).reach(x: 16, y: 16) }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 14).room(height: 52)
            // As wide as a phone held upright gives it, and no wider on its side or on an iPad.
            .frame(maxWidth: 420)
            .glassEffect(.regular, in: shape)
            .contentShape(shape)
            .onTapGesture { tapped(item) }
            // Starts, ends or fails while VoiceOver is on the page: said aloud, but not every percent.
            .onChange(of: "\(item.id) \(done) \(item.failed)", initial: true) {
                UIAccessibility.post(notification: .announcement, argument: "\(item.name), \(status)")
            }
            .quickLookPreview($preview)
            .onChange(of: browser.externalOpen) { preview = nil }
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
    private func tapped(_ item: Downloads.Item) {
        guard item.progress >= 1, let file = item.file else { item.retry?(); return }
        if let add = Self.wallet(file) { MacBackupImport.present(add) } else { preview = file }
    }
    /// A boarding pass or a ticket is offered to Wallet, as in Safari: Quick Look shows one, but can't add it.
    /// PassKit is asked for by name, here: linked, it loads 540 more libraries at every launch.
    static func wallet(_ file: URL) -> UIViewController? {
        guard file.pathExtension.lowercased() == "pkpass", let data = try? Data(contentsOf: file),
              Bundle(path: "/System/Library/Frameworks/PassKit.framework")?.load() == true,
              let passes = NSClassFromString("PKPass"), let sheets = NSClassFromString("PKAddPassesViewController") else { return nil }
        let sheet = unsafeBitCast(sheets, to: WalletSheet.Type.self)
        guard sheet.canAddPasses(), let pass = try? unsafeBitCast(passes, to: WalletPass.Type.self).init(data: data) else { return nil }
        return sheet.init(pass: pass) as? UIViewController
    }
}

/// `PKPass` and `PKAddPassesViewController`, as far as `DownloadPill.wallet` calls them.
@objc private protocol WalletPass { init(data: Data) throws }
@objc private protocol WalletSheet { static func canAddPasses() -> Bool; init?(pass: AnyObject) }

/// Points the camera at a QR code (see `Browser.scanned`).
struct QRScanner: UIViewControllerRepresentable {
    /// Not `isAvailable`, which is false until you have allowed the camera once: the button asks.
    static var available: Bool {
        DataScannerViewController.isSupported && ![.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))
    }
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(found: found) }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done, case .barcode(let code) = items.first, let text = code.payloadStringValue else { return }
            done = true
            scanner.stopScanning()
            found(text)
        }
    }
}

/// The page itself as well as its link: Print and Save as PDF from its print formatter, and
/// Add to Home Screen from the web view (iOS offers that only to default-browser apps).
@MainActor func shareItems(_ tab: Tab) -> [Any] { [tab.url, tab.webView.viewPrintFormatter(), tab.webView] }
