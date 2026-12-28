import AppKit
import SwiftUI
import WebKit
import vane

// What `ExtensionHost` does for WebKit's controller and for extension API calls: the
// controller's delegate, the extension manager's list, installation lookups, web sign-in
// and `runtime.getContexts`. `vane` keeps the host's state and what the sidebar and pill
// read; everything here runs on an extension call, a load or a user action, never per frame.

/// WebKit asks the host for windows and tabs, popups, options pages, permissions and
/// native messaging. Made the controller's delegate by `ExtensionHooks.adoptDelegate`.
extension ExtensionHost: WKWebExtensionControllerDelegate {
    // MARK: WKWebExtensionControllerDelegate

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        let browsers: [any WKWebExtensionWindow] = myStores
            .filter { context.hasAccessToPrivateData || !$0.isPrivate }
            .map { adapter(for: $0) }
        return browsers + requestedWindows.values.filter { $0.accessible(context) }
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        if let popup = requestedWindows.values.first(where: { $0.accessible(context) && $0.presentation.window.isKeyWindow }) { return popup }
        guard let store = myFocusedStore,
              context.hasAccessToPrivateData || !store.isPrivate else { return nil }
        return adapter(for: store)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        try requireActive(context)
        // Safari app extensions get Safari's APIs: the page flag only hides Vane's Chrome ones,
        // so their bridges refuse here too. The WebKit repairs (`fetch`, `ws.`) still answer.
        if isSafari(context), let url = configuration.url, url.host == context.baseURL.host,
           url.path.hasPrefix("/__vane_"), !ExtensionHooks.isWebKitRepair(url, context.baseURL) {
            throw Failure("Vane does not answer this for Safari app extensions.")
        }
        if let url = configuration.url, url.scheme == context.baseURL.scheme, url.host == context.baseURL.host,
           url.path == "/__vane_callback_error__" {
            let message = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "message" }?.value
            throw Failure(message ?? "Extension call failed.")
        }
        if let request = try ExtensionIdentityAPI.Request(configuration.url, base: context.baseURL) {
            throw Failure(ExtensionIdentityAPI.marker + (await authenticate(request, for: context)))
        }
        if try ExtensionHooks.sidePanelRequest(self, configuration.url, (configuration.parentTab as? ExtTab)?.tab,
                                               (configuration.window as? ExtWindow)?.store, context) {
            return nil
        }
        if let reply = await ExtensionHooks.answer(self, configuration.url, configuration.parentTab as? ExtTab, context) {
            throw Failure(reply)
        }
        if let request = ExtensionDebuggerAPI.Request(configuration.url, base: context.baseURL,
                                                      path: ExtensionTabGroupsAPI.bridgePath) {
            return try await ExtensionHooks.tabGroupsRequest(self, request, configuration.parentTab as? ExtTab,
                                                             configuration.window as? ExtWindow, context)
        }
        if let request = ExtensionDebuggerAPI.Request(configuration.url, base: context.baseURL) {
            // Only a request that drives a tab restarts the clock: an attached extension's
            // event poll comes back every 25 s and would otherwise keep it from ever running out.
            defer { if request.operation == "attach" || request.operation == "sendCommand" { sweepIdleGroups(of: context) } }
            Self.keepAwake(context, during: request.operation)
            return try await debugger.handle(request, tab: configuration.parentTab as? ExtTab, panels: sidePanels, for: context)
        }
        if let url = configuration.url, ExternalApps.isOwn(url.scheme) {
            throw Failure("Extensions cannot navigate to Vane’s internal URLs.")
        }
        // Local files are the user's to open: a tab an extension opened on Vane's own data
        // folder is one a file:/// grant could then read. Stricter than Chrome, which allows
        // it behind a per-extension "file URLs" switch Vane does not have.
        if configuration.url?.isFileURL == true { throw Failure("Extensions cannot open local files.") }
        // A pop-up window the extension opened holds one page: a tab asked for there, or asked
        // for while it is in front, goes to a browser window, as in Chrome.
        if let requested = configuration.window, !(requested is ExtensionRequestedWindow) {
            guard let store = (requested as? ExtWindow)?.store,
                  myStores.contains(where: { $0 === store }),
                  context.hasAccessToPrivateData || !store.isPrivate else {
                throw Failure("The requested extension window is no longer open.")
            }
        }
        // As in Chrome, an extension not allowed in private browsing opens its tabs in an
        // ordinary window even while a private one is in front (`focusedWindowFor` agrees).
        let reachable = myStores.filter { context.hasAccessToPrivateData || !$0.isPrivate }
        let focused = myFocusedStore.flatMap { focused in reachable.contains { $0 === focused } ? focused : nil }
        let store = strip(for: (configuration.window as? ExtWindow)?.store ?? focused
            ?? Windows.current(in: profileID) ?? reachable.last
            ?? Windows.open(profile: ProfileManager.shared.profiles.first { $0.id == profileID }))
        let url = configuration.url
        let owner = url.flatMap { Self.ownsPage($0, context: context) ? context : nil }
        let tab = store.newBlankTab(focus: configuration.shouldBeActive,
                                    as: configuration.shouldBePinned && !store.isLittle ? .pinned : .today, loading: url,
                                    parent: (configuration.parentTab as? ExtTab)?.tab,
                                    extensionContext: store.isPrivate ? nil : owner)
        // WebKit fills the index in with the tab count when the extension named none: that of
        // its own window, which is not always this one (`strip`).
        if (configuration.window as? ExtWindow)?.store === store { ExtensionHooks.placeTab(self, tab, configuration.index, store) }
        sync()
        let made = adapter(for: tab, in: store)
        if configuration.shouldBeMuted { try? await made.setMuted(true, for: context) }
        return made
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionWindow)? {
        try requireActive(context)
        guard !configuration.shouldBePrivate || context.hasAccessToPrivateData else {
            throw Failure("This extension does not have access to private windows.")
        }
        guard !configuration.tabURLs.contains(where: { ExternalApps.isOwn($0.scheme) }) else {
            throw Failure("Extensions cannot navigate to Vane’s internal URLs.")
        }
        guard !configuration.tabURLs.contains(where: \.isFileURL) else {
            throw Failure("Extensions cannot open local files.")
        }
        // A site in a popup, a sign-in most often, opens in an ordinary window.
        if configuration.windowType == .popup, !["http", "https"].contains(configuration.tabURLs.first?.scheme?.lowercased() ?? "") {
            guard !configuration.shouldBePrivate, configuration.windowState == .normal,
                  configuration.tabs.isEmpty, configuration.tabURLs.count == 1,
                  let url = configuration.tabURLs.first,
                  url.scheme == context.baseURL.scheme, url.host == context.baseURL.host,
                  url.port == context.baseURL.port, url.user == nil, url.password == nil,
                  let cfg = context.webViewConfiguration else {
                throw Failure("Extension popup windows support one page from the owning extension, without moved tabs or private/window-state changes.")
            }
            let parent = myFocusedStore ?? frontmostStore
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 500), configuration: cfg)
            userAgent.track(web)
            let presentation = ExtensionWindowPresentation(web: web, context: context,
                parentStore: parent, parentTab: nil, title: context.webExtension.displayName ?? "Extension",
                requestedFrame: configuration.frame) { [weak self] closed in
                    guard let self, let adapter = self.requestedWindows.removeValue(forKey: ObjectIdentifier(closed)) else { return }
                    if context.isLoaded {
                        context.didCloseTab(adapter.tab, windowIsClosing: true)
                        context.didCloseWindow(adapter)
                        self.sync()
                    }
                }
            presentation.openExternal = { [weak self, weak parent] url in
                guard let self, let store = parent ?? self.myFocusedStore ?? self.myStores.first else { return }
                store.newBlankTab().navigate(to: url)
            }
            configurePageUI(web, context: context, window: presentation.window)
            let adapter = ExtensionRequestedWindow(presentation)
            requestedWindows[ObjectIdentifier(presentation)] = adapter
            context.didOpenWindow(adapter)
            context.didOpenTab(adapter.tab)
            context.didActivateTab(adapter.tab, previousActiveTab: nil)
            web.load(URLRequest(url: url))
            presentation.show(focused: configuration.shouldBeFocused)
            return adapter
        }
        // Windows on one Space show the same tabs, so a tab "moves" to a new window by being
        // the one that window opens on. A private or Little Vane tab belongs to its window.
        let moved = try configuration.tabs.first.map { asked -> (tab: Tab, space: Space) in
            guard let shim = asked as? ExtTab, let tab = shim.tab, let source = shim.store,
                  !configuration.shouldBePrivate, !source.isPrivate, !source.isLittle, let space = source.currentSpace else {
                throw Failure("This tab can’t be moved to another window.")
            }
            return (tab, space)
        }
        let store = Windows.open(isPrivate: configuration.shouldBePrivate,
                                 urls: configuration.tabURLs,
                                 profile: ProfileManager.shared.profiles.first { $0.id == profileID },
                                 space: moved?.space, focus: configuration.shouldBeFocused)
        for tab in store.everyTab {
            guard !tab.isPrivate, tab.extensionPageContext !== context, let url = tab.currentURL,
                  configuration.tabURLs.contains(url), Self.ownsPage(url, context: context) else { continue }
            tab.navigate(to: url, ownedBy: context)
        }
        if let moved {
            store.palette = nil
            store.current = moved.tab.id
        }
        if !configuration.frame.isNull, let window = store.window {
            window.setFrame(ExtensionWindowPresentation.normalizedFrame(configuration.frame, fallback: window.frame,
                                                                        screen: window.screen ?? NSScreen.main, keepsPlace: true),
                            display: true)
        }
        sync()
        let window = adapter(for: store)
        if configuration.windowState != .normal { try? await window.setWindowState(configuration.windowState, for: context) }
        return window
    }

    /// The options page lives at an extension URL, and WebKit cancels those in any
    /// web view not built from `context.webViewConfiguration`. A Vane Tab builds its own
    /// configuration, so the page cannot go in a tab — it gets its own window instead.
    /// ponytail: separate window rather than tab-with-swapped-web-view. Upgrade path is the
    /// web-view swap Apple documents, once Tab can be told to adopt a foreign configuration.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor context: WKWebExtensionContext) async throws {
        try requireActive(context)
        guard let url = context.optionsPageURL, let cfg = context.webViewConfiguration else {
            // Silent before: the menu offered Options and nothing came up.
            NSLog("[vane] extension options did not open: %@",
                  context.optionsPageURL == nil ? "no options page" : "no web view configuration")
            return
        }
        if let existing = pages.first(where: { $0.context === context && $0.window.isVisible }) {
            Trace.note("options window reused")
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        present(url, cfg, context: context, title: context.webExtension.displayName ?? "Extension Options")
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        // Consume readiness synchronously: an async hop could run after closePopup()
        // and reading action.popupWebView then would create a new page.
        do {
            try popupReady(action, context: context)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    private func popupReady(_ action: WKWebExtension.Action, context: WKWebExtensionContext) throws {
        // Taken first, whatever happens next: an anchor left in the table would come up
        // under the *next* popup, on a button nobody pressed.
        try requireActive(context)
        let tab = subject(of: action)
        let key = ActionKey(context, tab)
        let anchor = anchors.removeValue(forKey: key)
        let name = context.webExtension.displayName ?? "An extension"
        guard let web = popupWebView(for: action) else {
            throw Failure("“\(name)” has no popup to show.")
        }
        let parent = tab.flatMap { store(holding: $0) }
            ?? myStores.first { $0.window === anchor?.owner } ?? frontmostStore
        guard let parent else {
            throw Failure("There is no window open to show “\(name)”'s popup in.")
        }
        if let existing = actionWindows[key], existing.web === web { existing.show(); return }
        for presentation in Array(actionWindows.values) { presentation.close() }
        // An auto-hidden Little Vane or Peek bar stays up while its popup is in use (key):
        // a popup left behind the page must not hold the bar forever.
        weak let heldStore = parent
        var holding = false
        func hold(_ on: Bool) {
            guard on != holding else { return }
            holding = on
            heldStore?.barHeld += on ? 1 : -1
        }
        hold(true)
        let presentation = ExtensionWindowPresentation(web: web, context: context, action: action,
            parentStore: parent, parentTab: tab, title: name,
            anchor: anchor?.owner === parent.window ? anchor : nil) { [weak self] closed in
                hold(false)
                if self?.actionWindows[key] === closed { self?.actionWindows[key] = nil }
            }
        actionWindows[key] = presentation
        // Install file selection after the compact owner and SDK-forwarding proxy
        // exist. The unused SDK popover is not this view's presentation owner.
        configurePageUI(web, context: context, window: presentation.window)
        presentation.focusChanged = { [weak self, weak presentation] in
            if presentation?.usesActionAnchor == true { self?.setNeedsSync() }
            else { self?.sync() }
            hold(presentation?.window.isKeyWindow == true)
        }
        presentation.show()
    }

    /// Live badges and icons. WebKit says when an extension has changed its action, so the
    /// pill's glyph and the popover's row redraw off that rather than off a timer.
    ///
    /// Two guards, because an extension counting in the background fires this per tab per
    /// tick and every bump rebuilds a `SiteControlModel` for each window's pill and any open
    /// popover: a change to a tab nobody is looking at is dropped outright, and the ones that
    /// survive are coalesced into a single bump per turn of the loop.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        guard installed.contains(where: { $0 === context }) else { return }
        let tab = subject(of: action)
        forget(context, tab: .some(tab?.id))
        guard drawn(tab) else { return }
        guard !bumpScheduled else { return }
        bumpScheduled = true
        Task { @MainActor in
            bumpScheduled = false
            SiteChanges.shared.bump()
        }
    }

    // Both methods are permanent: absence lets WebKit forward signed Safari
    // app sources through NSExtension. No native host is ever looked up here.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                sendMessage _: Any, toApplicationWithIdentifier _: String?,
                                for context: WKWebExtensionContext) async throws -> Any? {
        if !invalidated, context.isLoaded {
            try? await nativeMessagingDenial.wait(contextID: ObjectIdentifier(context))
        }
        throw ExtensionNativeMessagingErrors.unavailable()
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                connectUsing _: WKWebExtension.MessagePort,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor [weak self, weak context] in
            if let self, let context, !self.invalidated, context.isLoaded {
                try? await self.nativeMessagingDenial.wait(contextID: ObjectIdentifier(context))
            }
            completionHandler(ExtensionNativeMessagingErrors.unavailable())
        }
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) {
        let supported = permissions.filter { !ExtensionDiagnostics.unsupportedPermissions.contains($0.rawValue) }
        return await askTogether(context, supported.map(\.rawValue)) ? (supported, nil) : ([], nil)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<URL>, Date?) {
        // Never a dialog: WebKit asks this for the address of every open tab each time an
        // extension with `tabs` and no sites lists them. Chrome asks only on
        // `permissions.request`, which comes to the other two; the addresses `tabs` does
        // allow come from `ExtensionTabGroupsAPI.script`.
        ([], nil)
    }

    /// `tabs.move`. WebKit asks its delegate by this selector, which the SDK does not declare,
    /// and calls the API "not implemented" without it.
    @objc(_webExtensionController:moveTabs:toIndex:inWindow:forExtensionContext:completionHandler:)
    package func webExtensionController(_ controller: WKWebExtensionController, moveTabs tabs: [any WKWebExtensionTab],
                                        toIndex index: UInt, inWindow window: any WKWebExtensionWindow,
                                        forExtensionContext context: WKWebExtensionContext,
                                        completionHandler: @escaping ((any Error)?) -> Void) {
        do {
            try requireActive(context)
            guard let store = (window as? ExtWindow)?.store else { throw Failure("No window with that id.") }
            let moved = try tabs.map { try tabGroups.resolve($0 as? ExtTab, for: context).tab }
            try tabGroups.moveTabs(moved, to: Int(clamping: index), in: store)
            sync()
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>, Date?) {
        await askForSites(patterns, for: context) ? (patterns, nil) : ([], nil)
    }
}

