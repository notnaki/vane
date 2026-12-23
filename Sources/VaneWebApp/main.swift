import AppKit
import WebKit

// The host every site web app runs: one window, one page, no browser chrome. Vane copies this
// bundle to ~/Applications/<Name>.app and writes the site into its Info.plist (see
// WebAppRules and the WebAppInstaller service). Compiled by make-app.sh with
// Sources/VaneCore/WebApps.swift; it must stay small and never import Vane's modules.
//
// ponytail: no find-in-page, no URL field, no notifications in v1. See the design doc.

@MainActor final class WebApp: NSObject, NSApplicationDelegate, NSWindowDelegate,
                                WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let start: URL
    let scope: URL
    var window: NSWindow!
    var web: WKWebView!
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
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ""
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        window.setFrameAutosaveName("main")
        window.delegate = self
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        window.makeKeyAndOrderFront(nil)
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            self?.printRefused = false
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
                let cookies = WebAppRules.decodeCookies(json)
                if !launched { launchCookies += cookies }
                else {
                    window.makeKeyAndOrderFront(nil)
                    Task { await importCookies(cookies); web.load(URLRequest(url: start)) }
                }
            } else if WebAppRules.inScope(url, scope: scope) {
                if !launched { launchURL = url }
                else { web.load(URLRequest(url: url)); window.makeKeyAndOrderFront(nil) }
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func windowWillClose(_ note: Notification) {
        guard let closing = note.object as? NSWindow else { return }
        if closing === window { closed = true; web.pauseAllMediaPlayback(completionHandler: nil) }
        else if let child = popups.removeValue(forKey: closing) { lastCrashReload[ObjectIdentifier(child)] = nil }
    }

    func windowDidBecomeKey(_ note: Notification) {
        if note.object as? NSWindow === window { closed = false }
    }

    /// A file cut short by quitting looks like a whole one, so ask, and leave none behind.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard !downloads.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit and stop downloading?"
        alert.informativeText = "Files that haven’t finished downloading are deleted."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        // Only what is still running now: the question may have been up for a while.
        for file in downloads.values { try? FileManager.default.removeItem(at: file) }
        return .terminateNow
    }

    // MARK: Navigation

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        let scheme = url.scheme?.lowercased() ?? ""
        if !["http", "https", "about", "blob", "data"].contains(scheme) {
            // mailto:, zoommtg: … belong to other apps. Only a click in the page itself
            // may ask, and the user decides; a frame or script never opens one (smb:, a
            // stream of facetime: links).
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, action.sourceFrame.isMainFrame { askToOpen(url) }
            return
        }
        if action.shouldPerformDownload { decisionHandler(.download); return }
        // Popups are sign-in hops; they may go anywhere. The app's own window stays in scope.
        guard w === web, action.targetFrame?.isMainFrame == true,
              ["http", "https"].contains(scheme), !WebAppRules.inScope(url, scope: scope)
        else { decisionHandler(.allow); return }
        // Out of scope but a redirect or script step of an in-scope load (e.g. a sign-in
        // bounce): let it through; only a user's link click leaves the app.
        if action.navigationType == .linkActivated, !WebAppRules.signsIn(url, scope: scope) {
            decisionHandler(.cancel); NSWorkspace.shared.open(url)
        } else { decisionHandler(.allow) }
    }

    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(WebAppRules.downloads(response.response, canShow: response.canShowMIMEType) ? .download : .allow)
    }

    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        closeIfBlankPopup(w)
    }

    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        closeIfBlankPopup(w)
    }

    /// A pop-up opened only to fetch a file would otherwise stay open, empty, as in Chrome
    /// it does not. One that showed a page first is left alone.
    func closeIfBlankPopup(_ w: WKWebView) {
        guard w !== web, w.backForwardList.currentItem.map({ $0.url.absoluteString == "about:blank" }) ?? true,
              let popup = popups.first(where: { $0.value === w })?.key else { return }
        // After WebKit's callback returns, as Vane's tabs do: not while it is still using the view.
        Task { @MainActor in popup.close() }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let name = FileName.safe((suggestedFilename as NSString).lastPathComponent)
        let (stem, ext) = FileName.parts(name.isEmpty ? "download" : name)
        var target = folder.appendingPathComponent(stem + ext), n = 2
        while FileManager.default.fileExists(atPath: target.path) || downloads.values.contains(target) {
            target = folder.appendingPathComponent("\(stem) \(n)\(ext)"); n += 1
        }
        downloads[ObjectIdentifier(download)] = target
        return target
    }

    /// The Dock's Downloads stack bounces.
    func downloadDidFinish(_ download: WKDownload) {
        guard let file = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: file.path)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let file = downloads.removeValue(forKey: ObjectIdentifier(download))
        // WebKit writes under the real name, and nothing here can resume it.
        if let file { try? FileManager.default.removeItem(at: file) }
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        let alert = NSAlert()
        alert.messageText = "Couldn’t download \(file.map { "“\($0.lastPathComponent)”" } ?? "the file")"
        alert.informativeText = error.localizedDescription
        if window.isVisible { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        guard let title = w.title, !title.isEmpty else { return }
        if w === web { window.subtitle = title }
        // A pop-up's window is otherwise untitled in the Window menu, Mission Control and VoiceOver.
        else if let popup = popups.first(where: { $0.value === w })?.key { popup.title = title }
    }

    /// When each page (the app's own or a pop-up's) last crashed and was reloaded.
    var lastCrashReload: [ObjectIdentifier: Date] = [:]

    /// The page's process died (a crash, or macOS reclaiming memory): WebKit leaves a blank
    /// window. Reload it as Safari does, but not a page that crashes again straight away.
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        guard w === web || popups.values.contains(where: { $0 === w }) else { return }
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
        if e.domain == "WebKitErrorDomain", [102, 204].contains(e.code) { return }
        guard let url = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        w.loadSimulatedRequest(URLRequest(url: url), responseHTML: """
            <!doctype html><html><head><meta charset="utf-8"><title>\(escape(url.host ?? ""))</title>
            <style>:root { color-scheme: light dark } body { font: 15px -apple-system; text-align: center; margin: 30vh 2em 0 }</style>
            </head><body><p>\(escape(url.host ?? "This page")) couldn’t be opened.</p><p>\(escape(e.localizedDescription))</p>
            <p><a href="\(escape(url.absoluteString))" onclick="location.reload(); return false">Try Again</a></p></body></html>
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
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        password.placeholderString = "Password"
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
        // A plain link with target=_blank: in scope it stays here, else the browser.
        // A page's own blob: or data: opens as a window: nothing else can open one.
        if action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            if WebAppRules.inScope(url, scope: scope) || WebAppRules.signsIn(url, scope: scope) { web.load(action.request) }
            else { NSWorkspace.shared.open(url) }
            return nil
        }
        let child = WKWebView(frame: .zero, configuration: config)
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
        return child
    }

    func webViewDidClose(_ w: WKWebView) {
        if let popup = popups.first(where: { $0.value === w })?.key { popup.close() }
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let alert = NSAlert(); alert.messageText = message
        alert.runModal()
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = NSAlert(); alert.messageText = message
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        let alert = NSAlert(); alert.messageText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func webView(_ w: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return panel.runModal() == .OK ? panel.urls : nil
    }

    // MARK: Location

    /// WebKit asks for the camera and microphone itself, but refuses the location unless its
    /// delegate answers. Allow is remembered; Don't Allow only until the app quits, because
    /// there is no other place to change it.
    var locationRefused: Set<String> = []

    func askLocation(_ origin: WKSecurityOrigin, _ decide: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let site = "\(origin.protocol)://\(origin.host):\(origin.port)", key = "location." + site
        if UserDefaults.standard.bool(forKey: key) { return decide(.grant) }
        guard !locationRefused.contains(site), window.isVisible else { return decide(.deny) }
        let alert = NSAlert()
        alert.messageText = "Allow \(origin.host) to use your location?"
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow")
        alert.beginSheetModal(for: window) { [self] in
            if $0 == .alertFirstButtonReturn { UserDefaults.standard.set(true, forKey: key); decide(.grant) }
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

    func askToOpen(_ url: URL) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        let name = FileManager.default.displayName(atPath: app.path)
        let alert = NSAlert()
        alert.messageText = "Open “\((name as NSString).deletingPathExtension)”?"
        alert.informativeText = "This page wants to open a link in another app."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(url) } }
    }

    // MARK: Menu

    /// Vane would route the page straight back here (it is in this app's scope), so it
    /// skips routing for urls a web app sends to itself; see URLHandling.
    @objc func openInVane(_ sender: Any?) {
        guard let url = front.url,
              let vane = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.github.notnaki.vane")
        else { return }
        NSWorkspace.shared.open([url], withApplicationAt: vane, configuration: NSWorkspace.OpenConfiguration())
    }
    /// The page's own print operation: `NSView.printView` prints only what WebKit has drawn.
    @objc func printPage(_ sender: Any?) {
        guard let key = NSApp.keyWindow, let page = key === window ? web : popups[key] else { return }
        let operation = page.printOperation(with: .shared)
        // WebKit hands back a print view with no size; left alone it prints a blank sheet.
        operation.view?.frame = page.bounds
        operation.runModal(for: key, delegate: nil, didRun: nil, contextInfo: nil)
    }
    @objc func goHome(_ sender: Any?) { web.load(URLRequest(url: start)) }
    /// The page these commands mean: a pop-up's when its window is in front.
    private var front: WKWebView { NSApp.keyWindow.flatMap { popups[$0] } ?? web }
    @objc func zoomIn(_ sender: Any?) { front.pageZoom = min(front.pageZoom + 0.1, 3) }
    @objc func zoomOut(_ sender: Any?) { front.pageZoom = max(front.pageZoom - 0.1, 0.5) }
    @objc func actualSize(_ sender: Any?) { front.pageZoom = 1 }

    func menu() -> NSMenu {
        let name = ProcessInfo.processInfo.processName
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
