import AppKit
import WebKit

// The host every site web app runs: one window, one page, no browser chrome. Vane copies this
// bundle to ~/Applications/<Name>.app and writes the site into its Info.plist (see
// WebAppRules and the WebAppInstaller service). Compiled by make-app.sh with
// Sources/VaneCore/WebApps.swift, FileName.swift and DownloadAnswer.swift, and Sources/Vane/
// SearchMenuWebView.swift and UploadPanel.swift; it must stay small and never import Vane's modules.
//
// ponytail: no find-in-page, no URL field, no notifications in v1. See the design doc.

@MainActor final class WebApp: NSObject, NSApplicationDelegate, NSWindowDelegate,
                                WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    let start: URL
    let scope: URL
    var window: NSWindow!
    var web: WKWebView!
    /// What the user called it; the process is named after the host.
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ""
    /// Popups the page opened (sign-in windows). They go wherever they are sent.
    var popups: [NSWindow: WKWebView] = [:]
    /// Until launch finishes: a url to open instead of the start page, and the login Vane
    /// handed over. Both arrive through `application(_:open:)`, which AppKit calls *before*
    /// `applicationDidFinishLaunching` when a link or Add to Dock launched the app.
    var launched = false
    /// The main window was closed; it is kept, and shown again from the Dock.
    var closed = false
    var launchURL: URL?
    var launchCookies: [HTTPCookie] = []
    /// Where each running download goes.
    var downloads: [ObjectIdentifier: URL] = [:]
    /// Title-bar updates as each page's url changes, so a page outside the scope is named.
    var watches: [NSKeyValueObservation] = []
    /// The page on screen in each web view; WebKit's `url` can be ahead of it.
    var shown: [ObjectIdentifier: URL] = [:]
    /// The last click or key-down (event time) and its window; a download, or a link opened in
    /// the browser, spends one (see AutoDownloads).
    var lastInput: TimeInterval = 0
    weak var lastInputWindow: NSWindow?
    var spentInput: TimeInterval = 0
    var focusedInput: TimeInterval = 0
    /// When Open Link, Open Link in New Window or the like was last chosen in a page's menu.
    var menuOpensAt: TimeInterval = -5
    /// Who a download question is about: a site in a page, and whether it is the page's own.
    struct DownloadSite: Hashable { let page: ObjectIdentifier, host: String, own: Bool }
    /// Allowed for as long as that page is on screen, and what waits for an open question.
    var downloadsAllowed: Set<DownloadSite> = []
    var downloadsWaiting: [DownloadSite: [Once]] = [:]
    /// Whether each web view's page asked for its latest main-frame load itself (see `isOwn`).
    var loadIsOwn: [ObjectIdentifier: Bool] = [:]
    /// A link for a new window, loading in the main one because it is the app's own address.
    /// Many sites send their outgoing links through one (youtube.com/redirect): should it end
    /// at another site, it is the browser's after all.
    var ownLink: URL?

    override init() {
        let info = Bundle.main.infoDictionary ?? [:]
        start = (info[WebAppRules.startKey] as? String).flatMap(URL.init(string:)) ?? URL(string: "about:blank")!
        scope = (info[WebAppRules.scopeKey] as? String).flatMap(URL.init(string:)) ?? start
    }

    /// The window and page exist before any `application(_:open:)` can arrive.
    func applicationWillFinishLaunching(_ note: Notification) {
        NSApp.mainMenu = menu()
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = true
        // Without this the user agent names no browser, and sites call it unsupported.
        let safari = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0"
        config.applicationNameForUserAgent = "Version/\(safari) Safari/605.1.15"
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        // Off on a Mac unless asked for: videos have no Picture in Picture button (Engine.configuration).
        if config.preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            config.preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        offerBadge(in: config)
        web = page(config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true
        let zoom = UserDefaults.standard.double(forKey: "pageZoom")
        if zoom > 0 { web.pageZoom = CGFloat(zoom) }

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = Self.name
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        window.setFrameAutosaveName("main")
        window.delegate = self
        watch(web)
        // It can come after the page has loaded, and change later: an unread count.
        watches.append(web.observe(\.title) { [weak self] w, _ in MainActor.assumeIsolated { self?.showOrigin(w) } })
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated {
                // Not in a sheet or alert: an answer there is no click on the page.
                // The page's own window, which in element full screen is WebKit's, not ours.
                guard let window = event.window,
                      let page = self.pages.first(where: { $0.window === window }) else { return }
                self.lastInput = event.timestamp
                self.lastInputWindow = window
                // A menu's shortcut, ⌘Q say, is no work on the page.
                if !event.modifierFlags.contains(.command) { self.touched.insert(ObjectIdentifier(page)) }
            }
            return event
        }
        // Open Link and Open Link in New Window: a choice in the page's own menu, however long it
        // was open and whichever frame the link is in.
        NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let item = note.userInfo?["MenuItem"] as? NSMenuItem
            MainActor.assumeIsolated {
                self.resendRefused = false
                guard let id = item?.identifier?.rawValue, id == "WKMenuItemIdentifierOpenLink" || id.hasSuffix("InNewWindow") else { return }
                self.menuOpensAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// The main window's subtitle is the page title in scope and the host outside it; a
    /// popup's title is always its host, since popups may go anywhere. Full screen would
    /// hide that name, so only an in-scope page may take it.
    func watch(_ w: WKWebView) {
        watches.append(w.observe(\.url) { [weak self] w, _ in
            MainActor.assumeIsolated {
                // Within one origin (pushState, a fragment) nothing commits; any other
                // address waits for `didCommit`.
                guard let self, let url = w.url, let old = self.shown[ObjectIdentifier(w)],
                      url.scheme == old.scheme, url.host == old.host, url.port == old.port else { return }
                self.show(url, in: w)
            }
        })
        watches.append(w.observe(\.fullscreenState) { [weak self] w, _ in
            MainActor.assumeIsolated {
                self?.limitFullscreen(w)
                self?.noticeFullscreen(w)
                if w.fullscreenState == .notInFullscreen { self?.uncoveredAt = .now }
            }
        })
        showOrigin(w)
    }

    func show(_ url: URL?, in w: WKWebView) {
        shown[ObjectIdentifier(w)] = url
        showOrigin(w)
        limitFullscreen(w)
    }

    /// This checks the main page only: a frame inside an in-scope page may still go full
    /// screen, as in browsers, and `noticeFullscreen` says so.
    func limitFullscreen(_ w: WKWebView) {
        guard w.fullscreenState == .enteringFullscreen || w.fullscreenState == .inFullscreen,
              WebAppRules.originLabel(shown[ObjectIdentifier(w)], scope: scope) != nil else { return }
        w.closeAllMediaPresentations {}
    }

    var notice: NSPanel?
    weak var pointerNotice: NSPanel?

    /// Whose page is on screen and the way out, for a few seconds, as Vane's own tabs show
    /// (FullscreenNotice).
    func noticeFullscreen(_ w: WKWebView) {
        notice?.orderOut(nil)
        notice = nil
        guard w.fullscreenState == .inFullscreen else { return }
        showNotice(WebAppRules.fullscreenNotice(shown[ObjectIdentifier(w)]), over: w)
    }

    func showNotice(_ text: String, over w: WKWebView) {
        notice?.orderOut(nil)
        notice = nil
        guard let screen = w.window?.screen ?? NSScreen.main else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let size = label.fittingSize
        let frame = NSRect(x: screen.frame.midX - (size.width + 32) / 2, y: screen.frame.maxY - size.height - 64,
                           width: size.width + 32, height: size.height + 16)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        blur.material = .hudWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = frame.height / 2
        label.frame = NSRect(x: 16, y: 8, width: size.width, height: size.height)
        blur.addSubview(label)
        panel.contentView = blur
        notice = panel
        panel.orderFrontRegardless()
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: label.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        Task { [weak self, weak panel] in
            try? await Task.sleep(for: .seconds(3.5))
            guard let self, let panel, self.notice === panel else { return }
            panel.orderOut(nil)
            self.notice = nil
        }
    }

    func showOrigin(_ w: WKWebView) {
        if w === web {
            window.subtitle = WebAppRules.originLabel(shown[ObjectIdentifier(w)], scope: scope) ?? (w.title ?? "")
        } else if let popup = popups.first(where: { $0.value === w })?.key ?? w.window {
            popup.title = WebAppRules.hostLabel(shown[ObjectIdentifier(w)])
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        window.makeKeyAndOrderFront(nil)
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            self?.printRefused = false
            self?.resendRefused = false
            return event
        }
        // The login goes in before the first load, so the page opens signed in. Opens that
        // arrive meanwhile still queue (`launched` is false until the first load starts).
        Task {
            while !launchCookies.isEmpty {
                let cookies = launchCookies
                launchCookies = []
                await importCookies(cookies)
            }
            launched = true
            web.load(URLRequest(url: launchURL ?? start))
        }
    }

    func importCookies(_ cookies: [HTTPCookie]) async {
        let store = web.configuration.websiteDataStore.httpCookieStore
        for cookie in cookies { await store.setCookie(cookie) }
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            // Closed, not minimised: a fresh start, as when it was first opened.
            if closed { web.load(URLRequest(url: start)) }
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func application(_ app: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL, url.pathExtension == WebAppRules.cookiesExtension {
                // Vane's login hand-off (Add to Dock, or adding the same site again). Read
                // once; Vane deletes the file. Nothing else that is a file is opened.
                let json = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let cookies = WebAppRules.decodeCookies(json, scope: scope)
                if !launched { launchCookies += cookies }
                else {
                    showWindow()
                    Task { await importCookies(cookies); web.load(URLRequest(url: start)) }
                }
            } else if WebAppRules.inScope(url, scope: scope) {
                if !launched { launchURL = url }
                else { web.load(URLRequest(url: url)); showWindow() }
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// The main window, also when it was closed or is in the Dock.
    func showWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ note: Notification) {
        guard let closing = note.object as? NSWindow else { return }
        if closing === window {
            closed = true
            touched.remove(ObjectIdentifier(web))
            // A call would go on with nobody there to see it, and so would a shared screen. The Dock
            // opens the start page anyway.
            let sharing = web.responds(to: NSSelectorFromString("_displayCaptureState"))
                && (web.value(forKey: "_displayCaptureState") as? Int ?? 0) != 0
            if sharing || web.cameraCaptureState != .none || web.microphoneCaptureState != .none { web.loadHTMLString("", baseURL: nil) }
            else { web.pauseAllMediaPlayback(completionHandler: nil) }
        } else if let child = popups.removeValue(forKey: closing) {
            touched.remove(ObjectIdentifier(child))
            shown[ObjectIdentifier(child)] = nil
            downloadsAllowed = downloadsAllowed.filter { $0.page != ObjectIdentifier(child) }
            lastCrashReload[ObjectIdentifier(child)] = nil
            loadIsOwn[ObjectIdentifier(child)] = nil
            uncoveredAt = .now
        }
    }

    func windowDidBecomeKey(_ note: Notification) {
        if note.object as? NSWindow === window { closed = false }
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        let asked = pages.filter { touched.contains(ObjectIdentifier($0)) }
        guard !asked.isEmpty else { return mayStopDownloads() ? .terminateNow : .terminateCancel }
        Task { @MainActor in
            for page in asked {
                guard await self.mayLeave(page) else { return NSApp.reply(toApplicationShouldTerminate: false) }
            }
            NSApp.reply(toApplicationShouldTerminate: self.mayStopDownloads())
        }
        return .terminateLater
    }

    /// Closing a window gives up its page, the main one's too: the Dock opens the start page again.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let page = sender === window ? web : popups[sender],
              touched.contains(ObjectIdentifier(page)) else { return true }
        Task { @MainActor in
            if await self.mayLeave(page) { sender.close() }
        }
        return false
    }

    // MARK: Unsaved work

    /// The main window's page and the pop-ups'.
    var pages: [WKWebView] { [web!] + popups.values }
    /// The pages the user clicked or typed in: only those can have unsaved work.
    var touched: Set<ObjectIdentifier> = []
    var askingToLeave = false
    /// The page asked whether it objects, who waits to hear, and which question that was.
    weak var leaving: WKWebView?
    var leaveWaiting: CheckedContinuation<Bool, Never>?
    var leaveQuestion = 0

    /// Whether a window's page may go: it has no unsaved work, or the user says so.
    func mayLeave(_ page: WKWebView) async -> Bool {
        guard !askingToLeave else { return false }
        askingToLeave = true
        defer { askingToLeave = false }
        guard await pageObjects(page) else { return true }
        if page === web { showWindow() } else { page.window?.makeKeyAndOrderFront(nil) }
        return askToLeave()
    }

    func askToLeave() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Leave this page?"
        alert.informativeText = "Changes you made may not be saved."
        alert.addButton(withTitle: "Leave")
        alert.addButton(withTitle: "Stay").keyEquivalent = "\u{1b}"
        let leave = alert.runModal() == .alertFirstButtonReturn
        uncoveredAt = .now
        return leave
    }

    /// Whether the page has a `beforeunload` handler that objects. As in Vane's tabs (LeavePrompt):
    /// `_tryClose` runs the handlers and the page stays. It has objected (`beforeUnload`) by the time
    /// it answers the question behind that, or it won't. A page that hangs gets a second.
    func pageObjects(_ page: WKWebView) async -> Bool {
        let selector = NSSelectorFromString("_tryClose")
        guard page.responds(to: selector), let method = page.method(for: selector) else { return false }
        typealias TryClose = @convention(c) (WKWebView, Selector) -> Bool
        leaveQuestion += 1
        let question = leaveQuestion
        return await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
            leaveWaiting = waiting
            leaving = page
            if unsafeBitCast(method, to: TryClose.self)(page, selector) {   // no handler
                heard(false, question)
                return
            }
            page.evaluateJavaScript("1", in: nil, in: .defaultClient) { [weak self] _ in self?.heard(false, question) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.heard(false, question)
            }
        }
    }

    func heard(_ objects: Bool, _ question: Int) {
        guard question == leaveQuestion, let waiting = leaveWaiting else { return }
        leaveWaiting = nil
        waiting.resume(returning: objects)
    }

    /// WebKit's own question: the answer to `pageObjects`, or a link, Reload or Home on its way.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func beforeUnload(_ w: WKWebView, message: String, frame: WKFrameInfo,
                      completionHandler: @escaping @MainActor (Bool) -> Void) {
        if w === leaving, leaveWaiting != nil {
            completionHandler(false)
            heard(true, leaveQuestion)
            return
        }
        guard touched.contains(ObjectIdentifier(w)) else { completionHandler(true); return }
        // Going on by itself while the user is still being asked: it stays.
        let leave = !askingToLeave && askToLeave()
        completionHandler(leave)
        // WebKit leaves the refused load half shown.
        if !leave { w.stopLoading() }
    }

    /// A file cut short by quitting looks like a whole one, so ask, and leave none behind.
    func mayStopDownloads() -> Bool {
        guard !downloads.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "Quit and stop downloading?"
        alert.informativeText = "Files that haven’t finished downloading are deleted."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        // Only what is still running now: the question may have been up for a while.
        for file in downloads.values { try? FileManager.default.removeItem(at: file) }
        return true
    }

    // MARK: Navigation

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        let scheme = url.scheme?.lowercased() ?? ""
        if leavesForAnotherApp(action, from: w) { decisionHandler(.cancel); return }
        if action.shouldPerformDownload {
            let origin = action.sourceFrame.securityOrigin
            let host = origin.host.isEmpty ? WebAppRules.hostLabel(shown[ObjectIdentifier(w)]) : origin.host.lowercased()
            DownloadAnswer.gate(action, done: { decisionHandler($0 ? .download : .cancel) }) {
                gateDownload(w, own: isOwn(action.sourceFrame, in: w), host: host, done: $0)
            }
            return
        }
        let redirected = says("_isRedirect", action)
        // ⌘-click or the middle button (4): beside the page, so in the browser; the app has no tabs.
        if action.navigationType == .linkActivated, !redirected, ["http", "https"].contains(scheme),
           action.modifierFlags.contains(.command) || action.buttonNumber == 4, isClicked(action, in: w) {
            spentInput = lastInput
            decisionHandler(.cancel)
            NSWorkspace.shared.open(url)
            return
        }
        if action.targetFrame?.isMainFrame == true {
            loadIsOwn[ObjectIdentifier(w)] = isOwn(action.sourceFrame, in: w)
            // Some other load, or one on its way to where the site signs in.
            if w === web, let link = ownLink {
                if redirected { ownLink = WebAppRules.ownLink(link, sentTo: url, scope: scope) }
                else if url != link || [.reload, .backForward].contains(action.navigationType) { ownLink = nil }
            }
            if w === web, !redirected, action.navigationType == .linkActivated, WebAppRules.inScope(url, scope: scope),
               isClicked(action, in: w) { ownLink = url }
        }
        // Reload, or Back, on what a form brought: WebKit leaves it to us to ask before it sends the
        // form again. As in Vane's tabs (NavigationState.needsResubmissionConsent).
        if !redirected, action.navigationType == .formResubmitted
            || [.reload, .backForward].contains(action.navigationType)
            && !["GET", "HEAD"].contains(action.request.httpMethod?.uppercased() ?? "GET")
            && action.request.cachePolicy != .returnCacheDataDontLoad {
            guard !resendRefused else { decisionHandler(.cancel); return }
            ask("Send this form again?", "This page was created by submitting a form. Continuing will send the form again and may repeat a purchase or another action.",
                refuse: "Cancel", allow: "Send Again", in: w.window) { [self] yes in
                resendRefused = !yes
                decisionHandler(yes ? .allow : .cancel)
            }
            return
        }
        // Popups are sign-in hops; they may go anywhere. The app's own window stays in scope.
        guard w === web, action.targetFrame?.isMainFrame == true,
              ["http", "https"].contains(scheme), !WebAppRules.inScope(url, scope: scope)
        else { decisionHandler(.allow); return }
        // Out of scope but a redirect or script step of an in-scope load (e.g. a sign-in
        // bounce): let it through; only a user's link click leaves the app. A redirect of
        // that click is a link too, to WebKit.
        if action.navigationType == .linkActivated, !redirected, isClicked(action, in: w),
           !WebAppRules.staysInApp(url, scope: scope, page: shown[ObjectIdentifier(w)]) {
            spentInput = lastInput
            decisionHandler(.cancel); NSWorkspace.shared.open(url)
        } else { decisionHandler(.allow) }
    }

    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        guard WebAppRules.downloads(response.response, canShow: response.canShowMIMEType) else {
            // Only now: until it answers, it may be a file, which the app saves itself.
            if w === web, response.isForMainFrame, ownLink != nil, let url = response.response.url,
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
               !WebAppRules.staysInApp(url, scope: scope, page: shown[ObjectIdentifier(w)]) {
                ownLink = nil
                spentInput = lastInput
                decisionHandler(.cancel)
                NSWorkspace.shared.open(url)
            } else { decisionHandler(.allow) }
            return
        }
        let host = WebAppRules.hostLabel(response.isForMainFrame ? w.url : response.response.url)
        // From the page's own site in a hidden frame: the usual way for a page to save a file.
        let own = response.isForMainFrame && loadIsOwn[ObjectIdentifier(w)] != false
            || host == WebAppRules.hostLabel(shown[ObjectIdentifier(w)])
        DownloadAnswer.gate(response, done: { decisionHandler($0 ? .download : .cancel) }) {
            gateDownload(w, own: own, host: host, done: $0)
        }
    }

    /// mailto:, zoommtg: … belong to other apps, and no page here can load one. Only a link or a
    /// click in the page itself may ask, and the user decides; a frame, or a script that just
    /// goes there, never opens one (smb:, a stream of facetime: links).
    func leavesForAnotherApp(_ action: WKNavigationAction, from w: WKWebView) -> Bool {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased(),
              !["http", "https", "about", "blob", "data", "javascript"].contains(scheme) else { return false }
        if !url.isFileURL, action.sourceFrame.isMainFrame,
           action.navigationType == .linkActivated || says("_isUserInitiated", action) { askToOpen(url, from: w) }
        return true
    }

    /// WebKit's own word on a navigation: that a click or key is behind it, also when the page's
    /// script did the rest (`_isUserInitiated`: a button that sets `location`; as in Vane's tabs,
    /// Popup.userInitiated), or that a server sent it on (`_isRedirect`).
    func says(_ name: String, _ action: NSObject) -> Bool {
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let selector = NSSelectorFromString(name)
        guard action.responds(to: selector), let getter = action.method(for: selector) else { return false }
        return unsafeBitCast(getter, to: Getter.self)(action, selector)
    }

    /// A page opens a window, or a link in the browser, only after a click or key. WebKit forgets
    /// one while the page waits for its server: the page's own window has it for as long as in Chrome.
    func isClicked(_ action: WKNavigationAction, in w: WKWebView) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - menuOpensAt < 5 { menuOpensAt = -5; return true }
        return says("_isUserInitiated", action) || isOwn(action.sourceFrame, in: w) && lastInput != spentInput
            && lastInputWindow != nil && lastInputWindow === w.window && now - lastInput < 5
    }

    /// The page itself, or a frame of its own site in it. A frame without a site (empty host) isn't.
    func isOwn(_ frame: WKFrameInfo, in w: WKWebView) -> Bool {
        frame.isMainFrame || frame.securityOrigin.host.lowercased() == shown[ObjectIdentifier(w)]?.host?.lowercased()
    }

    /// One download per click or key in the page's window, as in the browser; another one,
    /// or one from another site's frame inside the page, asks first, once for the page on
    /// screen. Files that arrive while it asks wait for the answer. Some other sheet already
    /// up (or no window to put one on) refuses it. `host` is who asked: the page, or the
    /// frame inside it.
    func gateDownload(_ w: WKWebView, own: Bool, host: String, done answer: @escaping @MainActor (Bool) -> Void) {
        let site = DownloadSite(page: ObjectIdentifier(w), host: host, own: own), page = shown[site.page]
        if downloadsAllowed.contains(site) { return answer(true) }
        if own, lastInput != 0, lastInput != spentInput,
           lastInputWindow != nil, lastInputWindow === w.window {
            spentInput = lastInput
            return answer(true)
        }
        if let waiting = downloadsWaiting[site] {
            if waiting.count < 200 { downloadsWaiting[site] = waiting + [Once(answer)] } else { answer(false) }
            return
        }
        downloadsWaiting[site] = []
        ask("Allow \(host) to download files?", "This page wants to download a file.", in: w.window) { [self] yes in
            if yes, shown[site.page]?.host == page?.host { downloadsAllowed.insert(site) }
            answer(yes)
            downloadsWaiting.removeValue(forKey: site)?.forEach { $0(yes) }
        }
    }

    /// A sheet for something a page asked for, refused unless the user picks `allow`. False
    /// without a sheet when the window can't show one now.
    func ask(_ title: String, _ detail: String = "", refuse: String = "Don’t Allow", allow allowTitle: String = "Allow",
             in window: NSWindow?, _ answer: @escaping @MainActor (Bool) -> Void) {
        let done = Once(answer)
        guard let window, window.isVisible, window.attachedSheet == nil else { return done(false) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: refuse)
        let allow = alert.addButton(withTitle: allowTitle)
        // Not clickable at once, as in the browser (Downloads).
        hold(allow)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { done(response == .alertSecondButtonReturn) }
        }
    }

    private let held = NSHashTable<NSButton>.weakObjects()
    /// When a pop-up, a page's dialog or full screen last closed: a question starts its wait again then.
    private var uncoveredAt: ContinuousClock.Instant? {
        didSet { held.allObjects.forEach { hold($0) } }
    }
    private func hold(_ button: NSButton) {
        held.add(button)
        button.isEnabled = false
        let from = uncoveredAt
        Task { try? await Task.sleep(for: .milliseconds(500)); if from == uncoveredAt { button.isEnabled = true } }
    }

    /// WebKit's decision, answered exactly once: if AppKit drops the sheet (its popup closed)
    /// without calling back, the request is refused rather than left unanswered.
    final class Once: @unchecked Sendable {
        var answer: (@MainActor (Bool) -> Void)?
        init(_ answer: @escaping @MainActor (Bool) -> Void) { self.answer = answer }
        @MainActor func callAsFunction(_ yes: Bool) { let a = answer; answer = nil; a?(yes) }
        deinit { if let answer { MainActor.assumeIsolated { answer(false) } } }
    }

    /// A new page in a window gets no click made on the one before it.
    func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) {
        if lastInputWindow === w.window { spentInput = lastInput; menuOpensAt = -5 }
        touched.remove(ObjectIdentifier(w))
        if w === web { ownLink = nil }
        downloadsAllowed = downloadsAllowed.filter { $0.page != ObjectIdentifier(w) }
        if w === web, w.url.map({ WebAppRules.inScope($0, scope: scope) }) != true { NSApp.dockTile.badgeLabel = nil }
        show(w.url, in: w)
    }

    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        begin(download, after: navigationAction, in: w)
    }

    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        begin(download, after: navigationResponse, in: w)
    }

    func begin(_ download: WKDownload, after decision: AnyObject, in w: WKWebView) {
        download.delegate = self
        DownloadAnswer.pass(from: decision, to: download)
        // Not before the answer: the question may be on this pop-up's window.
        DownloadAnswer.wait(download) { [weak self, weak w] _ in
            if let self, let w { closeIfBlankPopup(w) }
        }
    }

    /// Download Image and the like in the page's own menu: nothing navigates, so WebKit hands
    /// the file over here, and drops it if nobody takes it. As in Vane's tabs (Engine.swift).
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreateDownload(_ w: WKWebView, download: WKDownload) {
        download.delegate = self
    }

    /// A pop-up opened only to fetch a file would otherwise stay open, empty, as in Chrome
    /// it does not. One that showed a page first is left alone.
    func closeIfBlankPopup(_ w: WKWebView) {
        guard w !== web, w.backForwardList.currentItem.map({ $0.url.absoluteString == "about:blank" }) ?? true,
              let popup = popups.first(where: { $0.value === w })?.key else { return }
        // After WebKit's callback returns, as Vane's tabs do: not while it is still using the view.
        Task { @MainActor in popup.close() }
    }

    /// As the browser does (Downloads.quarantine): Gatekeeper checks the file before it
    /// first opens, and Finder shows where it came from.
    static func quarantine(_ file: URL, source: URL?, page: URL?) {
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: name,
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        if let id = Bundle.main.bundleIdentifier { properties[kLSQuarantineAgentBundleIdentifierKey as String] = id }
        func web(_ url: URL?) -> URL? { ["http", "https"].contains(url?.scheme?.lowercased() ?? "") ? url : nil }
        if let source = web(source) { properties[kLSQuarantineDataURLKey as String] = source }
        if let page = web(page) { properties[kLSQuarantineOriginURLKey as String] = page }
        do { try (file as NSURL).setResourceValue(properties, forKey: .quarantinePropertiesKey) }
        catch { NSLog("[vane] could not quarantine download: error %ld", (error as NSError).code) }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        // One of several a page started may still wait for "Allow … to download files?".
        let allowed: Bool = await withCheckedContinuation { answered in
            DownloadAnswer.wait(download) { answered.resume(returning: $0) }
        }
        guard allowed, download.delegate != nil else { return nil }     // or it failed meanwhile
        let target = destination(for: suggestedFilename)
        // The site's error page, not the file. As in Vane's tabs (Downloads.refusal).
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 {
            // After WebKit has its answer: the alert may hold this app up.
            Task { @MainActor in couldNotDownload(target, "The site could not send this file (error \(status)).") }
            return nil
        }
        downloads[ObjectIdentifier(download)] = target
        return target
    }

    /// A free name in the Downloads folder.
    func destination(for suggested: String) -> URL {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let name = FileName.safe((suggested as NSString).lastPathComponent)
        let (stem, ext) = FileName.parts(name.isEmpty ? "download" : name)
        var target = folder.appendingPathComponent(stem + ext), n = 2
        while FileManager.default.fileExists(atPath: target.path) || downloads.values.contains(target) {
            target = folder.appendingPathComponent("\(stem) \(n)\(ext)"); n += 1
        }
        return target
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let file = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        saved(file, source: download.originalRequest?.url, page: download.webView?.url)
    }

    /// The Dock's Downloads stack bounces.
    func saved(_ file: URL, source: URL?, page: URL?) {
        Self.quarantine(file, source: source, page: page)
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: file.path)
    }

    /// The save button of WebKit's PDF viewer, which hands over the document and does nothing
    /// else. As in Vane's tabs (Engine.swift).
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func savePDF(_ w: WKWebView, data: Data, suggestedFilename: String, mimeType: String, originatingURL: URL?) {
        let file = destination(for: suggestedFilename)
        do { try data.write(to: file, options: .atomic) } catch {
            return couldNotDownload(file, error.localizedDescription)
        }
        saved(file, source: originatingURL, page: w.url)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let file = downloads.removeValue(forKey: ObjectIdentifier(download))
        // WebKit writes under the real name, and nothing here can resume it.
        if let file { try? FileManager.default.removeItem(at: file) }
        download.delegate = nil
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        // Nothing before the answer it waits for, nor after a no.
        DownloadAnswer.wait(download) { [weak self] yes in
            if yes { self?.couldNotDownload(file, error.localizedDescription) }
        }
    }

    func couldNotDownload(_ file: URL?, _ reason: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t download \(file.map { "“\($0.lastPathComponent)”" } ?? "the file")"
        alert.informativeText = reason
        if window.isVisible { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// When each page (the app's own or a pop-up's) last crashed and was reloaded.
    var lastCrashReload: [ObjectIdentifier: Date] = [:]

    /// The page's process died (a crash, or macOS reclaiming memory): WebKit leaves a blank
    /// window. Reload it as Safari does, but not a page that crashes again straight away.
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        guard w === web || popups.values.contains(where: { $0 === w }) else { return }
        if w === web { NSApp.dockTile.badgeLabel = nil }
        if let last = lastCrashReload[ObjectIdentifier(w)], Date().timeIntervalSince(last) < 10 { return }
        lastCrashReload[ObjectIdentifier(w)] = Date()
        w.reload()
    }

    /// The app's own page, or a pop-up's, could not load (offline, say). Shown at the address
    /// that failed, so Reload tries it again.
    func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        let e = error as NSError
        // Replaced by another load, turned into a download, or handled elsewhere.
        if e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain", [102, 204].contains(e.code) {
            if w === web { ownLink = nil }
            return
        }
        guard let url = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        if w === web, ownLink != nil {
            ownLink = nil
            if !WebAppRules.staysInApp(url, scope: scope, page: shown[ObjectIdentifier(w)]) {
                spentInput = lastInput
                NSWorkspace.shared.open(url)
                return
            }
        }
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        w.loadSimulatedRequest(URLRequest(url: url), responseHTML: """
            <!doctype html><html><head><meta charset="utf-8"><title>\(escape(url.host ?? ""))</title>
            <style>:root { color-scheme: light dark } body { font: 15px -apple-system; text-align: center; margin: 30vh 2em 0 }</style>
            </head><body><p>\(escape(url.host ?? "This page")) couldn’t be opened.</p><p>\(escape(e.localizedDescription))</p>
            <p><a href="\(escape(url.absoluteString))" onclick="location.reload(); return false">Try Again</a></p>
            <script>addEventListener("online", () => location.reload())</script></body></html>
            """)
    }

    // MARK: The browser's own sign-in

    /// Sites whose sign-in was cancelled, until a page starts loading again.
    var signInRefused: Set<String> = []

    func webView(_ w: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        signInRefused = []
        printRefused = false
    }

    /// A page's print panel closed: until the next click, key press or page load its `print()`
    /// is ignored, so a page printing in a loop cannot hold the app.
    var printRefused = false

    /// The same for "Send this form again?", which a page could otherwise put up in a loop.
    var resendRefused = false

    /// A page's own `window.print()` (a site's Print button). WebKit has no public delegate
    /// call for it, and without one it does nothing. As in Vane's tabs (PageDialogs.swift).
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func printFrame(_ w: WKWebView, frame: AnyObject, firstPage: CGSize,
                    completionHandler: @escaping @MainActor () -> Void) {
        let selector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
        guard !printRefused, printDone == nil, let window = w.window, window.isVisible, window.attachedSheet == nil,
              w.responds(to: selector),
              let operation = w.perform(selector, with: NSPrintInfo.shared, with: frame)?
                  .takeUnretainedValue() as? NSPrintOperation else { completionHandler(); return }
        // WebKit hands back a print view with no size; left alone it prints a blank sheet.
        operation.view?.frame = w.bounds
        printDone = completionHandler
        operation.runModal(for: window, delegate: self,
                           didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    /// The page stands still until its print panel is answered.
    var printDone: (@MainActor () -> Void)?

    @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        printRefused = true
        let done = printDone
        printDone = nil
        done?()
    }

    /// HTTP Basic, Digest and NTLM (a router, an intranet page): WebKit turns these down
    /// unless its delegate asks. Only the page's own site may ask, not something in it.
    func webView(_ w: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard !space.isProxy(), [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                                 NSURLAuthenticationMethodNTLM].contains(space.authenticationMethod)
        else { return (.performDefaultHandling, nil) }
        let site = "\(space.protocol ?? "")://\(space.host):\(space.port)"
        // Going on without a login shows the site's own refusal, as in Vane.
        guard let page = w.url, let origin = URL(string: site), WebAppRules.inScope(page, scope: origin),
              !signInRefused.contains(site), let window = w.window, window.isVisible
        else { return (.useCredential, nil) }
        let alert = NSAlert()
        alert.messageText = "“\(space.host)” requires a username and password"
        alert.informativeText = [challenge.previousFailureCount > 0 ? "The last attempt was rejected." : nil,
                                 space.protocol == "http" ? "This connection is not encrypted, so the password is sent in the clear." : nil]
            .compactMap { $0 }.joined(separator: "\n")
        let user = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        user.placeholderString = "Username"
        user.setAccessibilityLabel("Username")
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        password.placeholderString = "Password"
        password.setAccessibilityLabel("Password")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(user)
        box.addSubview(password)
        user.nextKeyView = password
        alert.accessoryView = box
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = user
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn, !(user.stringValue.isEmpty && password.stringValue.isEmpty) else {
            signInRefused.insert(site)
            return (.useCredential, nil)
        }
        return (.useCredential, URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession))
    }

    // MARK: Pages the site opens

    func webView(_ w: WKWebView, createWebViewWith config: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Before there is a window, or an empty one stays behind.
        if leavesForAnotherApp(action, from: w) || !isClicked(action, in: w) { return nil }
        // A plain link with target=_blank: in scope it stays here, else the browser.
        // A page's own blob: or data: opens as a window: nothing else can open one.
        if action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            // A pop-up's own site is no reason to replace the page in the main window.
            if WebAppRules.staysInApp(url, scope: scope, page: w === web ? shown[ObjectIdentifier(w)] : nil) {
                ownLink = url
                web.load(action.request)
                showWindow()   // clicked in a pop-up, it may be behind that, or closed
            }
            else { spentInput = lastInput; NSWorkspace.shared.open(url) }
            return nil
        }
        // `window.open(…, "noopener")` is how many sites follow their outgoing links: the window can
        // tell the page nothing, and another site's page belongs in the browser. Not a sign-in, which needs the app's cookies.
        if action.navigationType == .other, let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           action.responds(to: NSSelectorFromString("_hasOpener")), !says("_hasOpener", action),
           !WebAppRules.staysInApp(url, scope: scope, page: w === web ? shown[ObjectIdentifier(w)] : nil),
           !WebAppRules.signsIn(url, scope: scope), !WebAppRules.asksToSignIn(url) {
            spentInput = lastInput
            NSWorkspace.shared.open(url)
            return nil
        }
        let child = page(config)
        child.navigationDelegate = self
        child.uiDelegate = self
        let size = NSSize(width: windowFeatures.width?.doubleValue ?? 520, height: windowFeatures.height?.doubleValue ?? 640)
        let popup = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        popup.isReleasedWhenClosed = false
        popup.contentView = child
        popup.delegate = self
        popup.center()
        popup.makeKeyAndOrderFront(nil)
        popups[popup] = child
        // The click that opened it goes with it, for a window opened only to fetch a file.
        if isOwn(action.sourceFrame, in: w), let from = w.window, lastInputWindow === from { lastInputWindow = popup }
        // Until it commits a page of its own, a popup shows what its opener writes in it.
        shown[ObjectIdentifier(child)] = url(of: action.sourceFrame.securityOrigin)
        watch(child)
        return child
    }

    /// A link or script that names a window already open, or focuses one: once for each click or
    /// key in the page in use.
    @objc(_focusWebView:)
    func focusWebView(_ w: WKWebView) {
        guard ProcessInfo.processInfo.systemUptime - lastInput < 5, lastInput != focusedInput,
              let key = NSApp.keyWindow, key === lastInputWindow, key.attachedSheet == nil else { return }
        focusedInput = lastInput
        w.window?.makeKeyAndOrderFront(nil)
    }

    func webViewDidClose(_ w: WKWebView) {
        if w === leaving, leaveWaiting != nil { return }   // WebKit's answer to `pageObjects`, not the page's own close
        if let popup = popups.first(where: { $0.value === w })?.key { popup.close() }
    }

    /// Sites whose dialogs the user turned off until the app quits, and when each site's
    /// last one closed (the same rule as Vane's PageDialogPolicy).
    var dialogsRefused: Set<String> = []
    var dialogClosed: [String: ContinuousClock.Instant] = [:]

    /// alert(), confirm() and prompt(): titled with the frame's own site, the page's text below.
    /// True for OK.
    func pageDialog(_ message: String, _ w: WKWebView, _ frame: WKFrameInfo,
                    cancellable: Bool, field: NSTextField? = nil) -> Bool {
        let site = frame.securityOrigin.host
        guard !dialogsRefused.contains(site) else { return false }
        let alert = NSAlert()
        alert.messageText = WebAppRules.dialogTitle(host: site, mainFrame: frame.isMainFrame, page: shown[ObjectIdentifier(w)])
        alert.informativeText = WebAppRules.dialogText(message)
        alert.addButton(withTitle: "OK")
        if cancellable { alert.addButton(withTitle: "Cancel") }
        if let field {
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        if let last = dialogClosed[site], ContinuousClock.now - last < .seconds(10) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this site show more dialogs until the app quits"
        }
        let accepted = alert.runModal() == .alertFirstButtonReturn
        uncoveredAt = .now
        dialogClosed[site] = .now
        if alert.suppressionButton?.state == .on { dialogsRefused.insert(site) }
        return accepted
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = pageDialog(message, w, frame, cancellable: false)
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        pageDialog(message, w, frame, cancellable: true)
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = WebAppRules.fieldText(defaultText)
        field.setAccessibilityLabel(prompt)
        return pageDialog(prompt, w, frame, cancellable: true, field: field) ? field.stringValue : nil
    }

    func webView(_ w: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        if parameters.allowsDirectories, UploadPanel.directoryUploadsUnavailable() {
            let alert = NSAlert()
            alert.messageText = "Folder uploads unavailable"
            alert.informativeText = "This version of macOS can stop the page before a folder upload reaches the website. Use the website’s individual-file upload option, or try another browser."
            alert.runModal()
            return nil
        }
        let panel = NSOpenPanel()
        UploadPanel.configure(panel, for: parameters)
        return panel.runModal() == .OK ? panel.urls : nil
    }

    // MARK: The number on the Dock icon

    /// `navigator.setAppBadge` (see `badgeScript`), for an app on HTTPS or this Mac. Pop-ups
    /// share it.
    func offerBadge(in config: WKWebViewConfiguration) {
        guard scope.scheme?.lowercased() == "https" || ["localhost", "127.0.0.1"].contains(scope.host) else { return }
        config.userContentController.addUserScript(WKUserScript(source: WebAppRules.badgeScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true, in: .page))
        config.userContentController.add(self, contentWorld: .page, name: WebAppRules.badgeMessage)
    }

    /// Any page or frame can post here, so only what the app's own page on screen says counts;
    /// one just left can still be heard.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let w = message.webView, let page = shown[ObjectIdentifier(w)],
              WebAppRules.inScope(page, scope: scope),
              let site = url(of: message.frameInfo.securityOrigin), WebAppRules.inScope(page, scope: site) else { return }
        NSApp.dockTile.badgeLabel = WebAppRules.badgeLabel(message.body)
    }

    func url(of origin: WKSecurityOrigin) -> URL? {
        URL(string: "\(origin.protocol)://\(origin.host)" + (origin.port == 0 ? "" : ":\(origin.port)"))
    }

    // MARK: Pointer

    /// `requestPointerLock`, as in Vane's own tabs (Engine.swift).
    @objc(_webViewDidRequestPointerLock:completionHandler:)
    func pointerLockRequested(_ w: WKWebView, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard w.window?.isKeyWindow == true else { return completionHandler(false) }
        completionHandler(true)
        // In full screen the notice that says so stays, whatever the page does with the pointer.
        if w.fullscreenState == .inFullscreen { return noticeFullscreen(w) }
        showNotice(WebAppRules.pointerNotice(shown[ObjectIdentifier(w)]), over: w)
        pointerNotice = notice
    }

    @objc(_webViewDidLosePointerLock:)
    func pointerLockLost(_ w: WKWebView) {
        guard let shown = pointerNotice, shown === notice else { return }
        shown.orderOut(nil)
        notice = nil
    }

    // MARK: Location

    /// WebKit asks for the camera and microphone itself, but refuses the location unless its
    /// delegate answers. Allow is remembered; Don't Allow only until the app quits, because
    /// there is no other place to change it.
    var locationRefused: Set<String> = []

    func askLocation(_ origin: WKSecurityOrigin, _ decide: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let site = "\(origin.protocol)://\(origin.host):\(origin.port)", key = "location." + site
        if UserDefaults.standard.bool(forKey: key) { return decide(.grant) }
        guard !locationRefused.contains(site), window.isVisible, window.attachedSheet == nil else { return decide(.deny) }
        ask("Allow \(origin.host) to use your location?", in: window) { [self] in
            if $0 { UserDefaults.standard.set(true, forKey: key); decide(.grant) }
            else { locationRefused.insert(site); decide(.deny) }
        }
    }

    /// macOS 26 WebKit's name for it, as in Vane's own tabs (Engine.swift).
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func legacyLocationPermission(_ w: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                                  decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        askLocation(origin, decisionHandler)
    }

    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    func webView(_ w: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        askLocation(origin, decisionHandler)
    }
    #endif

    func askToOpen(_ url: URL, from w: WKWebView) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        let name = FileManager.default.displayName(atPath: app.path)
        ask("Open “\((name as NSString).deletingPathExtension)”?", "This page wants to open a link in another app.",
            refuse: "Cancel", allow: "Open", in: w.window) { if $0 { NSWorkspace.shared.open(url) } }
    }

    // MARK: Menu

    /// Vane would route the page straight back here (it is in this app's scope), so it
    /// skips routing for urls a web app sends to itself; see URLHandling.
    @objc func openInVane(_ sender: Any?) {
        if let url = front.url, let vane { Self.open(url, in: vane) }
    }
    var vane: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.github.notnaki.vane") }
    static func open(_ url: URL, in vane: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: vane, configuration: NSWorkspace.OpenConfiguration())
    }
    /// A web view whose menu searches in Vane, not Safari; WebKit's own item stays if Vane is gone.
    func page(_ config: WKWebViewConfiguration) -> WKWebView {
        let page = SearchMenuWebView(frame: .zero, configuration: config)
        if vane != nil {
            page.searchText = { [weak self] text in
                if let vane = self?.vane, let url = WebAppRules.searchRequest(text) { Self.open(url, in: vane) }
            }
        }
        return page
    }
    /// The page's own print operation: `NSView.printView` prints only what WebKit has drawn.
    @objc func printPage(_ sender: Any?) {
        guard let key = NSApp.keyWindow, let page = key === window ? web : popups[key] else { return }
        let operation = page.printOperation(with: .shared)
        // WebKit hands back a print view with no size; left alone it prints a blank sheet.
        operation.view?.frame = page.bounds
        operation.runModal(for: key, delegate: nil, didRun: nil, contextInfo: nil)
    }
    @objc func goHome(_ sender: Any?) { web.load(URLRequest(url: start)); showWindow() }
    /// The page these commands mean: a pop-up's when its window is in front.
    private var front: WKWebView { NSApp.keyWindow.flatMap { popups[$0] } ?? web }
    @objc func zoomIn(_ sender: Any?) { zoom(to: min(front.pageZoom + 0.1, 3)) }
    @objc func zoomOut(_ sender: Any?) { zoom(to: max(front.pageZoom - 0.1, 0.5)) }
    @objc func actualSize(_ sender: Any?) { zoom(to: 1); front.magnification = 1 }
    /// The main window opens at the size it was left at, as a site does in Vane.
    private func zoom(to level: CGFloat) {
        front.pageZoom = level
        if front === web { UserDefaults.standard.set(Double(level), forKey: "pageZoom") }
    }

    func menu() -> NSMenu {
        let name = Self.name
        func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = NSMenu(title: title)
            items.forEach { item.submenu!.addItem($0) }
            return item
        }
        func it(_ title: String, _ action: Selector?, _ key: String = "",
                _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = target
            return item
        }
        // ⌘= is ⌘+ without Shift, as in Vane (Keybindings.aliases).
        let unshifted = it("Zoom In", #selector(zoomIn(_:)), "=", target: self)
        unshifted.isHidden = true
        unshifted.allowsKeyEquivalentWhenHidden = true
        let root = NSMenu()
        root.addItem(sub(name, [
            it("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            it("Open in Vane", #selector(openInVane(_:)), "o", [.command, .shift], target: self),
            .separator(),
            it("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            it("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            it("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            it("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        root.addItem(sub("File", [
            it("Close Window", #selector(NSWindow.performClose(_:)), "w"),
            it("Print…", #selector(printPage(_:)), "p", target: self),
        ]))
        root.addItem(sub("Edit", [
            it("Undo", Selector(("undo:")), "z"),
            it("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            it("Cut", #selector(NSText.cut(_:)), "x"),
            it("Copy", #selector(NSText.copy(_:)), "c"),
            it("Paste", #selector(NSText.paste(_:)), "v"),
            it("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        root.addItem(sub("View", [
            it("Reload Page", #selector(WKWebView.reload(_:)), "r"),
            .separator(),
            it("Actual Size", #selector(actualSize(_:)), "0", target: self),
            it("Zoom In", #selector(zoomIn(_:)), "+", target: self),
            unshifted,
            it("Zoom Out", #selector(zoomOut(_:)), "-", target: self),
            .separator(),
            it("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ]))
        root.addItem(sub("History", [
            it("Back", #selector(WKWebView.goBack(_:)), "["),
            it("Forward", #selector(WKWebView.goForward(_:)), "]"),
            it("Home", #selector(goHome(_:)), "h", [.command, .shift], target: self),
        ]))
        let window = sub("Window", [
            it("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            it("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        NSApp.windowsMenu = window.submenu
        root.addItem(window)
        return root
    }
}

let app = NSApplication.shared
let delegate = WebApp()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