// MARK: - Delegate helpers

extension ExtensionHost {
    /// The Tab behind an action, when WebKit says which one it is about.
    func subject(of action: WKWebExtension.Action) -> Tab? {
        (action.associatedTab as? ExtTab)?.tab
    }

    /// `permissions.request` for permissions and sites comes as two questions in one turn, of
    /// which WebKit takes both answers or neither: one dialog names them all.
    func askTogether(_ context: WKWebExtensionContext, _ what: [String]) async -> Bool {
        guard !what.isEmpty else { return false }
        let key = ObjectIdentifier(context)
        if let open = asking[key] {
            asking[key]?.what += what
            return await open.answer.value
        }
        let answer = Task { @MainActor in ask(context, asking.removeValue(forKey: key)?.what ?? []) }
        asking[key] = (what, answer)
        let allowed = await answer.value
        if allowed { refusedSites.remove(key) }
        return allowed
    }

    /// `permissions.request` for sites that include one the extension already has: WebKit says
    /// yes to those without asking, or allowing them (`ExtensionChromiumGaps.script`).
    func requestSites(_ origins: [String], for context: WKWebExtensionContext) async throws -> Bool {
        let sites = try origins.map { try WKWebExtension.MatchPattern(string: $0) }
        let offered = context.webExtension.optionalPermissionMatchPatterns
            .union(context.webExtension.requestedPermissionMatchPatterns)
        guard sites.allSatisfy({ site in offered.contains { $0.matches(site) } }) else {
            throw Failure("Only permissions specified in the manifest may be requested.")
        }
        // WebKit heard a click before it said yes. A script that comes here by itself gets one
        // refusal, not a dialog that keeps coming back.
        let key = ObjectIdentifier(context)
        guard !refusedSites.contains(key) || hasOwnPageGesture(context) else { return false }
        guard await askForSites(Set(sites), for: context) else { refusedSites.insert(key); return false }
        // Allowing a site also ends what is turned off under it, which the dialog did not name.
        let off = context.deniedPermissionMatchPatterns
        for site in sites { context.setPermissionStatus(.grantedExplicitly, for: site) }
        for (site, until) in off where context.deniedPermissionMatchPatterns[site] == nil {
            context.setPermissionStatus(.deniedExplicitly, for: site, expirationDate: until)
        }
        return true
    }

    /// Asks for `sites`, and names with them each site turned off that a yes turns back on.
    private func askForSites(_ sites: Set<WKWebExtension.MatchPattern>, for context: WKWebExtensionContext) async -> Bool {
        let off = Self.turnedOff(over: sites, in: context)
        guard await askTogether(context, Set(sites.map(\.string) + off.map(\.string)).sorted()) else { return false }
        for site in off { context.setPermissionStatus(.unknown, for: site) }
        return true
    }

    /// The sites turned off that hold one of `sites`: until they end, allowing it does nothing.
    /// Allowing every site leaves them alone.
    static func turnedOff(over sites: Set<WKWebExtension.MatchPattern>, in context: WKWebExtensionContext) -> [WKWebExtension.MatchPattern] {
        context.deniedPermissionMatchPatterns.keys.filter { off in sites.contains { off.matches($0) } }
    }

    /// `ExtensionHooks.sharedPage`: Chrome's `web_accessible_resources`.
    static func sharedPage(_ action: WKNavigationAction, of context: WKWebExtensionContext) -> URL? {
        guard var url = action.request.url else { return nil }
        // WebKit escapes the `?` of a rule's `extensionPath`.
        if url.query == nil, let range = url.absoluteString.range(of: "%3F"),
           let whole = URL(string: url.absoluteString.replacingCharacters(in: range, with: "?")) { url = whole }
        let frame = action.sourceFrame as WKFrameInfo?, origin = frame?.securityOrigin
        let source = origin.flatMap { $0.host.isEmpty ? nil : URL(string: "\($0.protocol)://\($0.host)/") }
        // The extension itself. In a website's tab, though, a main frame at its address is only
        // Vane saying that the page was refused.
        if let frame, let source, ownsPage(source, context: context),
           !frame.isMainFrame || frame.webView.map({ isMade($0, from: context) }) == true { return url }
        func told(_ key: String) -> Any? { action.responds(to: NSSelectorFromString(key)) ? action.value(forKey: key) : nil }
        // A rule of the extension's own turned a request for a website into this one. WebKit
        // does not say so of a link's, which began at a website without a server sending it on.
        let ruled = action.isContentRuleListRedirect
            || ["http", "https"].contains((told("_originalURL") as? URL)?.scheme) && told("_isRedirect") as? Bool == false
        return isShared(url.path, manifest: context.webExtension.manifest, with: source, byRule: ruled) ? url : nil
    }

    /// `site`: the website asking, which does not matter to a rule of the extension's own.
    static func isShared(_ path: String, manifest: [String: Any], with site: URL?, byRule: Bool) -> Bool {
        func names(_ resources: [String]) -> Bool {
            resources.contains { fnmatch($0.hasPrefix("/") ? $0 : "/" + $0, path, 0) == 0 }
        }
        if let all = manifest["web_accessible_resources"] as? [String] { return names(all) }
        return (manifest["web_accessible_resources"] as? [[String: Any]] ?? []).contains { group in
            guard names(group["resources"] as? [String] ?? []) else { return false }
            return byRule || (group["matches"] as? [String] ?? []).contains {
                (try? WKWebExtension.MatchPattern(string: $0))?.matches(site) ?? false
            }
        }
    }

    /// One modal for every permission prompt. Returns what the user allowed.
    func ask(_ context: WKWebExtensionContext, _ what: [String]) -> Bool {
        guard !what.isEmpty, !invalidated, installed.contains(where: { $0 === context }) else { return false }
        let allowed = ExtensionHooks.askAccess(context.webExtension.displayName, what)
        return allowed && !invalidated && installed.contains(where: { $0 === context })
    }

    /// Whether anybody can see this tab's action. It tests `current` and nothing else because
    /// only the current tab has a pill — a background tab's badge is drawn nowhere — and the
    /// default action (no tab) is what a pill with no tab draws, so that one counts too.
    func drawn(_ tab: Tab?) -> Bool {
        guard let tab else { return true }
        return myStores.contains { $0.current == tab.id }
    }

    func requireActive(_ context: WKWebExtensionContext) throws {
        guard !invalidated, context.isLoaded,
              installed.contains(where: { $0 === context }) || candidates.values.contains(where: { $0 === context }) else {
            throw Failure("This extension is no longer enabled.")
        }
    }

    func present(_ url: URL, _ cfg: WKWebViewConfiguration, context: WKWebExtensionContext, title: String) {
        // One span a step, so a slow options window says which step was slow.
        let web = Trace.span("options web view") {
            WKWebView(frame: NSRect(x: 0, y: 0, width: 780, height: 620), configuration: cfg)
        }
        userAgent.track(web)
        web.isInspectable = Settings.inspectorEnabled
        let window = Trace.span("options window") {
            let window = NSWindow(contentRect: web.frame,
                                  styleMask: [.titled, .closable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = title
            window.contentView = web
            configurePageUI(web, context: context, window: window)
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        Trace.span("options order front") { window.makeKeyAndOrderFront(nil) }
        pages.removeAll { !$0.window.isVisible && !$0.window.isMiniaturized }
        pages.append((context, window))
        Trace.span("options load") { _ = web.load(URLRequest(url: url)) }
    }
}

// MARK: - Manager list

extension ExtensionHost {
    /// Equatable so the Extensions page can keep the list it has when a host change left it
    /// alone. The context and the icon compare by identity; `entries` hands back the same
    /// icon until the installation changes.
    package struct Entry: Identifiable, Equatable {
        package static func == (a: Entry, b: Entry) -> Bool {
            a.path == b.path && a.name == b.name && a.context === b.context && a.status == b.status
                && a.failure == b.failure && a.busy == b.busy && a.version == b.version
                && a.summary == b.summary && a.icon === b.icon && a.enabled == b.enabled
                && a.managed == b.managed && a.sourceAvailable == b.sourceAvailable
                && a.sourcePath == b.sourcePath && a.safariApp == b.safariApp && a.storeID == b.storeID
                && a.requiredAccess == b.requiredAccess && a.optionalAccess == b.optionalAccess
                && a.compatibility == b.compatibility && a.runtimeDiagnostics == b.runtimeDiagnostics
                && a.nativeMessagingErrorCompatibilityAvailable == b.nativeMessagingErrorCompatibilityAvailable
                && a.nativeMessagingErrorCompatibilityEnabled == b.nativeMessagingErrorCompatibilityEnabled
        }
        package let path: String
        package let name: String
        package let context: WKWebExtensionContext?
        package let status: String
        package let failure: String?
        package let busy: Bool
        package var version: String = "Unknown"
        package var summary: String = ""
        package var icon: NSImage? = nil
        package var enabled: Bool = false
        package var managed: Bool = false
        package var sourceAvailable: Bool = false
        package var sourcePath: String = ""
        package var safariApp: Bool = false
        package var storeID: String? = nil
        package var requiredAccess: ExtensionAccess? = nil
        package var optionalAccess: ExtensionAccess? = nil
        package var compatibility: [String] = []
        package var runtimeDiagnostics: String? = nil
        package var nativeMessagingErrorCompatibilityAvailable: Bool = false
        package var nativeMessagingErrorCompatibilityEnabled: Bool = false
        package var id: String { path }
    }

    func contextIcon(_ context: WKWebExtensionContext?, path: String) -> NSImage? {
        guard let context else { contextIcons[path] = nil; return nil }
        if let kept = contextIcons[path], kept.context === context { return kept.icon }
        let icon = context.webExtension.icon(for: CGSize(width: 40, height: 40))
        contextIcons[path] = ContextIcon(context: context, icon: icon)
        return icon
    }

    package var entries: [Entry] {
        let bookmarks = contextBookmarks
        return folders.keys.sorted { (folders[$0] ?? "").localizedStandardCompare(folders[$1] ?? "") == .orderedAscending }.map { path in
            let context = loaded.first { $0.path == path }?.context
            let record = records[path]
            let storeSource = storeSource(for: path)
            let source = listedSourceFolder(for: path, bookmark: bookmarks[path])
            let busy = operations[path] != nil || restoring[path] != nil
            let blockingErrors = context.map { ExtensionDiagnostics.blockingErrors($0.errors, manifest: $0.webExtension.manifest) } ?? []
            let runtimeErrors = context.map { ExtensionDiagnostics.runtimeErrors($0.errors, manifest: $0.webExtension.manifest) } ?? []
            let failure = failures[path] ?? (blockingErrors.isEmpty ? nil : ExtensionDiagnostics.describe(blockingErrors))
            return Entry(path: path, name: record?.name ?? folders[path] ?? URL(fileURLWithPath: path).lastPathComponent,
                         context: context, status: busy ? "Checking…" : failure != nil ? (context != nil ? "Update needs attention" : "Needs attention")
                            : context != nil ? "Enabled" : disabled.contains(path) ? "Disabled" : "Inactive",
                         failure: failure, busy: busy,
                         version: record?.version ?? context?.webExtension.version ?? legacyMetadata[path]?.version ?? "Unknown",
                         summary: record?.summary ?? context?.webExtension.displayDescription ?? legacyMetadata[path]?.summary ?? "",
                         icon: metadataIcons[path] ?? contextIcon(context, path: path),
                         enabled: context != nil, managed: record != nil,
                         sourceAvailable: storeSource != nil || FileManager.default.isReadableFile(atPath: record?.safari != nil ? source.path : source.appendingPathComponent("manifest.json").path),
                         sourcePath: storeSource?.listingURL.absoluteString ?? source.path, safariApp: record?.safari != nil || path.hasPrefix("/safari-extension/"),
                         storeID: storeSource?.id,
                         requiredAccess: record?.required ?? ExtensionConsent.saved(for: URL(fileURLWithPath: path), profileID: profileID),
                         optionalAccess: record?.optional ?? legacyMetadata[path]?.optional,
                         compatibility: (record?.compatibility ?? limitations[path] ?? [])
                            + (context.flatMap { filterStatus(of: $0) }.map { [$0] } ?? []),
                         runtimeDiagnostics: runtimeErrors.isEmpty ? nil : ExtensionDiagnostics.describe(runtimeErrors),
                         nativeMessagingErrorCompatibilityAvailable: !invalidated && metadataFailure == nil && profileID != Profile.incognito.id
                            && record.map { ExtensionNativeMessagingErrors.isApproved(version: ExtensionNativeMessagingErrors.currentVersion,
                                required: $0.required, optional: $0.optional) } == true,
                         nativeMessagingErrorCompatibilityEnabled: record.map {
                            ExtensionNativeMessagingErrors.isApproved(version: $0.nativeMessagingErrorCompatibilityVersion,
                                required: $0.required, optional: $0.optional, safari: $0.safari != nil) } == true)
        }
    }

    func listedSourceFolder(for path: String, bookmark: Data?) -> URL {
        guard let bookmark, records[path]?.safari == nil else {
            listedSources[path] = nil
            return sourceFolder(for: path)
        }
        if let kept = listedSources[path], kept.bookmark == bookmark,
           FileManager.default.fileExists(atPath: kept.url.path) { return kept.url }
        let url = sourceFolder(for: path)
        listedSources[path] = (bookmark, url)
        return url
    }

    /// A retained reserved key can locate an authenticated replacement even when the
    /// index is unreadable. It supplies no code or grants; the fresh download is verified
    /// against this ID and the recovered installation goes through explicit review.
    package func storeSource(for path: String) -> ChromeWebStore? {
        if let source = records[path]?.store { return source }
        let prefix = "/chrome-web-store/"
        guard path.hasPrefix(prefix), let source = try? ChromeWebStore(input: String(path.dropFirst(prefix.count))),
              source.key == path else { return nil }
        return source
    }
}

// MARK: - Installations

extension ExtensionHost {
    /// The ID WebKit runs an installation under, `runtime.id`, whether or not it is running now.
    package func runtimeID(of path: String) -> String? {
        loaded.first(where: { $0.path == path })?.context.uniqueIdentifier
            ?? records[path].map { $0.safari?.runtimeID ?? $0.store?.id ?? $0.identity.lowercased() }
            ?? contextIdentifiers[path]?.lowercased()
    }

    /// The base URL an installation's pages have, running or not: `makeContext`'s.
    package func baseURL(of path: String) -> URL? {
        if let context = loaded.first(where: { $0.path == path })?.context { return context.baseURL }
        if let record = records[path] {
            return Self.extensionBaseURL(identity: record.pageHost, safariScheme: record.usesSafariWebExtensionScheme == true)
        }
        guard let identity = contextIdentifiers[path] else { return nil }
        let suffix = recoveredStoreSuffix(identity: identity, path: path)
        return Self.extensionBaseURL(identity: identity + (suffix.map { "." + $0 } ?? ""),
                                     safariScheme: suffix != nil || safariSchemeIDs.contains(identity))
    }

    /// The accepted manifest of an installation, running or not. A stopped one's is read from
    /// disk once per accepted revision: `management.watch` and settings views ask often.
    package func acceptedManifest(of path: String) -> [String: Any]? {
        if let context = loaded.first(where: { $0.path == path })?.context { return context.webExtension.manifest }
        if let record = records[path] {
            if let cached = acceptedManifests[path], cached.revision == record.revision { return cached.manifest }
            let manifest = try? Self.validate(record.safari == nil ? codeStore.code(for: record) : codeStore.resources(for: record))
            acceptedManifests[path] = manifest.map { (record.revision, $0) }
            return manifest
        }
        return try? Self.validate(sourceFolder(for: path))
    }

    /// How Chrome would say it was installed: from the store, a folder, or an app.
    package func installType(of path: String) -> String {
        records[path]?.safari != nil || path.hasPrefix("/safari-extension/") ? "other"
            : storeSource(for: path) != nil ? "normal" : "development"
    }

    package func loadContext(_ context: WKWebExtensionContext, checkLifetime: @escaping @MainActor () throws -> Void) async throws {
        try checkLifetime()
        // Public data-record lookup omits custom extension origins. Clear only this
        // profile's in-memory resources after retiring the old context, so canonical
        // background, popup and worker imports use the accepted replacement bytes.
        // Cookies, disk cache, registrations and persistent storage are untouched.
        guard let store = controller.configuration.defaultWebsiteDataStore else {
            throw Failure("The extension profile store is unavailable. Retry before starting the extension.")
        }
        try await ExtensionBackgroundStartup.wait(start: { completion in
            store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {
                completion(nil)
            }
        }, check: checkLifetime)
        // The callback validates before resuming us; removal can run in that gap.
        try checkLifetime()
        if retiredIDs.remove(context.uniqueIdentifier) != nil {
            await releasePages(from: context.uniqueIdentifier)
            try checkLifetime()
        }
        // WebKit takes the open windows and tabs as they are when it loads one. Noted here too, or the
        // first extension would hear that the tab in front was just switched to, and its window focused.
        if loaded.isEmpty { sync(noting: true) }
        try controller.load(context)
        // Settings it set apply again; an engine's voices are offered (ExtensionChromeSettings, ExtensionSpeech).
        ExtensionHooks.loaded(self, context)
    }

    /// WebKit gives a page's script world its `browser` once and keeps that one after the
    /// extension is unloaded, so after an update, or off and on, the extension's scripts were
    /// dead in every open page until it was reloaded. With the old one gone, the load that
    /// follows puts in the new.
    // ponytail: a page in the back-forward cache keeps the old one; `_frames:` lists only
    // what a tab shows. Reloading it helps, as before.
    private func releasePages(from id: String) async {
        let selector = NSSelectorFromString("_frames:")
        let webs = TabStore.all.filter { $0.profileID == profileID }.flatMap(\.everyTab).compactMap(\.existingWeb)
            .filter { $0.configuration.webExtensionController === controller && $0.responds(to: selector) }
        guard !webs.isEmpty else { return }
        let world = WKContentWorld.world(name: "WebExtension-" + id)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var waiting = webs.count, done = false
            func finish() {
                guard !done else { return }
                done = true
                continuation.resume()
            }
            for web in webs {
                let reply: @convention(block) (NSObject?) -> Void = { [weak web] root in
                    MainActor.assumeIsolated {
                        // Too late: this would take the new one away.
                        guard !done else { return }
                        for frame in Self.frames(in: root) {
                            web?.evaluateJavaScript("delete globalThis.browser; delete globalThis.chrome;", in: frame, in: world) { _ in }
                        }
                        waiting -= 1
                        if waiting == 0 { finish() }
                    }
                }
                web.perform(selector, with: unsafeBitCast(reply, to: AnyObject.self))
            }
            // A page that hangs does not hold up the update.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                finish()
            }
        }
    }

    private static func frames(in root: NSObject?) -> [WKFrameInfo] {
        func read(_ node: NSObject, _ key: String) -> Any? {
            node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
        }
        var found: [WKFrameInfo] = [], waiting = root.map { [$0] } ?? []
        while let node = waiting.popLast() {
            if let info = (node as? WKFrameInfo) ?? read(node, "info") as? WKFrameInfo { found.append(info) }
            waiting += read(node, "childFrames") as? [NSObject] ?? []
        }
        return found
    }
}

// MARK: - Contexts, sign-in, runtime access

extension ExtensionHost {
    /// `runtime.getContexts`: what this host shows of the extension. Tab and window IDs are
    /// WebKit's to give and unknown here: -1, as Chrome reports for windowless contexts.
    package func extensionContexts(_ context: WKWebExtensionContext) -> [[String: Any]] {
        let origin = context.baseURL.absoluteString.hasSuffix("/") ? String(context.baseURL.absoluteString.dropLast()) : context.baseURL.absoluteString
        var list: [[String: Any]] = []
        func add(_ type: String, _ url: URL?, _ owner: AnyObject, frameId: Int = 0) {
            var entry: [String: Any] = ["contextType": type, "contextId": String(UInt(bitPattern: ObjectIdentifier(owner).hashValue), radix: 16),
                                        "tabId": -1, "windowId": -1, "frameId": frameId, "incognito": false, "documentOrigin": origin]
            if let url { entry["documentUrl"] = url.absoluteString }
            list.append(entry)
        }
        if context.webExtension.hasBackgroundContent {
            let background = context.webExtension.manifest["background"] as? [String: Any]
            let path = (background?["service_worker"] ?? background?["page"]) as? String
            add("BACKGROUND", path.flatMap { URL(string: $0, relativeTo: context.baseURL)?.absoluteURL }, context, frameId: background?["service_worker"] != nil ? -1 : 0)
        }
        for panel in sidePanels where panel.context === context { add("SIDE_PANEL", panel.web.url ?? panel.page, panel) }
        if let document = offscreenDocuments[ObjectIdentifier(context)], document.loaded { add("OFFSCREEN_DOCUMENT", document.web.url, document.web) }
        for presentation in actionWindows.values where presentation.context === context { add("POPUP", presentation.web.url, presentation) }
        for adapter in requestedWindows.values where adapter.presentation.context === context {
            add("TAB", adapter.presentation.web.url, adapter.presentation)
        }
        // Not by the address alone, which a page a website was refused has too.
        for tab in myStores.flatMap(\.tabs) where tab.extensionPageContext === context {
            if let url = tab.existingWeb?.url, Self.ownsPage(url, context: context) { add("TAB", url, tab) }
        }
        return list
    }

    /// The ID Chrome would give a loaded extension: its store's, its `key`'s, else its own.
    /// Never the extension's word, which is only its manifest.
    package func chromeID(of context: WKWebExtensionContext, path: String?) -> (id: String, fromKey: Bool) {
        if let id = path.flatMap({ records[$0]?.store?.id }) { return (id.lowercased(), false) }
        if let id = ExtensionIdentityAPI.chromeID(storeID: nil, manifest: context.webExtension.manifest) { return (id, true) }
        return (context.uniqueIdentifier.lowercased(), false)
    }

    /// `identity.launchWebAuthFlow`'s answer: `resolve <url>` or `reject <Chrome's message>`.
    func authenticate(_ request: ExtensionIdentityAPI.Request, for context: WKWebExtensionContext) async -> String {
        guard ExtensionIdentityAPI.declared(context.webExtension.manifest) else {
            return "reject This extension has not requested the identity permission."
        }
        let path = loaded.first { $0.context === context }?.path
        let (id, fromKey) = chromeID(of: context, path: path)
        // A folder's `key` can name any ID, another installed extension's included; its
        // redirect URL and the provider's trust in it stay that extension's.
        if fromKey, loaded.contains(where: { $0.context !== context && chromeID(of: $0.context, path: $0.path).id == id })
            || records.contains(where: { $0.key != path && $0.value.store?.id.lowercased() == id }) {
            return "reject This extension's key gives it another installed extension's ID."
        }
        let cfg = WKWebViewConfiguration()
        if let store = controller.configuration.defaultWebsiteDataStore { cfg.websiteDataStore = store }
        let name = context.webExtension.displayName ?? "Extension"
        let flow = ExtensionAuthFlow(request: request, redirectHost: ExtensionIdentityAPI.redirectHost(id),
                                     configuration: cfg, title: "Sign in for “\(name)”")
        userAgent.track(flow.web)
        flow.preparePopup = { [weak self] in self?.userAgent.track($0) }
        let key = ObjectIdentifier(flow)
        authFlows[key] = (context, { flow.cancel() })
        let popup = flow.window.map { _ in ExtensionAuthWindow(owner: context, flow: flow) }
        if let popup { context.didOpenWindow(popup) }
        defer {
            authFlows[key] = nil
            if let popup, context.isLoaded { context.didCloseWindow(popup) }
        }
        // WebKit ends the message with a period unless it has one; this one is the URL's end.
        do { return "resolve " + (try await flow.run(over: frontmostStore?.window)) + "." }
        catch { return "reject " + error.localizedDescription }
    }

    /// Checks for finished groups once `context` has left its tabs alone for its idle time.
    /// Each folder is held to its own extension's time, so one sweep may take others' too.
    func sweepIdleGroups(of context: WKWebExtensionContext) {
        let owner = context.baseURL.host ?? ""
        let idle = ExtensionTabGroups.dissolveAfter(owner, fallback: groupIdle)
        idleSweeps[owner]?.cancel()
        idleSweeps[owner] = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: .seconds(idle + 1))) != nil, let self else { return }
            tabGroups.dissolveIdle(used: debugger.used, after: groupIdle, contexts: installed)
        }
    }

    package func revokeRuntimeAccess(_ context: WKWebExtensionContext) {
        guard installed.contains(where: { $0 === context }) else { return }
        var retained = context.webExtension.requestedPermissions
        // This is installation-scoped compatibility approval, not a temporary
        // optional grant. Its separate disable control rebuilds the context.
        if let path = loaded.first(where: { $0.context === context })?.path,
           let record = records[path],
           ExtensionNativeMessagingErrors.isApproved(version: record.nativeMessagingErrorCompatibilityVersion,
               required: record.required, optional: record.optional, safari: record.safari != nil) {
            retained.insert(WKWebExtension.Permission(rawValue: "nativeMessaging"))
        }
        let patterns = context.webExtension.requestedPermissionMatchPatterns.union(context.webExtension.allRequestedMatchPatterns)
        context.grantedPermissions = context.grantedPermissions.filter { retained.contains($0.key) }
        context.grantedPermissionMatchPatterns = context.grantedPermissionMatchPatterns.filter { patterns.contains($0.key) }
        context.deniedPermissions = [:]
        // Not the sites the user turned it off on, which have no end: that would give access back.
        context.deniedPermissionMatchPatterns = context.deniedPermissionMatchPatterns.filter { $0.value == .distantFuture }
        for tab in tabShims.values { context.clearUserGesture(in: tab) }
        objectWillChange.send()
    }
}
