import AppKit
import Combine
import Observation
import WebKit
import Security
import ExtensionResourceBridge
import VaneCore

/// Safari's UA string. WKWebView's own UA gets Netflix/Disney+ bounced on sight, and
/// FairPlay is only offered to clients that look like Safari. Keep its version current
/// so sites select rendering paths compatible with the installed WebKit.
package let safariUA = BrowserIdentity.safari

/// One tab. Owns its WKWebView and republishes the bits the chrome needs via KVO.
/// Which of Arc's three sidebar sections a tab lives in, in the order they are drawn.
/// The strip is kept sorted by this, so a section is a contiguous run and never a filter
/// that has to be re-sorted to be shown.
///
/// Favourites are the icon-only grid at the top; Pinned are list rows under the space's
/// name; Today is everything below the New Tab divider. Only Today auto-archives, and only
/// Today is closed by ⌘W — which is the whole reason the distinction exists.
package enum TabKind: Int, Codable, Comparable, Sendable, CaseIterable {
    case favourite = 0, pinned = 1, today = 2
    package static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}
// MARK: - Native page link context menu

/// Capture the clicked link, not the hover status (which clears on mouse-down). The
/// isolated world only accepts trusted user events and runs in every frame, so relative
/// links, linked images, links inside iframes, and open shadow roots resolve in the document
/// that owns them. Closed shadow roots deliberately remain opaque to the document listener.
@MainActor package final class LinkContextWebView: SearchMenuWebView, NSMenuItemValidation {
    /// Public WebKit commands can publish `url` synchronously, before policy callbacks.
    /// Keep every caller (including history menus and site controls) behind the same guard.
    package weak var navigationOwner: Tab?
    /// The scheme of the page that opened this pop-up, whose script may write its blank
    /// document. Nil for a view no page opened.
    package var creatorScheme: String?

    /// WebKit makes its view first responder whenever page script focuses an element, so
    /// a page could pull the keyboard out of Find or the command bar and wait there for a
    /// Return. While another view holds the keyboard, only the user and Vane hand it to a
    /// page. When nobody holds it, a page that focuses its own field still may take it.
    private var keyboardWatch: NSKeyValueObservation?

    /// The files last dropped here, for `getAsFileSystemHandle`, in the order WebKit gives them
    /// to the page. None for promised files, which are copies, or for a drag that began in a page.
    package var droppedFiles: [String] = []

    package override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        DraggedFiles.tell(self, sender)
        return super.draggingEntered(sender)
    }

    package override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        droppedFiles = sender.draggingSource is WKWebView ? []
            : sender.draggingPasteboard.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] ?? []
        return super.performDragOperation(sender)
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyboardWatch = window?.observe(\.firstResponder, options: [.initial]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.keyboardHolderChanged() }
        }
        if window != nil { DevicesHooks.windowChanged(self) }
    }

    private func keyboardHolderChanged() {
        guard let window else { return }
        let holder = window.firstResponder as? NSView
        let elsewhere = holder.map { $0.window === window && !$0.isDescendant(of: self) } ?? false
        VaneSetBooleanPreference(self, NSSelectorFromString("_setShouldSuppressFirstResponderChanges:"), elsewhere)
    }

    /// `own`: a load Vane started, which Act as Chrome may re-issue; never a history command.
    private func requested(_ navigation: WKNavigation?, own: Bool = true) -> WKNavigation? {
        if own { navigationOwner?.actAsChromeOwn = navigation; navigationOwner?.actAsChromeRetries = 0 }
        navigationOwner?.expectNavigation(navigation)
        // A same-document command can finish synchronously inside super, before expect
        // advances its generation. Reconcile again with that final command identity.
        navigationOwner?.reconcileIdleDocument(in: self)
        return navigation
    }

    package override func load(_ request: URLRequest) -> WKNavigation? {
        // Vane asked for this load, so a download it brings counts as the user's.
        navigationOwner?.autoDownloads = nil
        navigationOwner?.prepareNavigation(to: request.url)
        steps.ownLoad = true
        return requested(super.load(request))
    }

    package override func loadFileURL(_ URL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        // Vane asked for this load, so a download it brings counts as the user's.
        navigationOwner?.autoDownloads = nil
        navigationOwner?.prepareNavigation(to: URL)
        steps.ownLoad = true
        return requested(super.loadFileURL(URL, allowingReadAccessTo: readAccessURL))
    }

    package override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        navigationOwner?.prepareNavigation(to: baseURL ?? URL(string: "about:blank"))
        // Vane's own HTML (error pages, blank pages) is never re-issued by Act as Chrome.
        steps.ownLoad = true
        return requested(super.loadHTMLString(string, baseURL: baseURL), own: false)
    }

    package override func loadSimulatedRequest(_ request: URLRequest, responseHTML string: String) -> WKNavigation {
        navigationOwner?.prepareNavigation(to: request.url)
        steps.ownLoad = true
        let navigation = super.loadSimulatedRequest(request, responseHTML: string)
        // Error pages and the HTTPS-only interstitial: re-issuing one as a real load would
        // fail again, show the page again, and loop.
        _ = requested(navigation, own: false)
        return navigation
    }

    package override func reload() -> WKNavigation? {
        navigationOwner?.prepareNavigation(to: url, reload: true)
        return requested(super.reload())
    }

    package override func reloadFromOrigin() -> WKNavigation? {
        navigationOwner?.prepareNavigation(to: url, reload: true)
        return requested(super.reloadFromOrigin())
    }

    /// Reader ends first: a page that goes back by its own script has to be there to do it.
    /// Not for another place in the text on screen, where a footnote's link came from.
    private func leaveReader(for item: WKBackForwardListItem?) {
        guard let item, let navigationOwner else { return }
        if let here = backForwardList.currentItem?.url,
           here.absoluteString.prefix(while: { $0 != "#" }) == item.url.absoluteString.prefix(while: { $0 != "#" }) {
            let places = [here.fragment, item.url.fragment].compactMap { $0 }
            // `#/` and `#!` are a site's own pages.
            if !places.isEmpty, !places.contains(where: { $0.hasPrefix("/") || $0.hasPrefix("!") }) { return }
        }
        Reader.exit(navigationOwner)
    }

    package let steps = BackForwardSteps()

    package override func goBack() -> WKNavigation? {
        steps.target(back: true, in: backForwardList).flatMap { go(to: $0) }
    }

    package override func goForward() -> WKNavigation? {
        steps.target(back: false, in: backForwardList).flatMap { go(to: $0) }
    }

    /// As Chrome's buttons: on whenever there is an entry, for its menu, even one Back passes over.
    package override var canGoBack: Bool { !entries(back: true).isEmpty }
    package override var canGoForward: Bool { !entries(back: false).isEmpty }
    /// `backList` or `forwardList`, with the entries WebKit leaves out.
    package func entries(back: Bool) -> [WKBackForwardListItem] { steps.all(back: back, in: backForwardList) }

    package override func go(to item: WKBackForwardListItem) -> WKNavigation? {
        steps.going(to: item)
        leaveReader(for: item)
        navigationOwner?.prepareNavigation(to: item.url)
        return requested(super.go(to: item), own: false)
    }

    /// WebKit's swipe is about to go to `item` by itself, past the overrides above. False when
    /// it is the wrong entry: that step is refused, and the right one taken through `go(to:)`.
    func willSwipe(to item: WKBackForwardListItem) -> Bool {
        guard steps.swiping(to: item, in: backForwardList) else { return false }
        leaveReader(for: item)
        // No target: an in-page step never commits, so nothing would release the guard.
        navigationOwner?.prepareNavigation(to: nil)
        return true
    }

    static let messageName = "vanelinkcontext"
    static let world = WKContentWorld.vane
    static let script = """
    (() => {
      document.addEventListener('contextmenu', event => {
        if (!event.isTrusted) return;
        const link = event.composedPath().find(node =>
          node instanceof Element && node.matches('a[href], area[href], a[*|href]'));
        // An SVG link's href is an object, and `xlink:href` alone has no plain `href`.
        const href = link && (typeof link.href === 'string' ? link.href : link.href.baseVal);
        webkit.messageHandlers.vanelinkcontext.postMessage({
          url: link ? new URL(href, link.baseURI).href : '',
          filename: link instanceof HTMLAnchorElement ? (link.getAttribute('download') || '') : '',
          at: Date.now()
        });
      }, true);
    })();
    """

    enum Destination: String, CaseIterable {
        case tab = "VaneOpenLinkInNewTab"
        case window = "VaneOpenLinkInNewWindow"
        case split = "VaneOpenLinkInSplitView"
        case little = "VaneOpenLinkInLittleVane"
        case privateWindow = "VaneOpenLinkInPrivateWindow"

        var title: String {
            switch self {
            case .tab: "Open Link in New Tab"
            case .window: "Open Link in New Window"
            case .split: "Open Link in Split View"
            case .little: "Open Link in Little Vane"
            case .privateWindow: "Open Link in Private Window"
            }
        }
    }

    var openBackground: ((URL) -> Void)?
    var openDestination: ((URL, Destination) -> Void)?
    var canOpenSplit: (() -> Bool)?
    var saveLink: ((URL, String?) -> Void)?
    private var contextFilename: String?
    private var contextSourceURL: URL?
    private var originalItems: [(item: NSMenuItem, title: String)] = []
    /// The page menu for this opening (VaneTools' `PageContextMenu`, via `ToolsHooks.pageMenu`).
    private var pageContextMenu: ((NSMenu, [NSMenuItem]) -> Void)?
    var contextLink: URL? {
        didSet { if let activeMenu { update(activeMenu) } }
    }
    private weak var activeMenu: NSMenu?
    private var contextArmedAt: TimeInterval?

    /// AppKit sees the physical gesture before WebKit dispatches its DOM event. That gives
    /// the asynchronous script reply a native, bounded lifetime and prevents a reply from
    /// a closed menu (or another frame's old document) attaching itself to a later menu.
    package override func rightMouseDown(with event: NSEvent) {
        contextFilename = nil
        contextLink = nil
        contextArmedAt = Date().timeIntervalSince1970
        super.rightMouseDown(with: event)
    }

    package override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            contextFilename = nil
            contextLink = nil
            contextArmedAt = Date().timeIntervalSince1970
        }
        super.mouseDown(with: event)
    }

    /// An agent's right click (`vane browse click --right`) still reaches the page as a
    /// contextmenu event, but opens no native menu, whose tracking would wait for a person.
    /// A deadline (system uptime), so a page that prevents its menu can't eat the user's next one.
    package var suppressMenusUntil: TimeInterval = 0

    package override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if ProcessInfo.processInfo.systemUptime < suppressMenusUntil {
            suppressMenusUntil = 0
            menu.removeAllItems()
            DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
            return
        }
        for item in menu.items where item.target !== self && Self.opensPage.contains(item.identifier?.rawValue ?? "") {
            guard let action = item.action else { continue }
            nativeOpen = (item.target, action)
            item.target = self
            item.action = #selector(openChosen(_:))
            if navigationOwner?.linkOpensInFloatingWindow != true {
                item.title = item.title.replacingOccurrences(of: "New Window", with: "New Tab")
            }
        }
        if activeMenu !== menu {
            originalItems = menu.items.map { ($0, $0.title) }
            pageContextMenu = nil
        }
        activeMenu = menu
        update(menu)
    }

    /// WebKit's items that open a page. It asks for that page as it does for a script's
    /// pop-up, with no click behind it, so the item chosen vouches for the next one.
    private static let opensPage: Set<String> = ["WKMenuItemIdentifierOpenImageInNewWindow", "WKMenuItemIdentifierOpenMediaInNewWindow",
                                                 "WKMenuItemIdentifierOpenFrameInNewWindow", "WKMenuItemIdentifierOpenLinkInNewWindow"]
    private var nativeOpen: (target: AnyObject?, action: Selector)?
    private var chosenUntil: TimeInterval = 0

    @objc private func openChosen(_ sender: NSMenuItem) {
        guard let nativeOpen else { return }
        chosenUntil = ProcessInfo.processInfo.systemUptime + 5
        NSApp.sendAction(nativeOpen.action, to: nativeOpen.target, from: sender)
    }

    /// Whether the page WebKit is asking for was chosen in the menu. True once for each choice.
    func takeChosenPage() -> Bool {
        defer { chosenUntil = 0 }
        return ProcessInfo.processInfo.systemUptime < chosenUntil
    }

    package override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        activeMenu = nil
        originalItems = []
        pageContextMenu = nil
        contextFilename = nil
        contextArmedAt = nil
        contextLink = nil
        super.didCloseMenu(menu, with: event)
    }

    func navigationStarted() {
        contextFilename = nil
        contextArmedAt = nil
        contextLink = nil
    }

    func receiveContextLink(_ body: Any, sourceURL: URL? = nil) {
        guard Self.isCurrentEvent(body, armedAt: contextArmedAt,
                                  now: Date().timeIntervalSince1970) else { return }
        contextFilename = (body as? [String: Any])?["filename"] as? String
        contextSourceURL = sourceURL
        let link = Self.link(from: (body as? [String: Any])?["url"] as Any)
        contextLink = link.flatMap { LinkInteraction.allows($0, from: sourceURL) ? $0 : nil }
    }

    /// Rebuild from the original WebKit items when an asynchronous context reply arrives.
    /// Identifiers, rather than translated titles, identify the four native link actions.
    private func update(_ menu: NSMenu) {
        if activeMenu !== menu {
            originalItems = menu.items.map { ($0, $0.title) }
            activeMenu = menu
        }
        menu.removeAllItems()
        for original in originalItems { original.item.title = original.title }
        guard let contextLink, openBackground != nil else {
            if pageContextMenu == nil, let owner = navigationOwner {
                pageContextMenu = ToolsHooks.pageMenu(originalItems.map(\.item), owner, self)
            }
            if let pageContextMenu {
                pageContextMenu(menu, originalItems.map(\.item))
                return
            }
            originalItems.forEach { menu.addItem($0.item) }
            return
        }
        for destination in Destination.allCases {
            let item = NSMenuItem(title: destination.title, action: #selector(openLink(_:)), keyEquivalent: "")
            item.identifier = .init(destination.rawValue)
            item.target = self
            item.representedObject = contextLink
            item.isEnabled = destination == .tab || openDestination != nil
            if destination == .split { item.isEnabled = canOpenSplit?() == true }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let save = NSMenuItem(title: "Save Link As…", action: #selector(saveLinkAs(_:)), keyEquivalent: "")
        save.target = self
        save.representedObject = ["url": contextLink, "filename": contextFilename ?? ""] as [String: Any]
        save.isEnabled = saveLink != nil && !contextLink.isFileURL
        menu.addItem(save)
        let copy = NSMenuItem(title: "Copy Link Address", action: #selector(copyLinkAddress(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = contextLink
        menu.addItem(copy)

        let replaced: Set<String> = ["WKMenuItemIdentifierOpenLink", "WKMenuItemIdentifierOpenLinkInNewWindow",
                                     "WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierCopyLink"]
        let extras = originalItems.map(\.item).filter { !replaced.contains($0.identifier?.rawValue ?? "") }
        let inspectID = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierInspectElement")
        // Preserve image, selection, spelling, services and other WebKit actions, then
        // give Inspect its own final group. Never produce empty or doubled separators.
        for item in extras where item.identifier != inspectID {
            if item.isSeparatorItem {
                if menu.items.last?.isSeparatorItem == false { menu.addItem(item) }
            } else {
                if menu.numberOfItems == Destination.allCases.count + 3 { menu.addItem(.separator()) }
                menu.addItem(item)
            }
        }
        while menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.numberOfItems - 1) }
        for item in extras where item.identifier == inspectID {
            menu.addItem(.separator())
            item.title = "Inspect"
            menu.addItem(item)
        }
    }

    /// This page's own. A view has its window's otherwise, one for every tab in it, and ⌘Z in one
    /// page took back what had been typed in another, out of sight.
    private let edits = UndoManager()
    package override var undoManager: UndoManager? { edits }
    /// `NSWindow` answers these two otherwise, and with its own.
    @objc func undo(_ sender: Any?) { edits.undo() }
    @objc func redo(_ sender: Any?) { edits.redo() }

    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(undo(_:)) { item.title = edits.undoMenuItemTitle; return edits.canUndo }
        if item.action == #selector(redo(_:)) { item.title = edits.redoMenuItemTitle; return edits.canRedo }
        if item.action == #selector(saveLinkAs(_:)) {
            // `saveLinkAs` refuses file: links (a local page linking a local file).
            return saveLink != nil && ((item.representedObject as? [String: Any])?["url"] as? URL)?.isFileURL != true
        }
        if item.action == #selector(openLink(_:)), let id = item.identifier?.rawValue,
           let destination = Destination(rawValue: id) {
            if destination == .tab { return openBackground != nil }
            if destination == .split { return openDestination != nil && canOpenSplit?() == true }
            return openDestination != nil
        }
        // WebKit's own answer, which AppKit no longer asks for with this here: it ticks Check
        // Spelling While Typing and greys Cut with nothing selected.
        return validateUserInterfaceItem(item)
    }

    @objc func openLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              LinkInteraction.allows(url, from: contextSourceURL),
              let id = sender.identifier?.rawValue, let destination = Destination(rawValue: id) else { return }
        if destination == .tab { openBackground?(url) }
        else if destination != .split || canOpenSplit?() == true { openDestination?(url, destination) }
    }

    @objc private func saveLinkAs(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? [String: Any],
              let url = request["url"] as? URL, !url.isFileURL else { return }
        saveLink?(url, request["filename"] as? String)
    }

    @objc private func copyLinkAddress(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    package nonisolated static func link(from body: Any) -> URL? {
        guard let value = body as? String, let url = URL(page: value),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme) else { return nil }
        if scheme != "file", url.host?.isEmpty != false { return nil }
        return url
    }

    /// A WebKit process reply is useful only for the right-click that is presently opening
    /// a menu. Wall time is shared across processes; unlike message order, it also tells an
    /// old iframe/document reply apart from the next physical gesture.
    package nonisolated static func link(from body: Any, armedAt: TimeInterval?, now: TimeInterval) -> URL? {
        guard isCurrentEvent(body, armedAt: armedAt, now: now) else { return nil }
        return link(from: (body as? [String: Any])?["url"] as Any)
    }

    nonisolated private static func isCurrentEvent(_ body: Any, armedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let armedAt, let body = body as? [String: Any],
              let milliseconds = body["at"] as? Double else { return false }
        let occurredAt = milliseconds / 1_000
        // Date.now is integer milliseconds while Date retains sub-millisecond precision.
        guard occurredAt >= armedAt - 0.01, occurredAt <= now + 0.25,
              now - occurredAt <= 2 else {
            return false
        }
        return true
    }

    package nonisolated static func acceptsDestination(sourceProfile: UUID, sourcePrivate: Bool,
                                               targetProfile: UUID, targetPrivate: Bool,
                                               targetIsLittle: Bool) -> Bool {
        sourceProfile == targetProfile && sourcePrivate == targetPrivate && !targetIsLittle
    }
}

/// One AI rename, as the row needs to draw it: how many have landed on this tab (so a
/// second one still animates) and the name the row was showing before this one arrived.
///
/// A value rather than two properties because the row animates on the pair changing
/// together, and two `@Published`s would publish twice and start the wipe against the new
/// name's own leftovers.
package struct TitleReveal: Equatable, Sendable {
    var count = 0
    /// The name being replaced. Empty on a tab nothing has ever renamed.
    var from = ""
}

/// ponytail: KVO straight to @Published instead of a navigation-delegate state machine —
/// WebKit already tracks all of this.
@MainActor package final class Tab: NSObject, ObservableObject, Identifiable, WKUIDelegate,
                            WKNavigationDelegate, WKScriptMessageHandler {
    package let id: UUID
    /// Live opener metadata for extension APIs; never retains or restores a tab.
    weak var extensionParent: Tab?
    /// One live page can be mounted in one window. Other windows draw its last snapshot.
    @Published package var presentationOwner: UUID?
    @Published package var windowSnapshot: NSImage?
    /// The page as it last looked, for the sidebar's hover preview. Taken when the tab is
    /// left while previews are on; dropped when the tab sleeps (`suspended`) and when
    /// previews are turned off (`TabPreviewCard.settingWatch`), so no card-sized image
    /// (~0.5 MB) outlives its page or the feature.
    package var previewSnapshot: NSImage?
    var presentationGeneration = 0
    package var permissionGeneration: UInt = 0
    /// When `UserInput` last heard from this page. Tests set it.
    package var userInputAt: ContinuousClock.Instant?
    /// The app's last click or key when this document opened: what opened it isn't input to it.
    var inputBeforeDocument: TimeInterval?
    let draftProtection = DraftProtection()
    package var dialogPolicy = PageDialogPolicy()
    package var readingDocumentGeneration = UUID()
    /// The document on screen and the one before it. A load that ends as a download changes neither.
    var committedDocument = UUID(), previousDocument: UUID?
    var autoDownloads: AutoDownloads.State?
    /// Runs when a new main-frame document commits. Fragment links and pushState don't
    /// commit, so a page that rewrites its own address keeps its Ask on Page conversation.
    /// Keyed by owner, since two windows can show the same shared tab.
    var documentCommitHooks: [ObjectIdentifier: @MainActor () -> Void] = [:]
    package var sharedSpaceID: UUID?
    /// Parked rows need only metadata. Reading `web` is an explicit demand for a page;
    /// maintenance and session persistence use `existingWeb` to avoid creating one.
    package private(set) var existingWeb: WKWebView?
    /// Refreshes `previewSnapshot` from a page that is on screen; never wakes or loads one.
    /// Starts at once, so a tab being left is captured before its page leaves the window.
    func refreshPreviewSnapshot(then done: (@MainActor () -> Void)? = nil) {
        TabPreviewCard.settingWatch.activate()
        guard TabPreviewCard.enabled, !suspended, let web = existingWeb, web.window != nil, !web.isOutOfSight else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = TabPreviewCard.width as NSNumber
        configuration.afterScreenUpdates = false
        web.takeSnapshot(with: configuration) { [weak self, weak web] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image, let web, self.existingWeb === web else { return }
                self.previewSnapshot = image
                done?()
            }
        }
    }
    private static var preparedFirstPage: (profileID: UUID, web: WKWebView)?

    #if DEBUG
    enum NavigationStageIdentity: Hashable {
        case navigation(ObjectIdentifier)
        case action(Int)
    }
    struct NavigationStageEvent {
        let stage: String
        let identity: NavigationStageIdentity?
        let detail: String
    }
    // A fixture may observe the real delegate without replacing it. Events contain
    // primitive metadata only, never a retained WebKit object or a request URL.
    var navigationStageObserver: ((NavigationStageEvent) -> Void)?
    private var navigationActionStageSerial = 0

    struct UsernameStepScope: Equatable {
        let profile: UUID
        let tab: UUID
        let web: ObjectIdentifier
        let document: UUID

        @MainActor package init(tab: Tab, web: WKWebView) {
            profile = tab.profileID
            self.tab = tab.id
            self.web = ObjectIdentifier(web)
            document = tab.readingDocumentGeneration
        }
    }
    struct UsernameStepEvent {
        enum Phase: Equatable {
            case received
            case processed(continuationAllowed: Bool)
            case discarded
        }
        let scope: UsernameStepScope
        let request: UUID
        let phase: Phase
    }
    // Nil keeps the ordinary synchronous SDK message path. A fixture can hold
    // one genuine, validated message and observe processing without exporting
    // credentials, a URL, or retained WebKit objects. A held delivery is single-use.
    var usernameStepBoundary: ((UsernameStepEvent, (@MainActor () -> Void)?) -> Void)?

    private func recordNavigationStage(_ stage: String, navigation: WKNavigation?, detail: String = "") {
        navigationStageObserver?(NavigationStageEvent(stage: stage,
            identity: navigation.map { .navigation(ObjectIdentifier($0)) }, detail: detail))
    }
    #endif

    /// Pay WebKit/configuration setup after the first window appears, before the first
    /// navigation. An unloaded view has no URL, history or WebContent process.
    package static func prepareFirstPage(profileID: UUID) {
        guard profileID != Profile.incognito.id, preparedFirstPage == nil,
              !TabStore.all.filter({ $0.profileID == profileID }).flatMap(\.everyTab)
                .contains(where: { $0.existingWeb != nil }) else { return }
        preparedFirstPage = (profileID, freshWebView(isPrivate: false, profileID: profileID))
    }

    static func discardPreparedFirstPage(for profileID: UUID) {
        guard let prepared = preparedFirstPage, prepared.profileID == profileID else { return }
        close(prepared.web)
        preparedFirstPage = nil
    }

    /// The extension whose page this tab is for. WebKit loads one only in a web view made
    /// from its context, so a website's say is never enough: the extension asks for the page,
    /// or shares it with websites (`ExtensionHooks.sharedPage`).
    package fileprivate(set) weak var extensionPageContext: WKWebExtensionContext?
    /// The extension's page this tab showed when the extension stopped. Not `currentURL`,
    /// which is also the address of a page a website was refused.
    private var stoppedPage: URL?

    /// Loads one of `context`'s own pages.
    // ponytail: from a web view of its own, so Back starts over, as it does on leaving one.
    package func navigate(to url: URL, ownedBy context: WKWebExtensionContext) {
        if extensionPageContext !== context {
            // The page goes with its web view, not by a navigation, which is where it is asked.
            guard canNavigateAway({ [weak self] leave in
                guard leave, let self else { return }
                leaveAgreed = true
                navigate(to: url, ownedBy: context)
            }) else { return }
            extensionPageContext = context
            release()
        }
        navigate(to: url)
    }

    /// The extension is stopping, and this tab stays: blank until it starts again.
    package func leaveStoppedPage() {
        let page = currentURL
        navigate(to: URL(string: "about:blank")!)
        stoppedPage = page
    }

    /// An extension has started, maybe the one `leaveStoppedPage` waits for.
    func returnToStoppedPage(of context: WKWebExtensionContext) {
        guard let page = stoppedPage, ExtensionHost.ownsPage(page, context: context) else { return }
        stoppedPage = nil
        if currentURL?.absoluteString == "about:blank" { navigate(to: page, ownedBy: context) }
    }

    @discardableResult
    func leaveExtensionPage(for url: URL) -> Bool {
        guard let context = extensionPageContext, !ExtensionHost.ownsPage(url, context: context) else { return false }
        extensionPageContext = nil
        release()
        return true
    }

    /// A main-frame navigation the extension does not own never loads in its web view: it is
    /// sent again from a fresh ordinary one, with the body only where an HTTPS-Only upgrade
    /// would carry it (`HTTPSOnly.request(upgrading:)`), or dropped. Other schemes are dropped too.
    private func leaveExtensionPage(sending request: URLRequest, from source: String?) {
        guard let url = request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              leaveExtensionPage(for: url) else { return }
        // A body to another site is not sent again: say so, as an HTTPS-Only upgrade does.
        guard var handoff = HTTPSOnly.request(upgrading: request, to: url, from: source) else {
            show(HTTPSOnly.refuseUnsendable(url, profileID: profileID), in: web)
            return
        }
        handoff.timeoutInterval = request.timeoutInterval
        expectNavigation(web.load(handoff))
    }

    package var web: WKWebView {
        if let existingWeb { return existingWeb }
        let fresh: WKWebView
        if let context = extensionPageContext, context.isLoaded, let config = context.webViewConfiguration {
            let controller = Tab.contentController(profileID: profileID)
            for script in config.userContentController.userScripts { controller.addUserScript(script) }
            config.userContentController = controller
            fresh = LinkContextWebView(frame: .zero, configuration: config)
        } else if !isPrivate, let prepared = Self.preparedFirstPage, prepared.profileID == profileID {
            Self.preparedFirstPage = nil
            fresh = prepared.web
            // The blocker may have finished compiling since this unloaded view was made.
            fresh.configuration.userContentController.removeAllContentRuleLists()
            Blocker.apply(to: fresh.configuration.userContentController, profileID: profileID)
        } else {
            fresh = Tab.freshWebView(isPrivate: isPrivate, profileID: profileID)
        }
        existingWeb = fresh // attach() reads `web`, so publish the view first.
        // A tab that slept on the site wakes with ads still allowed.
        if adsAllowedOnceHost != nil {
            Blocker.setPaused(true, for: fresh.configuration.userContentController, profileID: profileID)
        }
        attach()
        return fresh
    }
    /// Frozen per-row name for a workspace copy; empty explicitly restores the page title.
    @Published package var workspaceName: String?
    @Published package var title = "New Tab"
    @Published package private(set) var easelSession: EaselSession?
    package var easelID: UUID? { easelSession?.selected }
    private var easelObservation: AnyCancellable?
    /// vane://settings, drawn natively. See VanePages.swift.
    @Published package private(set) var vanePage: VanePageSession?
    private var vanePageObservation: AnyCancellable?
    /// The page whose persisted title is standing in while a parked web view wakes. WebKit
    /// briefly reports an empty title during reconstruction; that is not a page title.
    private var titlePlaceholderURL: URL?
    /// The last time the on-device model renamed this tab, and what the row said before it
    /// did. Bumped by `noteAITitle` and by nothing else: a page navigating or swapping its
    /// own `<title>` is not a rename, and the row must not shimmer for it. See
    /// `ShimmerTitle` in UI.swift.
    @Published private(set) var titleReveal = TitleReveal()
    @Published package var address = ""          // what the URL field shows
    /// Read only by the loading bar, and set on every progress tick: kept off this object's
    /// publisher so a load in progress does not redraw every view observing the tab.
    var progress: Double {
        get { pageActivity.progress }
        set { pageActivity.progress = newValue }
    }
    let pageActivity = TabPageActivity()
    @Published package var loading = false
    /// Shift-Return's lookup, shown as this tab's load until it answers. See `TabStore.goInstant`.
    var instantLookup: Task<Void, Never>?
    /// Only an actual provisional load may offer a certificate exception. An anchor
    /// navigation receives policy approval too, but never starts a new document load.
    package var certificateNavigationURL: URL? {
        certificateNavigation == nil ? nil : certificateDestinationURL
    }
    private var certificateDestinationURL: URL?
    private var certificateNavigation: WKNavigation?
    private var httpsOnlyContinuation: (target: URL, sentinel: URL)?
    /// Hosts HTTPS-Only sent to https in this tab since the user last asked for a page here.
    var httpsUpgraded: Set<String> = []
    /// The ones on the way to the page now loading.
    private var httpsUpgrading: Set<String> = []
    /// Following the captive-portal check to the network's login page: the check and its
    /// redirects may use http. Anything else this tab loads ends it.
    private var portalChain = false
    @Published package var canGoBack = false
    @Published package var canGoForward = false
    /// A password the page just submitted, waiting on the user to approve saving it.
    @Published var pendingSave: PendingSave? {
        didSet {
            passwordOfferExpiry?.cancel()
            if oldValue?.id != nil, oldValue?.id != pendingSave?.id {
                passwordSaveReadTask?.cancel()
                passwordSaveReadRequest = UUID()
            }
            guard let id = pendingSave?.id else { return }
            passwordOfferExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled, self?.pendingSave?.id == id else { return }
                self?.pendingSave = nil
            }
        }
    }
    private var passwordOfferExpiry: Task<Void, Never>?
    private var lastPasswordAttempt: String?
    var passwordReader = Passwords.Reader()
    var passwordFillGate = PasswordFillGate.shared
    private var passwordReadTask: Task<Void, Never>?
    /// Every new request (or none) starts as the main frame's; a frame's read sets its own.
    private var passwordReadRequest = UUID() { didSet { passwordReadFrame = nil } }
    private var passwordExplicitFillRequest: UUID?
    /// A chosen fill still waiting for WebKit's answer, and the field it is for. The page's
    /// paced discovery can report that same, still-focused field again; that is an echo,
    /// and reading names for it would cancel the fill or drop its receipt.
    private var passwordPendingExplicitFill: (request: UUID, target: String)?
    /// A fill whose system prompt is up, until WebKit answers it. The prompt takes key
    /// from this window and hands it back; the page reports both as a blur and a fresh
    /// focus, and neither is the user changing their mind.
    private var passwordAuthenticatingFill: UUID?
    /// Whether that prompt has taken key from this window yet. A focus the page reports
    /// before it has is the page's own — a field it focused while being filled — and not
    /// the prompt handing key back.
    private var passwordPromptTookKey = false
    /// The target whose list a real focus opened. Filling it needs that focus to still
    /// hold; the menu command's list hangs under a field nobody has to be in.
    private var passwordFocusTarget: String?
    /// Whether the list on screen is one a focus in the page opened.
    var chooserFollowsFocus: Bool { passwordChoice?.target != nil && passwordChoice?.target == passwordFocusTarget }
    /// Whether keys typed now go to this page: its view is first responder in the key
    /// window. WebKit reports a script's `focus()` as trusted wherever the keyboard is, so
    /// a page can focus its login while the user types in Find or the command bar.
    var pageHoldsKeyboard: Bool {
        guard let web = existingWeb, let window = web.window, window.isKeyWindow,
              let responder = window.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: web)
    }
    private var passwordSaveReadTask: Task<Void, Never>?
    private var passwordCommitOffer: UUID?
    private var passwordSaveReadRequest = UUID()
    /// `origin` is the top-level page the submission was made on; a navigation away ends it.
    private var passwordSubmission: (request: UUID, origin: PasswordOrigin, expires: Date)?
    /// It and its offer are followed to the page the sign-in lands on, not dropped at another origin.
    private var followedSubmission: FollowedSubmission?
    /// A login whose sign-in button was pressed on a page that has sent nothing yet, and may never
    /// say so: `request` is its `followedSubmission`. See `offerPressedLogin`.
    private struct PressedLogin {
        let request: UUID, origin: PasswordOrigin, at: Date
        let account: String, password: String, current: String?, step: String, signIn: Bool
    }
    private var pressedLogin: PressedLogin?
    /// What the page calls the password field last sent, to know it when it is asked for again.
    private var sentPasswordField = ""
    /// A cross-origin frame that owns a login (a sign-in widget in an iframe), keyed by the
    /// isolated script's target for it. Its origin is WebKit's, from the frame's
    /// `WKFrameInfo`, and is the only origin its credentials are read, filled or saved for.
    struct PasswordFrame {
        let info: WKFrameInfo
        let origin: PasswordOrigin
        /// The top-level page it was embedded in. A different page ends its authority.
        let page: PasswordOrigin
        /// The frame's own copy of the isolated script, a random id the page cannot read:
        /// which frame a dismiss or a focus came from. WKFrameInfo does not say.
        let copy: String
        /// When it was last seen, for evicting the oldest first.
        var serial = 0

        /// The same frame document: its script copy and WebKit's origin for it agree.
        func same(_ other: PasswordFrame) -> Bool { copy == other.copy && origin == other.origin }
    }
    private var passwordFrames: [String: PasswordFrame] = [:]
    private var passwordFrameSerial = 0
    /// The frame the current names read or fill was for; nil for the main frame.
    private var passwordReadFrame: PasswordFrame?
    /// The main frame's answer for a frame waiting to be placed, keyed by the nonce native
    /// armed the main frame with.
    private var passwordFrameWaiters: [String: (frame: PasswordFrame, then: @MainActor ([String: Double]) -> Void)] = [:]
    package var viewSourceTask: Task<Void, Never>?
    package var viewSourceRequest = UUID()
    @Published var passwordSaveProblem: String?
    /// The account list hanging under this page's login form, when the site has more than
    /// one saved login. Nil the rest of the time, which is most of the time.
    @Published package var passwordChoice: PasswordChoice?
    @Published var passwordGeneration: PasswordGeneration?
    @Published var passwordGenerationProblem: String?
    /// When this tab last filled a password. Filling moves the focus out of the page and
    /// back, which is another focusin — see `PasswordChooser.refillGrace`.
    private var lastFilledAt = Date.distantPast
    /// Only an account name crosses a submitted username step's next navigation.
    /// Never shared between tabs, profiles, frames, or origins; never a stored secret.
    private var passwordStep: (id: UUID, origin: PasswordOrigin, account: String, expires: Date, awaitingNavigation: Bool, continuationAllowed: Bool, guess: Bool)?
    /// A dispatched continuation owns one SDK result independently of later focus
    /// metadata reads. Keep only the newest ready target until that result arrives.
    private var passwordContinuationFill: (id: UUID, request: UUID, document: UUID, pendingTarget: String?)?
    /// A choice belongs to one document and field target. The page can fake a username
    /// submission, so another form or frame cannot reuse that choice for continuation.
    private var chosenAccount: (origin: PasswordOrigin, account: String, target: String, document: UUID, expires: Date)?
    /// Whether this page has an article worth reading — drives the toolbar button.
    @Published var readerAvailable = false
    /// Playing in a detached window. Kept so suspension leaves it alone even when the tab
    /// is in the background — which is exactly when a PiP video is being watched.
    @Published package var pictureInPicture = false
    @Published package var inMeetCall = false
    /// Its page has the camera or the microphone, muted or not: a call with nobody speaking, a
    /// recording. Or it is given a window or the screen, which only SPI tells. It makes no sound
    /// then, so nothing else says it is in use.
    package var capturing: Bool {
        guard let web = existingWeb else { return false }
        if web.cameraCaptureState != .none || web.microphoneCaptureState != .none { return true }
        return web.responds(to: Self.displayCaptureState)
            && (web.value(forKey: "_displayCaptureState") as? Int ?? 0) != 0
    }
    private static let displayCaptureState = NSSelectorFromString("_displayCaptureState")
    /// In use until now, as a tab that stopped playing.
    private func captureChanged(in web: WKWebView) {
        if existingWeb === web, !tornDown, !capturing { lastQuiet = .now }
    }
    @Published var callPoppedOut = false
    var meetCallRead = UUID()
    /// The frame of this page that last said it holds a video, and so the frame ⌥⌘P and
    /// auto-PiP are aimed at: `evaluateJavaScript(in: nil)` only ever reaches the main
    /// frame, and an embedded player is always in an iframe. Nil until a frame speaks up,
    /// which is also the fallback — the main frame. Deliberately not `@Published`: nothing
    /// draws it. See `PictureInPicture.script`.
    var pipFrame: WKFrameInfo?
    /// Making noise the user can hear. Muting the tab clears it.
    @Published var audible = false
    /// An agent driving Vane through the `vane` CLI is using this tab: the sidebar row's
    /// glyph. Set and cleared by `AgentControlActivity`.
    @Published package var agentUse: AgentUse?
    @Published package var favicon: NSImage?
    /// The link under the pointer, for the status bar. nil when nothing is hovered. Only
    /// the status bar reads it, so crossing links redraws nothing else; see `progress`.
    var hoveredLink: StatusBar.Hover? {
        get { pageActivity.hoveredLink }
        set { pageActivity.hoveredLink = newValue }
    }
    /// The frames of this page that say they hold a caret — an input, a textarea, a
    /// contenteditable. Kept current by the page itself (see `PageFocus`) so the key monitor
    /// can ask without an await: it is what stops ⌘← navigating out of a half-typed comment.
    /// A set rather than a flag because each frame only ever speaks for itself.
    /// Deliberately not `@Published`: nothing draws it, and on a page that moves focus as
    /// you type a published flag is a redraw per keystroke.
    var editableFrames: Set<String> = []
    /// Anywhere in this page is being typed into.
    var editableFocused: Bool { !editableFrames.isEmpty }
    /// An input method (Kana, Pinyin…) is part-way through a word in this page.
    var composing: Bool { editableFrames.contains { $0.hasSuffix(PageFocus.composingSuffix) } }
    /// `web.pageZoom`, republished: the pill's zoom chip. Zoom.swift writes it.
    @Published var zoom = 1.0
    /// WebKit's `hasOnlySecureContent` and whether `serverTrust` evaluates — the pill's
    /// insecure glyph. Both start true and are only ever set by a live page.
    @Published var secureContent = true
    @Published package var certificateTrusted = true
    /// Developer Mode — the bar above the page and the outline round it. Decided by
    /// `DeveloperMode.apply` from where the tab is; never set by hand.
    @Published package var developer = false
    /// Which section of the sidebar this tab is in. The strip is sorted by it.
    ///
    /// The `didSet` is the one place a row's `homeURL` is decided, and it is here rather
    /// than at the half-dozen callers because they are a half-dozen: `move`, `drop`, the
    /// pin and favourite actions, `newBlankTab(as:)`, a folder dragged between the sections
    /// (Folders.swift) and a popup being adopted all set this field, and a home recorded at
    /// five of them is a home the sixth quietly forgets.
    @Published package var kind: TabKind = .today {
        didSet {
            // Pinned rows have no idle clock. One unpinned after a month unvisited would be
            // archived within the minute, so Today's starts as it arrives there.
            if oldValue != .today, kind == .today { lastQuiet = .now }
            // The name a row wears is frozen against the page it stands for, so it is
            // written and dropped in the same breath as that page — see
            // `TidyTitles.recordPinnedName`. The old home is still in the field on the way
            // in, which is what an unpin has to clear; the new one is what this pin is
            // called. A pin and a favourite are the same event here: both *stay*.
            //
            // Never for a private tab: this is a page title written to disk, and a private
            // window's pins would be writing one *and* clearing the ordinary profile's name
            // for the same url on the way out. `TidyTitles.refresh` stands aside for the
            // same reason.
            // Between Pinned and Favourites the row still stands for the page it was pinned
            // at: re-reading home from where it wandered lost that page and its name.
            if oldValue != .today, kind != .today, homeURL != nil { return }
            let remembering = !isPrivate
            // Only when no other row is still standing for that page: the names are per
            // profile, and the same page can be pinned in two Spaces — or in two windows —
            // at once, so unpinning it here must not take the name off the row over there.
            if remembering, let leaving = homeURL,
               !TabStore.stands(for: leaving, in: profileID, besides: self) {
                TidyTitles.recordPinnedName(nil, for: leaving, in: profileID)
            }
            homeURL = TabStore.home(entering: kind, at: currentURL)
            // Only a title the page gave itself. A row pinned while it was still loading is
            // wearing "New Tab", and a parked one its host — freeze either and the row wears
            // it forever, because `refresh` skips those titles too. The row is left with
            // nothing recorded and `TidyTitles.note` fills it in from the first real title
            // the page reports.
            if remembering, !displayingNavigationError, let home = homeURL, TidyTitles.realTitle(title, at: home) {
                TidyTitles.recordPinnedName(title, for: home, in: profileID)
            }
        }
    }
    /// The page this row *stands for*: the one it was pinned or favourited at. Arc's rule —
    /// browse a pinned row wherever you like, and ⌘W or the row's × puts it back on the page
    /// it was pinned at, which is also the page written down for the next launch.
    ///
    /// nil for a Today tab, and for a row pinned while it was still blank: a row with
    /// nowhere to be sent back to parks in place exactly as it always did. Set on the way
    /// into a section (above) and by `park`, which is how a row restored from disk — where
    /// the saved list *is* the home — and a live folder's row both get one.
    @Published package private(set) var homeURL: URL?
    /// "Replace Pinned URL with Current": the page this row is on becomes the page it stands for.
    package func replaceHome(with url: URL) { homeURL = url }
    /// Whether this row is on the page it stands for. Always true for a row with no home.
    /// See `TabRowGlyph.decide`, which turns a wandered parked row's × back into "go home".
    package var atHome: Bool { TabStore.goesHome(home: homeURL, at: currentURL) == nil }
    /// What a favourite or a pinned row is written down as. `savePins` and
    /// `saveCurrentSpace` both write it and must agree, or the Space fingerprint they feed
    /// would read one of the two as somebody else's edit and tear the Space down on every
    /// switch.
    package var pinnedURL: URL? { TabStore.pinned(home: homeURL, at: currentURL) }
    /// Favourites and Pinned both *stay*: neither auto-archives, ⌘W leaves both where they
    /// are, and both are written down so they come back after a relaunch. Almost everything
    /// that used to ask "is this pinned?" means this.
    package var stays: Bool { kind != .today }
    /// True while this tab has no live page. Sidebar rows observe this without waking it.
    @Published package private(set) var suspended = false {
        didSet {
            if suspended { previewSnapshot = nil }
            if suspended != oldValue, kind == .pinned { TabStore.pinnedPageChanged(self) }
        }
    }
    /// A crashed/restored page may only be opened by an explicit user action.
    @Published package private(set) var needsRecovery = false
    /// A sign-in or certificate question came up while nobody could see this page, so its
    /// first load was cancelled. Load it again, and ask, when the tab is shown.
    private var wantsPromptOnScreen = false
    package func askWhenShown() { if committedURL == nil || stillWaking { wantsPromptOnScreen = true } }
    /// Whether this tab has ever been given a page — one it loaded, or one it came up from
    /// disk parked on. Deliberately *not* `web.url != nil`, which those two states share
    /// with a third: the gap between `resume` handing the view a load and `WKWebView.url`
    /// catching up with it. A pinned row's × read that gap as "nothing left to unload" and
    /// took the pin off in one press. Once true it stays true — a tab that has held a page
    /// is never again a tab that never held one. See `TabRowGlyph.unpinsWithNothingParked`.
    var hasEverLoaded = false
    /// Last time the user was looking at this tab. The MRU order behind ⌃⇥ and the media
    /// tray's tie-break as well as an input to the idle clock, which is why nothing but a
    /// real visit ever writes it.
    package var lastActive = Date.now
    /// When this tab last stopped being used without being looked at: it played, had its own
    /// small window open, was in full screen on another display, or an agent worked in it. A
    /// tab that played for eight hours has not been idle for eight hours, and `Archive.idle`
    /// starts its clock here, for the archive and for sleep.
    package var lastQuiet = Date.distantPast
    /// The same for what played muted, which counts for the archive and not for sleep: clip after
    /// clip would keep the tab awake.
    package var lastMutedQuiet = Date.distantPast
    /// What is written down for the next launch: the clock `Archive.idle` reads, which a tab
    /// still playing has not started.
    var lastUsed: Date {
        max(lastActive, lastQuiet, lastMutedQuiet, inMeetCall || capturing || TabAudio.isPlaying(self) || DocumentPictureInPicture.isOpen(from: self) ? Self.usedNow : .distantPast)
    }
    /// Now, for a tab in use for as long as it stays there. By ten minutes, so that an autosave
    /// with nothing else to say finds the file as it is.
    static var usedNow: Date {
        Date(timeIntervalSinceReferenceDate: (Date.now.timeIntervalSinceReferenceDate / 600).rounded(.down) * 600)
    }
    /// Where a suspended tab is parked, and the state it comes back with.
    private(set) var parkedURL: URL?
    private var parkedState: Data?
    let navigationState = NavigationState()
    @Published private(set) var displayingNavigationError = false
    package private(set) var tornDown = false
    /// Set when a page is being edited in the URL field, so KVO doesn't fight the user.
    var editing = false
    private var obs: [NSKeyValueObservation] = []
    /// Debounces WebKit's loading label after an interaction-state restore. `isLoading`
    /// becomes false just before the final title KVO, so settling on that edge alone is early.
    private var titleSettleTask: Task<Void, Never>?
    private var readerProbe: Task<Void, Never>?
    /// Debounces the history row's title. See `scheduleRetitle`.
    private var retitleTask: Task<Void, Never>?
    var onNewTab: ((URL?) -> Void)?
    /// A link the user asked for *beside* this tab — ⌘-click, middle-click, `target=_blank`.
    /// The Bool is whether to go there; ⌘-click deliberately does not.
    package var onOpenBeside: ((URL, Bool) -> Void)?
    /// Explicit page-context action always targets an ordinary background tab.
    package var onOpenLinkInBackground: ((URL) -> Void)?
    var onOpenContextLink: ((URL, LinkContextWebView.Destination) -> Void)?
    /// A link this tab should show *over* the window instead of going to — see Peek.swift.
    /// Left nil in a window with nowhere to float one, which is what keeps the test in
    /// `decidePolicyFor` a single condition rather than a list of exceptions.
    var onPeek: ((URL) -> Void)?
    /// A webpage link opened beside its source, preserving that page and its split.
    var onOpenInSplit: ((URL) -> Void)?
    var linkSplitIsFull: (() -> Bool)?
    package var linkOpensInFloatingWindow = false
    /// A window this page asked for with `window.open` or `target=_blank`, and where its
    /// window said it should go. The web view that comes back is WebKit's own — see
    /// `createWebViewWith`, which hands it straight on. Nil is a popup that was refused.
    package var onPopup: ((WKWebViewConfiguration, Popup.Placement, WKWindowFeatures) -> WKWebView?)?
    /// A popup nothing the user did asked for, refused. The url is what it would have
    /// loaded, if it said: `window.open()` with none is written into afterwards. The scope
    /// is the document that asked, fixed now so a later Allow cannot land on the next site.
    var onPopupBlocked: ((URL?, SitePermissions.Scope?) -> Void)?
    /// When this tab last said so. A page opening popups on a timer gets one toast for as
    /// long as a toast stays up (`Prefs.toastSeconds`), not the window's toast slot to itself.
    private var popupNoticeAt: ContinuousClock.Instant?
    /// The input the last gesture pop-up used; one click opens one pop-up.
    var popupInput: TimeInterval?
    /// The size this page last asked `DocumentPictureInPicture` for, and where the user left that window.
    var pictureInPicturePlacement: (asked: NSSize?, frame: NSRect)?
    /// `window.close()`. Only ever called for a page a script opened, which is why every tab
    /// can carry it: WebKit refuses the call on a page the user navigated to themselves.
    package var onClose: (() -> Void)?
    /// Opened by a page (`init(popup:)`): when it closes itself it leaves no trace. Any other
    /// tab a page closes stays reopenable, as in Chrome.
    var openedByScript = false
    /// The tab whose page started this chain of pop-ups, so locking that tab's folder can
    /// take its pop-up tabs with it, as it does its pop-up windows.
    var popupRoot: Tab.ID?

    // Website popups own tabs without a TabStore and can outlive their opener's window.
    private static let privateContexts = NSHashTable<Tab>.weakObjects()

    /// The last private window, tab or website popup is gone: end the private session.
    fileprivate static func clearPrivateHTTPSStateIfUnused() {
        guard !TabStore.all.contains(where: \.isPrivate),
              !privateContexts.allObjects.contains(where: { !$0.tornDown }) else { return }
        HTTPSOnly.forgetAll(profileID: Profile.incognito.id)
        HTTPSOnly.forgetLoopState(profileID: Profile.incognito.id)
        Zoom.forgetPrivate()
        PrivateBrowsing.endSession()
    }

    package let isPrivate: Bool
    /// Which profile's data this tab reads and writes. Never changes for the life of the tab.
    package let profileID: UUID

    /// The profile-scoped singletons this tab must use. Anything resolved through the *active*
    /// profile is the wrong one for a background window.
    package var history: Store { Store.store(for: profileID) }
    package var favicons: Favicons { Favicons.cache(for: profileID) }
    package var extensions: ExtensionHost { ExtensionHost.host(for: profileID) }

    /// Any published change (title, url, loading, kind, …) may change what the session
    /// file holds. See `Session.dirty`.
    private var sessionDirtyMark: AnyCancellable?
    private func markSessionDirtyOnChange() {
        sessionDirtyMark = objectWillChange.sink { _ in Session.dirty = true }
    }

    package init(id: UUID = UUID(), url: URL? = nil, isPrivate: Bool = false,
         profileID: UUID = ProfileManager.shared.active.id) {
        self.id = id
        self.isPrivate = isPrivate
        self.profileID = isPrivate ? Profile.incognito.id : profileID
        super.init()
        markSessionDirtyOnChange()
        if isPrivate { Self.privateContexts.add(self) }
        if let url { go(url) }
    }

    /// A tab around a page WebKit has already made: the popup behind `window.open` and
    /// `target=_blank`. The configuration is not ours to build — WebKit derives it from the
    /// opener's and hands it to the delegate, and a web view made from *that one* is what
    /// puts the opener on the popup's `window.opener`, gives the popup a page to be navigated
    /// to, and makes `window.close()` mean something. Building a plain tab and loading the
    /// url into it instead — which is what Vane used to do — quietly loses all three.
    ///
    /// So the configuration is taken as it comes, and the data store on it above all: it is
    /// already the opener's, which is how a popup out of a Private Window stays private
    /// without anything here knowing which window that was.
    ///
    /// Everything else a tab has, this tab gets: `attach()` puts the delegates, the user
    /// agent, the developer settings and the KVO on it exactly as for any other page.
    package init(popup configuration: WKWebViewConfiguration, isPrivate: Bool, profileID: UUID) {
        self.id = UUID()
        self.isPrivate = isPrivate
        self.profileID = isPrivate ? Profile.incognito.id : profileID
        self.openedByScript = true
        let cfg = configuration.copy() as! WKWebViewConfiguration
        // Popup preferences can be shared with the opener. Apply the current motion
        // policy to a copy, preserving WebKit's related-page configuration.
        cfg.preferences = configuration.preferences.copy() as! WKPreferences
        PageRendering.configure(cfg.preferences)
        // The one thing that must *not* be shared. WebKit copies the configuration but not
        // its content controller — the popup arrives holding the opener's own object — and
        // two tabs on one controller is two bugs: `attach()` would throw on script message
        // handlers that are already registered under those names, and suspending either tab
        // would tear the other's password bridge, media tray and status bar out from under
        // it. The scripts and the blocker's rules go onto one of this tab's own instead.
        cfg.userContentController = Tab.contentController(profileID: self.profileID)
        existingWeb = LinkContextWebView(frame: .zero, configuration: cfg)
        super.init()
        markSessionDirtyOnChange()
        if isPrivate { Self.privateContexts.add(self) }
        attach()
        // Deliberately no load: WebKit navigates the view it is handed back, and for a popup
        // opened blank and written into by its opener there is nothing to navigate it to.
    }

    /// A WKWebView with nothing in it. WebKit does not spawn a WebContent process until
    /// something is actually loaded, which is what makes a suspended tab free.
    private static func freshWebView(isPrivate: Bool, profileID: UUID) -> WKWebView {
        // `blocking: false`: the controller `configuration` would attach the rules to is
        // replaced on the very next line, and `contentController` blocks the one that lives.
        let cfg = Tab.configuration(isPrivate: isPrivate, profileID: profileID, blocking: false)
        cfg.userContentController = contentController(profileID: profileID)
        return LinkContextWebView(frame: .zero, configuration: cfg)
    }

    /// The scripts every page of a tab runs, and the blocker's rules, on a content controller
    /// of their own. Split out of `freshWebView` for the popup path, which is handed a
    /// configuration whose controller belongs to somebody else — see `init(popup:)`.
    static func contentController(profileID: UUID) -> WKUserContentController {
        let c = WKUserContentController()
        DraftProtection.install(on: c)
        ReaderHooks.installBoostScripts(c)
        if profileID != Profile.incognito.id {
            c.addUserScript(WKUserScript(source: ChromeWebStorePage.script, injectionTime: .atDocumentEnd,
                forMainFrameOnly: true, in: ChromeWebStorePage.world))
        }
        let extensions = ExtensionHost.host(for: profileID).loaded.map { ($0.context.uniqueIdentifier, $0.context.webExtension.manifest) }
        if let script = ExtensionHooks.webPageScript(extensions) {
            c.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        // Every frame, page world: it does nothing unless the page's UA already says Chrome.
        c.addUserScript(WKUserScript(source: ActAsChrome.script, injectionTime: .atDocumentStart,
                                    forMainFrameOnly: false, in: .page))
        c.addUserScript(WKUserScript(source: DraggedFiles.script, injectionTime: .atDocumentStart,
                                    forMainFrameOnly: false, in: .page))
        PasskeyRequests.install(on: c)
        c.addUserScript(WKUserScript(source: SitePermissionDocument.script, injectionTime: .atDocumentStart,
                                    forMainFrameOnly: true, in: SitePermissionDocument.world))
        c.addUserScript(WKUserScript(source: UserInput.script, injectionTime: .atDocumentStart,
                                    forMainFrameOnly: false, in: UserInput.world))
        DevicesHooks.install(c)
        TabShareHooks.install(c)
        DocumentPictureInPicture.install(on: c)
        c.addUserScript(
            WKUserScript(source: Autofill.script, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false, in: Autofill.world))
        c.addUserScript(
            WKUserScript(source: Autofill.shadowHint, injectionTime: .atDocumentStart,
                         forMainFrameOnly: false, in: .page))
        c.addUserScript(
            WKUserScript(source: Autofill.placementListener, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true, in: Autofill.world))
        c.addUserScript(
            WKUserScript(source: Previews.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                         in: Previews.world))
        // All frames: an embedded player lives in an iframe.
        // Its own content world: `__vanePiP` is then not on the page's `window` at all.
        c.addUserScript(
            WKUserScript(source: PictureInPicture.script, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false, in: PictureInPicture.world))
        c.addUserScript(WKUserScript(source: MeetCall.script, injectionTime: .atDocumentEnd,
                                    forMainFrameOnly: true, in: MeetCall.world))
        c.addUserScript(
            WKUserScript(source: TabAudio.script, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false, in: TabAudio.world))
        // Media controls must run in the frame that owns the player. Empty frames post
        // no retained state; capture listeners do no work until a media event arrives.
        c.addUserScript(
            WKUserScript(source: MediaTray.script, injectionTime: .atDocumentStart,
                         forMainFrameOnly: false))
        // Main frame only: a link hovered inside an iframe does not show its url in the
        // status capsule, which is not worth two mouse listeners in every advert on the page.
        c.addUserScript(
            WKUserScript(source: StatusBar.script, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true, in: StatusBar.world))
        // After load: `Favicons.load` reads the first icon, this follows later changes.
        c.addUserScript(
            WKUserScript(source: LiveFavicon.script, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true, in: LiveFavicon.world))
        // Document *start* and every frame: the listeners have to be in place before a page
        // can autofocus its search box, and a comment box is as often in an iframe as not.
        c.addUserScript(
            WKUserScript(source: PageFocus.script, injectionTime: .atDocumentStart,
                         forMainFrameOnly: false, in: PageFocus.world))
        c.addUserScript(
            WKUserScript(source: LinkContextWebView.script, injectionTime: .atDocumentStart,
                         forMainFrameOnly: false, in: LinkContextWebView.world))
        // Document start, so its `dragstart` listener is ahead of any the page adds.
        c.addUserScript(WKUserScript(source: ExtensionDebuggerAPI.dragGuard, injectionTime: .atDocumentStart,
                                    forMainFrameOnly: true, in: .defaultClient))
        // Extensions' registered user scripts (`chrome.userScripts`), as they stand now.
        ExtensionHost.host(for: profileID).userScripts.install(on: c)
        // A tab built around WebKit's own configuration never went through
        // `Tab.configuration`, so the blocker is attached here rather than there.
        // Keep this last: its scriptlets patch page globals, and page-world scripts added
        // after it would see the patched ones.
        Blocker.apply(to: c, profileID: profileID)
        return c
    }

    /// Point `web` at this tab: the password bridge, the delegates, the developer settings
    /// and the KVO that republishes WebKit's state. Runs at init and again on every resume,
    /// because suspension swaps the web view out from under all of it.
    private func attach() {
        draftProtection.bind(to: web)
        draftProtection.used = { [weak self] in self?.touched = true }
        web.configuration.userContentController.add(draftProtection, contentWorld: DraftProtection.world, name: DraftProtection.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: SiteBoostScripts.world, name: SiteBoostScripts.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: ChromeWebStorePage.world, name: ChromeWebStorePage.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: UserInput.world, name: UserInput.messageName)
        DevicesHooks.attach(self, web)
        TabShareHooks.attach(self, web)
        NativePiPHostBridge.register(tab: self, web: web)
        WebNotifications.attach(self, web)
        if let linkView = web as? LinkContextWebView {
            linkView.navigationOwner = self
            linkView.openBackground = { [weak self] url in self?.onOpenLinkInBackground?(url) }
            linkView.openDestination = { [weak self] url, destination in self?.onOpenContextLink?(url, destination) }
            linkView.canOpenSplit = { [weak self] in
                guard let self else { return false }
                return onOpenInSplit != nil && linkSplitIsFull?() != true
            }
            linkView.searchTitle = { "Search with \(Search.current.name)" }
            linkView.searchText = { [weak self] text in
                if let url = Search.search(text) { self?.onOpenBeside?(url, true) }
            }
            linkView.saveLink = { [weak self] url, filename in
                guard let self else { return }
                let manager = Downloads.manager(for: profileID)
                let title = web.title
                let sourceWeb = web
                let origin = DownloadFeedback.Origin(window: web.window)
                sourceWeb.startDownload(using: HTTPSOnly.downloadRequest(url, profileID: profileID)) { download in
                    TidyHooks.rememberDownload(download, title)
                    manager.attach(download, alwaysAsk: true, suggestedFilename: filename, from: sourceWeb, in: origin.window)
                }
            }
        }
        web.configuration.userContentController.add(WeakHandler(self),
                                                    contentWorld: LinkContextWebView.world,
                                                    name: LinkContextWebView.messageName)
        web.configuration.userContentController.add(WeakHandler(self),
                                                    contentWorld: Autofill.world, name: "vanepw")
        web.configuration.userContentController.add(WeakHandler(self),
                                                    contentWorld: PictureInPicture.world,
                                                    name: PictureInPicture.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: MeetCall.world,
                                                    name: MeetCall.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: Previews.world,
                                                    name: Previews.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: TabAudio.world, name: TabAudio.messageName)
        web.configuration.userContentController.add(WeakHandler(self), name: MediaTray.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: StatusBar.world, name: StatusBar.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: LiveFavicon.world, name: LiveFavicon.messageName)
        web.configuration.userContentController.add(WeakHandler(self), contentWorld: Reader.world, name: Reader.messageName)
        web.configuration.userContentController.add(WeakHandler(self),
                                                    contentWorld: PageFocus.world,
                                                    name: PageFocus.messageName)
        provisional = false
        committedURL = web.url
        initialRequestedURL = parkedURL
        // A fresh web view has no page to be insecure about.
        secureContent = true
        certificateTrusted = true
        hoveredLink = nil
        editableFrames = []
        web.customUserAgent = Settings.userAgent
        DeveloperMode.apply(to: self)     // isInspectable, and the dev bar for local sites
        web.allowsBackForwardNavigationGestures = true
        SwipeArrow.attach(to: web)       // Arc's edge arrow instead of WebKit's sliding page
        web.allowsMagnification = true
        web.uiDelegate = self
        web.navigationDelegate = self
        // A fresh view's first document paints WebKit's white over the whole card until
        // the real page draws — measured: the ground `WebHost` gives it does not survive
        // the WebContent process attaching. Not drawing until the first load settles lets
        // the card's ground (the Space's light or dark, as Arc's loading card wears it)
        // show instead. Drawing comes back on below, so a page with no background of its
        // own (text/plain, JSON) is opaque again once it has loaded.
        // ponytail: back on at the first `isLoading` false, not at commit, because a tab
        // woken through `interactionState` gets no didCommit. Ceiling: a page that never
        // finishes its first load and paints no background stays see-through until it does.
        web.setValue(false, forKey: "drawsBackground")
        obs = [
            web.observe(\.title, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    self?.updatePageTitle(from: w)
                }
            },
            web.observe(\.isLoading, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !w.isLoading else { return }
                    if w.value(forKey: "drawsBackground") as? Bool == false {
                        w.setValue(true, forKey: "drawsBackground")
                    }
                    self.reconcileIdleDocument(in: w)
                    self.scheduleTitleSettle(for: w)
                    self.settleStrandedLoad(in: w)
                    self.extensions.setNeedsSync()
                }
            },
            web.observe(\.url, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !self.suspended, !self.tornDown else { return }
                    if !self.provisional {
                        self.showCommitted(w, sameDocument: self.committedURL != nil)
                        self.recordSameDocumentVisit(in: w)
                    } else {
                        self.reconcileIdleDocument(in: w)
                    }
                    self.extensions.setNeedsSync()
                }
            },
            web.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !self.tornDown, self.loading else { return }
                    self.progress = max(self.progress, w.estimatedProgress)
                }
            },
            web.observe(\.canGoBack, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated { if self?.existingWeb === w { self?.stepsChanged(in: w) } }
            },
            web.observe(\.canGoForward, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated { if self?.existingWeb === w { self?.stepsChanged(in: w) } }
            },
            web.observe(\.fullscreenState, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !self.tornDown else { return }
                    DevicesHooks.fullscreenChanged(self, w)
                    // Use the committed tab context, never a provisional WKWebView URL.
                    if w.fullscreenState == .inFullscreen {
                        FullscreenNotice.show(pageURL: self.currentURL, over: w)
                    } else { FullscreenNotice.hide(over: w) }
                    if w.fullscreenState == .notInFullscreen {
                        SitePermissionPrompt.uncoveredAt = .now
                        self.lastQuiet = .now
                        (w.superview as? WebHost)?.fullScreenEnded(w)
                        // A call whose tab was left meanwhile has no window now. Once WebKit is done here.
                        if !CallPopout.holds(w) { Task { @MainActor in CallPopout.presentationChanged(self) } }
                    }
                }
            },
            web.observe(\.cameraCaptureState, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated { self?.captureChanged(in: w) }
            },
            web.observe(\.microphoneCaptureState, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated { self?.captureChanged(in: w) }
            },
            web.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !self.suspended, !self.tornDown else { return }
                    self.secureContent = w.hasOnlySecureContent
                }
            },
            // A certificate the user clicked through is still a certificate that failed:
            // WebKit hands the trust back, and the pill says so for as long as it is shown.
            web.observe(\.serverTrust, options: [.new]) { [weak self] w, _ in
                MainActor.assumeIsolated {
                    guard let self, self.existingWeb === w, !self.suspended, !self.tornDown else { return }
                    guard let trust = w.serverTrust else { self.certificateTrusted = true; return }
                    // Off the main actor, and usually straight out of the session's memory
                    // — see `CertificateTrust.evaluate`. `serverTrust` still being this one
                    // on the way back is the ordering guard: if it has moved on, a later
                    // evaluation is in flight for the page the pill is actually showing.
                    // Not keyed to the document: a navigation that never commits (a 204, a
                    // download, Stop) would drop the answer and leave the last page's lock.
                    let host = w.url?.host ?? "", port = w.url?.port ?? 443
                    Task { [weak self, weak w] in
                        let ok = await CertificateTrust.evaluate(trust, host: host, port: port).ok
                        guard let self, let w, self.existingWeb === w, !self.suspended,
                              w.serverTrust === trust else { return }
                        self.certificateTrusted = ok
                    }
                }
            },
        ]
        // attach() re-runs on resume, so this covers a waking tab too.
        // Told on every step of a page's volume slider; an equal value would still redraw the
        // tab's rows and mark the session for saving. `setMuted` publishes for the mute itself.
        TabAudio.watch(self) { [weak self] in if let self, self.audible != $0 { self.audible = $0 } }
        TabAudio.reapply(self)
    }

    private func updatePageTitle(from observedWeb: WKWebView, settled: Bool = false) {
        // A suspended tab keeps its parked title. During a provisional load, both the
        // fallback and the history write still belong to the document being displayed.
        guard existingWeb === observedWeb, !suspended, !tornDown else { return }
        let url = provisional ? committedURL : observedWeb.url
        let filename = navigationState.suggestedFilename(for: url)
        let update = settled
            ? Files.settledRestoredTitle(cached: title, placeholderURL: titlePlaceholderURL,
                                        page: observedWeb.title, url: url, suggestedFilename: filename)
            : Files.restoredTitle(cached: title, placeholderURL: titlePlaceholderURL,
                                  page: observedWeb.title, url: url, suggestedFilename: filename)
        title = update.title
        titlePlaceholderURL = update.placeholderURL
        if update.placeholderURL == nil {
            titleSettleTask?.cancel()
            titleSettleTask = nil
        } else { scheduleTitleSettle(for: observedWeb) }
        if let url { scheduleRetitle(url, title: title) }
        // A row pinned before its document was named takes the first real title.
        if !displayingNavigationError { TidyTitles.note(self) }
        extensions.setNeedsSync()
    }

    /// `loading` is cleared only by a finish or failure for the navigation this tab owns.
    /// When ownership moved mid-load to a navigation WebKit never finishes (a same-document
    /// or abandoned policy answer on macOS 27), the real load's didFinish is dropped and the
    /// bar and stop button stay up on a loaded page. WebKit's own `isLoading` is the truth:
    /// still idle a moment after it goes false — past any didFinish/didFail it precedes, and
    /// past the gap between a cancelled load stopping and its replacement starting — settle.
    /// The address follows: Back within a page while a link loads takes the link's ownership, and
    /// neither has a callback left to say which page is on screen.
    /// ponytail: only the pill, address and stop button; the dropped didFinish's history/favicon work
    /// stays skipped. Replay it if that shows up as a real gap.
    private func settleStrandedLoad(in observedWeb: WKWebView) {
        Task { @MainActor [weak self, weak observedWeb] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, let observedWeb, self.existingWeb === observedWeb, !self.tornDown,
                  self.loading, !observedWeb.isLoading else { return }
            self.progress = 1
            self.loading = false
            if self.provisional, self.committedURL != nil, observedWeb.url != nil {
                self.provisional = false
                self.provisionalTarget = nil
                self.showCommitted(observedWeb, sameDocument: true)
                self.recordSameDocumentVisit(in: observedWeb)
            }
            self.extensions.setNeedsSync()
        }
    }

    /// A restored page reports `isLoading == false` before its final title KVO. Give that
    /// title one short turn to arrive; if it remains a host label, it is now authoritative
    /// rather than a provisional value. This also bounds a titleless page's placeholder.
    private func scheduleTitleSettle(for observedWeb: WKWebView) {
        guard existingWeb === observedWeb, titlePlaceholderURL != nil, !observedWeb.isLoading else { return }
        titleSettleTask?.cancel()
        titleSettleTask = Task { @MainActor [weak self, weak observedWeb] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, let observedWeb,
                  self.existingWeb === observedWeb, !observedWeb.isLoading,
                  self.titlePlaceholderURL != nil else { return }
            self.updatePageTitle(from: observedWeb, settled: true)
        }
    }

    /// The history row for this page, 150ms after the last title the page gave it. Same
    /// window as `scheduleTitleSettle`, for a different reason: `Store.retitle` is an UPDATE
    /// in its own implicit transaction, and a single-page app that rewrites its title on
    /// every route change — a chat, a mail client, a dashboard counting unread items — was
    /// paying for one of those per KVO tick, on the main actor, while the page was loading.
    /// The row only has to end up right.
    ///
    /// The write is deliberately not tied to the tab's life: a tab closed inside the window
    /// still leaves the title it earned behind.
    private func scheduleRetitle(_ url: URL, title: String) {
        guard !isPrivate, !displayingNavigationError, !isPictureInPictureWindow,   // that has its page's address
              (navigationState.simulated == nil || navigationState.active !== navigationState.simulated),
              TidyTitles.realTitle(title, at: url) else { return }
        retitleTask?.cancel()
        let store = history
        retitleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.retitleTask = nil
            store.retitleNavigation(url, title: title)
        }
    }

    /// The on-device model has just handed back a shorter name for this page and it is now
    /// what the row will draw. `was` is what the row said a moment ago, so it can be faded
    /// out from under the new one. A no-op when the name did not actually change — the model
    /// agreeing with the cheap answer is not an event.
    package func noteAITitle(replacing was: String) {
        guard was != TidyTitles.title(for: self) else { return }
        titleReveal = TitleReveal(count: titleReveal.count + 1, from: was)
    }

    // MARK: Suspension

    /// The url this tab is on, live or parked. Everything that writes a tab down — pins,
    /// the session, spaces — has to come through here, or a suspended tab quietly vanishes
    /// from all of them.
    package var currentURL: URL? {
        easelID.map(EaselAddress.url) ?? vanePage?.url
            ?? (existingWeb != nil ? committedURL ?? initialRequestedURL : parkedURL)
    }

    /// The page actually on screen. WebKit's `url` already names a provisional destination
    /// while the old document is still showing, so a page that sends itself somewhere slow
    /// would otherwise put that site's address over its own content.
    private var committedURL: URL?

    /// Documents this tab has shown and same-document moves, for `tabs.onUpdated`, and
    /// whether the last was one of the latter. Counted while an extension runs.
    private(set) var extensionCommits = 0
    /// Nil until the first document arrives, however long ago its address was asked for.
    var extensionURL: URL? { existingWeb != nil && committedURL == nil ? nil : currentURL }
    package private(set) var extensionMovedInDocument = false
    /// How the page on its way, or here, came about: `webNavigation`'s `transitionType`.
    package private(set) var extensionArrival = WKNavigationType.other
    /// Up for a moment after each: WebKit reads whether a tab is loading 25 ms after it is
    /// told so, and by then a fast page, or a move within one, is done.
    private(set) var extensionCommitting: Task<Void, Never>?

    private func noteExtensionCommit(sameDocument: Bool) {
        guard !extensions.loaded.isEmpty else { return }
        extensionCommits += 1
        extensionMovedInDocument = sameDocument
        extensionCommitting?.cancel()
        extensionCommitting = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.extensionCommitting = nil
            self.extensions.setNeedsSync()
        }
        extensions.setNeedsSync()
    }

    /// Preserve an explicit first request/restored row without mistaking a later
    /// provisional destination for the document already on screen.
    private var initialRequestedURL: URL?
    private var provisional = false {
        didSet { if provisional { stoppedLoad = nil } else { leaveAgreed = false } }
    }
    /// The user said to leave this document, unsaved changes and all; see `LeavePrompt`. Until
    /// the navigation they said it to commits, fails or is refused.
    var leaveAgreed = false
    /// When the page last objected, or the user kept it. WebKit's own question about the same
    /// leave can come after that.
    package var objectedAt: Date?
    /// The user, or an agent, has done something in this document (`DraftProtection`). Without
    /// that a page may not ask to be kept. WebKit has the same rule, but takes any script Vane
    /// runs in a page for the user, and one runs in every page.
    package var touched = false
    /// The page is being asked whether it can go; see `canLeave`.
    var leaveCheck: LeaveCheck?
    /// Whether the last check ended with the page's own answer.
    package var leaveHeard = true
    /// The checks whose question the page is not through with yet; see `canLeave`.
    var closesAsked: Set<UUID> = []
    /// The navigation waiting on the page, or on the user; see `canNavigateAway`.
    var leaving: LeaveRequest?
    /// The load Stop ended, until its failure arrives or something else is asked for.
    private weak var stoppedLoad: WKNavigation?
    /// The load of a typed name that Vane, not the user, chose https for, until the site answers.
    private weak var typedUpgrade: WKNavigation?
    /// The http load tried after that one failed, and the https address it stands in for.
    private var plainTry: (load: WKNavigation?, from: URL)?
    /// The address of the error page of a typed site, whose Try Again asks as typing it did.
    var typedFailure: URL?
    /// What armed `provisional`: the url Vane asked for, or the main-frame action allowed.
    private var provisionalTarget: URL?
    /// Whether the main-frame action last allowed was a plain GET, safe to ask for again.
    private var provisionalIsGET = false
    /// The form the main-frame action last allowed was sending, when it can be sent again.
    private var provisionalForm: URLRequest?
    /// The form an error page took the place of, for its Try Again. Until another page commits.
    private(set) var failedForm: URLRequest?
    /// What this tab is waking from, until its page commits. Should that fail (no network yet), the
    /// error page is one more page in the Back list and has no scroll position; this has the tab's own.
    private var waking: (url: URL, state: Data)?
    /// Nothing of that page has arrived: it is on its way, was stopped, or failed. `committedURL`
    /// does not tell, as a waking tab has it at once.
    private var stillWaking: Bool { waking != nil && waking?.url == currentURL }
    /// The live view's history and scroll position, or the ones it is still waking to.
    private var pageState: Data? { stillWaking ? waking?.state : existingWeb?.interactionState as? Data }
    /// A load was continued after its worker died; see `continueWithoutWorker`. Until a commit.
    private var continuedWithoutWorker = false
    /// The last load Vane started, and Act as Chrome's header retries for it; see
    /// `ActAsChrome.apply`.
    weak var actAsChromeOwn: WKNavigation?
    var actAsChromeRetries = 0
    /// The exact host Site Controls' "Allow Once" let show ads, in this tab only. Ends when the
    /// tab leaves that host or closes; never saved.
    package var adsAllowedOnceHost: String? {
        didSet {
            guard adsAllowedOnceHost != oldValue else { return }
            if let existingWeb {
                Blocker.setPaused(adsAllowedOnceHost != nil, for: existingWeb.configuration.userContentController, profileID: profileID)
            }
            SiteChanges.shared.bump()
        }
    }

    /// A fragment link never starts a provisional load, so it must not hold the address.
    static func sameDocument(_ action: WKNavigationAction, from current: URL?) -> Bool {
        guard action.navigationType != .reload, let url = action.request.url else { return false }
        return sameDocument(url, from: current)
    }

    private static func sameDocument(_ url: URL, from current: URL?) -> Bool {
        guard url.fragment != nil, let current else { return false }
        var a = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var b = URLComponents(url: current, resolvingAgainstBaseURL: false)
        a?.fragment = nil; b?.fragment = nil
        return a != nil && a == b
    }

    /// Whether the page's own script moved it off `source`. A footnote link has not, and
    /// neither has a link that is still loading: that one counts when it commits.
    package func leftPage(_ source: URL) -> Bool {
        guard !provisional, let now = existingWeb?.url else { return false }
        func bare(_ url: URL) -> URLComponents? {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.fragment = nil
            return parts
        }
        return bare(now) != bare(source)
    }

    private func showCommitted(_ w: WKWebView, sameDocument: Bool = false) {
        if !sameDocument || w.url != committedURL { noteExtensionCommit(sameDocument: sameDocument) }
        stepsChanged(in: w)
        committedURL = w.url
        Session.dirty = true   // not published, and `address` skips while the bar is edited
        if committedURL != nil { initialRequestedURL = nil }
        if !editing { address = w.url?.absoluteString ?? "" }
    }

    fileprivate func prepareNavigation(to url: URL?, reload: Bool = false) {
        // Vane started this load (address bar, reload, history, an extension), not the page:
        // it is never a password submission's own navigation.
        followedSubmission = nil
        guard !tornDown, !suspended else { return }
        // Anything you load yourself ends the way to a Wi-Fi login page; the check's own load doesn't.
        if url?.host != CaptivePortal.probe.host { portalChain = false }
        guard let url else { return }
        httpsOnlyContinuation = nil
        if committedURL == nil {
            initialRequestedURL = url
            if !editing { address = url.absoluteString }
        }
        if reload || !Self.sameDocument(url, from: committedURL) { provisional = true; provisionalTarget = url }
    }

    /// A load Vane armed that policy then refused — a link out to another app, a refused
    /// form resubmission, an https upgrade about to be re-issued — never starts, so no
    /// commit or failure will come to release the guard, and password fill would stay
    /// blocked on the page that never left. Only when nothing else is in flight: a load
    /// already under way still owns the guard and releases it itself.
    private func refusedBeforeStart(_ action: WKNavigationAction) {
        guard provisional, !loading, action.targetFrame?.isMainFrame == true,
              let url = action.request.url, url == provisionalTarget else { return }
        provisional = false
        provisionalTarget = nil
    }

    /// An allowed navigation may never start (beforeunload's Stay, for example).
    /// History items can advance provisionally too; only the idle document's own
    /// isolated-world location can establish that a URL change really happened.
    fileprivate func reconcileIdleDocument(in w: WKWebView) {
        guard w === existingWeb, !tornDown, !suspended, provisional, !loading, !w.isLoading else { return }
        let expected = w.url, generation = navigationState.policyGeneration
        w.evaluateQuietly("location.href", in: PageFocus.world) { [weak self, weak w] result in
            guard let self, let w, self.existingWeb === w, !self.tornDown, !self.suspended,
                  self.provisional, !self.loading, !w.isLoading, w.url == expected,
                  self.navigationState.policyGeneration == generation,
                  case let .success(value) = result, let raw = value as? String,
                  URL(page: raw) == expected else { return }
            // Keep the guard armed: an idle beforeunload prompt may still choose Leave.
            // A later owned commit/finish/failure, rather than this read, releases it. Except
            // for Back or Forward within the page: it has arrived, and no commit will come.
            let arrived = expected != self.committedURL && expected == self.provisionalTarget
            self.showCommitted(w, sameDocument: true)
            if arrived { self.provisional = false; self.provisionalTarget = nil }
            self.recordSameDocumentVisit(in: w)
            self.extensions.setNeedsSync()
        }
    }

    /// Internal canvases never pass through WebKit or the history database.
    /// Missing boards remain identifiable so the page can offer the Library.
    @discardableResult func routeEasel(_ url: URL, parked: Bool = false) -> Bool {
        guard let id = EaselAddress.boardID(url) else { return false }
        guard !isPrivate else { return true }
        release()
        adsAllowedOnceHost = nil
        leaveVanePage()
        let repository = EaselStore.shared(profileID: profileID, directory: Store.directory)
        let session = EaselSession(repository)
        session.selected = id
        easelSession = session
        parkedState = nil
        parkedURL = nil
        suspended = parked
        hasEverLoaded = true
        address = url.absoluteString
        progress = 0; loading = false
        canGoBack = false; canGoForward = false
        favicon = nil
        developer = false; readerAvailable = false
        pendingSave = nil; passwordChoice = nil; passwordGeneration = nil
        editableFrames.removeAll()
        titlePlaceholderURL = nil
        if stays, homeURL == nil { homeURL = url }
        easelObservation = repository.$boards.combineLatest(repository.$loading).sink { [weak self] boards, loading in
            let board = boards.first { $0.id == id }
            self?.title = board.map { $0.title.isEmpty ? "Untitled Easel" : $0.title }
                ?? (loading ? "Loading Easel…" : "Easel unavailable")
        }
        return true
    }

    /// Vane's own pages never pass through WebKit or the history database either. Only app
    /// code calls this — a typed address, the command bar, a menu, Settings, or a restore
    /// from Vane's own saved state. `go(_:)`, which pages and links can reach, refuses them.
    /// `profileID` is the profile whose data the page shows; nil keeps the current choice
    /// (the tab's own profile on first showing).
    @discardableResult func routeVanePage(_ page: VanePage, profileID shown: UUID? = nil,
                                          parked: Bool = false) -> Bool {
        guard !isPrivate else { return false }
        if let session = vanePage {
            session.show(page, profileID: shown)
            if !parked { suspended = false }
            return true
        }
        release()
        adsAllowedOnceHost = nil
        leaveEasel()
        let session = VanePageSession(page, profileID: shown ?? profileID)
        vanePage = session
        parkedState = nil
        parkedURL = nil
        suspended = parked
        hasEverLoaded = true
        progress = 0; loading = false
        canGoBack = false; canGoForward = false
        favicon = NSImage(systemSymbolName: page.icon, accessibilityDescription: page.title)
        developer = false; readerAvailable = false
        pendingSave = nil; passwordChoice = nil; passwordGeneration = nil
        editableFrames.removeAll()
        titlePlaceholderURL = nil
        title = page.title
        if stays, homeURL == nil { homeURL = session.url }
        // A home saved under the old vane://extensions alias reads as the address it opens,
        // so the row is at home there rather than forever "wandered".
        if let home = homeURL, let saved = VanePage(home), home != saved.url { homeURL = saved.url }
        // A section change inside the page is a new address for the row and the pill.
        vanePageObservation = session.selection.$id.sink { [weak self, weak session] _ in
            DispatchQueue.main.async {
                guard let self, let session, self.vanePage === session, !self.editing else { return }
                self.address = session.url.absoluteString
            }
        }
        address = session.url.absoluteString
        return true
    }

    func leaveVanePage() {
        guard vanePage != nil else { return }
        vanePageObservation = nil
        vanePage = nil
        favicon = nil
        suspended = false
        parkedState = nil; parkedURL = nil
    }

    func leaveEasel() {
        guard easelSession != nil else { return }
        easelSession?.liveItems.removeAll()
        easelObservation = nil
        easelSession = nil
        suspended = false
        parkedState = nil; parkedURL = nil
    }

    /// Set for the length of one `Session` capture, which reads every tab twice (the Space
    /// sidecar and the session file): a live page's interactionState serialises its whole
    /// back/forward list, so it is taken once. Holding the tab keeps its identifier unique.
    /// A tab parked mid-capture (a folder lock) may have a new `currentURL`; then its title rule is re-run.
    static var captureSnapshots: [ObjectIdentifier: (tab: Tab, url: URL?, snapshot: Parked)]?

    /// Enough to redraw the strip and to come back exactly where the user left off.
    package var snapshot: Parked {
        if let held = Tab.captureSnapshots?[ObjectIdentifier(self)], held.url == currentURL { return held.snapshot }
        // A host label is a placeholder, not a name: written down it comes back as the
        // name, and the row is called "github.com" for good. See `TabStore.parkedTitle`.
        // Nor is an error page's: the row would be "You’re offline" long after the page loads again.
        let failed = displayingNavigationError && vanePage == nil && easelID == nil
        let snapshot = Parked(title: !failed && TidyTitles.realTitle(title, at: currentURL) ? title : "",
                              state: parkedState ?? pageState, needsRecovery: needsRecovery,
                              lastUsed: lastUsed)
        Tab.captureSnapshots?[ObjectIdentifier(self)] = (self, currentURL, snapshot)
        return snapshot
    }

    /// Drop the WKWebView, and with it the WebContent process, keeping only the
    /// interactionState. The failure mode is one-directional: a state that does not come
    /// back just means the tab reloads from its url.
    package func suspend() {
        if let easelSession {
            easelSession.liveItems.removeAll()
            suspended = true
            return
        }
        if vanePage != nil { suspended = true; return }
        // Not `existingWeb.url`: that is already the next page while this one is still showing.
        guard !suspended, existingWeb?.url != nil || stillWaking, let url = currentURL else { return }
        Session.dirty = true
        parkedState = pageState
        parkedURL = url
        titlePlaceholderURL = Files.restorationPlaceholder(for: url)
        suspended = true
        release()
    }

    /// Rebuild a page whose content process stopped answering, in place: the same
    /// back/forward list and scroll position, on a new process. Parked first and woken a
    /// turn later, so SwiftUI sees the old view go and mounts the new one rather than
    /// holding on to the view `release` just took down.
    package func revive() {
        guard !tornDown, !suspended, easelSession == nil, vanePage == nil, existingWeb != nil else { return }
        suspend()
        guard suspended else { return }
        Task { @MainActor [weak self] in self?.resume() }
    }

    /// A lock also parks pages still loading their first URL and removes cached pixels.
    func suspendForFolderLock() {
        if let url = currentURL ?? homeURL {
            parkedState = pageState ?? parkedState
            parkedURL = url
        }
        easelSession?.liveItems.removeAll()
        suspended = true
        windowSnapshot = nil
        release()
        MediaState.shared.forget(id)
        // A message preview the page already posted would stay readable in Notification Center.
        WebNotifications.drop(tabID: id)
    }

    /// The half of suspension that lets go: the observers, the script message handlers, the
    /// view, and the WebContent process behind it. Its replacement is created on demand.
    ///
    /// Split out of `suspend()` for `tearDown()`, which has to let go whatever the state of
    /// the tab: `suspend()` parks a page and so bails when there is no page to park, and
    /// "nothing was parked" must never mean "nothing was released".
    private func release() {
        waking = nil
        MeetCall.reset(self)
        leaveAgreed = false; touched = false
        leaving = nil; closesAsked = []
        leaveChecked(objects: false, heard: false)   // its page is going: whoever waits on it is not kept waiting
        Previews.shared.cancel(from: self)
        navigationState.invalidate()
        loading = false
        draftProtection.reset()
        passwordReadTask?.cancel(); passwordSaveReadTask?.cancel()
        passwordReadRequest = UUID(); passwordSaveReadRequest = UUID()
        passwordSubmission = nil
        followedSubmission = nil; pressedLogin = nil
        forgetPasswordFrames()
        viewSourceTask?.cancel(); viewSourceRequest = UUID()
        readingDocumentGeneration = UUID()
        passwordContinuationFill = nil
        Reader.forget(tab: self)
        PageTranslation.forget(tab: self, released: true)
        passwordStep = nil
        chosenAccount = nil
        passwordGeneration = nil
        pendingSave = nil
        passwordOfferExpiry?.cancel()
        SiteBoosts.navigation(tab: self)
        FileUploads.cancel(tabID: id)
        PageDialogs.cancel(tabID: id)
        endPermissionDocument()
        certificateDestinationURL = nil
        certificateNavigation = nil
        MediaState.shared.forget(id)
        // The page that said it was in PiP is going; a waking tab restores without a commit
        // to clear it, and a stale flag keeps it out of the media tray and off auto-unload.
        pictureInPicture = false
        NativePiPHostBridge.unregister(id)
        TabShareHooks.released(self)
        guard let old = existingWeb else { return }
        FullscreenNotice.hide(over: old, immediately: true)
        if Tab.pointerHolder === old { Tab.pointerWasFreed(); FullscreenNotice.pointerFreed(over: old) }
        titleSettleTask?.cancel()
        titleSettleTask = nil
        CertificateTrust.navigationStarted(in: self)
        pipFrame = nil                // it named a frame of the view that is going
        TabAudio.unwatch(self)         // KVO on a dead observee is a crash, not a leak
        obs = []                       // KVO on a view that is about to die
        old.stopLoading()
        if let linkView = old as? LinkContextWebView {
            linkView.navigationOwner = nil
            linkView.openBackground = nil
            linkView.openDestination = nil
            linkView.canOpenSplit = nil
            linkView.saveLink = nil
            linkView.searchText = nil
        }
        DevicesHooks.detach(old)
        old.uiDelegate = nil
        old.navigationDelegate = nil
        // Every handler, not a list of names: WebKit's handler delegate retains its controller,
        // so one left registered (Notifications' bridge was) kept the controller, its ~30
        // scripts and their source alive after every close and every suspension.
        old.configuration.userContentController.removeAllScriptMessageHandlers()
        LiveFavicon.forget(self)
        // Closed in full screen, WebKit would leave its picture of the page over the tabs here.
        WebHost.fullScreenPicture(of: old)?.removeFromSuperview()
        if let host = old.superview as? WebHost { host.remove(old) }
        else { old.removeFromSuperview() }
        // Explicitly stop the WebKit page before dropping our final ownership edge.
        Tab.close(old)
        existingWeb = nil
    }

    /// Stop the page synchronously, including media and its WebContent process.
    /// WebKit can release internal references asynchronously after our owners let go.
    /// The guarded SPI preserves immediate suspension; about:blank remains its fallback.
    private static func close(_ web: WKWebView) {
        let sel = Selector(("_close"))
        if web.responds(to: sel) { _ = web.perform(sel) }
        else if let blank = URL(string: "about:blank") { web.load(URLRequest(url: blank)) }
    }

    /// Rebuild the page. `interactionState` sets url and the back/forward list
    /// synchronously, so the url check below is a genuine "that state was no good".
    package func resume() {
        guard !tornDown, !needsRecovery else { return }
        // Only while it still has nothing to lose: a page that came through since is kept.
        let asks = wantsPromptOnScreen
        wantsPromptOnScreen = false
        if asks, !suspended, committedURL == nil || stillWaking { reload(); return }
        guard suspended else { return }
        if easelSession != nil || vanePage != nil { suspended = false; return }
        Trace.span("resume") {
            suspended = false
            if let parkedState { web.interactionState = parkedState }
            if web.url == nil, let parkedURL { go(parkedURL) }
            else if let parkedURL, let parkedState { waking = (url: parkedURL, state: parkedState) }
            parkedState = nil
            parkedURL = nil
            // interactionState restores a page without running a navigation, so didCommit
            // never fires for a waking tab.
            Zoom.apply(to: self)
        }
    }

    /// The window holding this tab is closing. `release` is what drops the KVO observers,
    /// the script message handlers and the WebContent process; without it `TabAudio`'s
    /// observer outlives the web view it was watching — a crash, not a leak — the process
    /// is never given back, and a page handed to another window carries on playing sound
    /// from a window nobody can see any more.
    ///
    /// `release` and not `suspend`: suspension is about *parking* a page, so it declines a
    /// tab with nothing to park — one already suspended, one that never loaded — and a
    /// closing window has to be let go either way. Website dialogs use this same path:
    /// `window.close()` → `performClose` → `windowWillClose` → here.
    /// A `suspend()` that decided there was nothing to do left
    /// that popup's WebContent process running for the life of the app.
    package func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        SiteBoosts.forget(tab: self)
        endPermissionDocument()
        WebNotifications.drop(tabID: id)
        ControlHooks.tabClosed(id)
        presentationGeneration += 1
        windowSnapshot = nil
        easelSession?.liveItems.removeAll()
        easelObservation = nil
        vanePageObservation = nil
        if isPrivate { SitePermissions.forgetPrivate(tabID: id); ExternalApps.forgetPrivate(tabID: id); DevicesHooks.forgetPrivate(id) }
        release()
        TabAudio.forget(id)
        if isPrivate { Self.clearPrivateHTTPSStateIfUnused() }
    }

    /// Come up already suspended, so restoring thirty tabs costs one WebContent process
    /// instead of thirty. The strip still has a title and a favicon.
    package func park(url: URL, _ p: Parked) {
        if let used = p.lastUsed { lastActive = Archive.clock(saved: used, notBefore: Prefs.idleClocksStart) }
        if routeEasel(url, parked: true) { return }
        if let page = VanePage(url) { routeVanePage(page, parked: true); return }
        leaveEasel()
        leaveVanePage()
        parkedURL = url
        parkedState = p.state
        needsRecovery = p.needsRecovery
        titlePlaceholderURL = Files.restorationPlaceholder(for: url)
        suspended = true
        if displayingNavigationError { displayingNavigationError = false }   // its title goes too, below
        if needsRecovery { release() }
        // A tab that comes up from disk parked has a page — that is what parked means — and
        // it has one before it has ever run a navigation. Without this the very first × on a
        // restored pinned row, pressed in the gap after it was clicked awake, unpinned it.
        hasEverLoaded = true
        // A row that comes up from disk, and one a live folder makes, is at home by
        // definition: the url in the saved list *is* the page it stands for. A row that
        // already has one keeps it — going home parks at the home url, and parking a
        // wandered row in place must never move its home to where it wandered.
        if stays, homeURL == nil { homeURL = url }
        // A row nothing remembers a title for used to come up called "New Tab", so instead it
        // gets the same name the × gives one it sends home — what history calls that page,
        // else its host. Never worse than "New Tab", and the page replaces it the moment it
        // loads. A wandered row used to land here every time, because what is written down
        // for it is its home while the sidecar was keyed only by the page it was left on; it
        // is now filed under both, so this is the fallback it was meant to be rather than the
        // ordinary way a pinned row comes back named after its host. See `saveCurrentSpace`.
        // A usable saved title already wins. Avoid a synchronous history query per
        // restored row (and opening its database) just to discard the result.
        let remembered = TidyTitles.realTitle(p.title, at: url) ? nil : history.title(for: url)
        title = TabStore.parkedTitle(saved: p.title, remembered: remembered, url: url)
        address = url.absoluteString
        favicons.load(for: self)              // cached or fetched, no page needed
    }

    /// Restore a row whose current page may differ from the page its pinned row stands for.
    /// `park` deliberately treats its url as home, which is right for a row that never
    /// wandered; the session and the Space sidecar are the two sources that know both values.
    /// `freezesName` false for a row in a live folder: see `Pins.inLiveFolders`.
    package func restore(url: URL, home: URL?, parked: Parked, freezesName: Bool = true) {
        var parked = parked
        if parked.needsRecovery {
            // Restart/fallback recovery opens the saved URL when shown. Discard opaque
            // history before clearing the pause so neither selection nor the next save
            // can replay a POST from the interrupted page.
            parked.state = nil
            parked.needsRecovery = false
            release()
        }
        park(url: url, parked)
        if stays { homeURL = home ?? url }
        // A row pinned before this profile began writing pin names down — or one imported
        // from another browser — has nothing recorded for its home, and the title saved
        // beside it is the only thing that knows what it was called. Only when it came back
        // on its own page: what a *wandered* row was left reading is the page it went to,
        // which is exactly the name this feature exists to stop showing. First one wins, so
        // a name already recorded is never overwritten by a relaunch.
        // `realTitle`, not merely "not empty": what was written down for a row that has never
        // been loaded is its host, and freezing that is the same forever-placeholder the pin
        // itself guards against. Such a row records its name on the first title it reports,
        // through `TidyTitles.note`.
        if freezesName, stays, !isPrivate, let home = homeURL, home == url,
           TidyTitles.realTitle(parked.title, at: home),
           TidyTitles.pinnedName(for: home, in: profileID) == nil {
            TidyTitles.recordPinnedName(parked.title, for: home, in: profileID)
        }
    }

    /// Load it now, or park it if we know enough about it to draw it without loading.
    func open(_ url: URL, parked p: Parked?) {
        // Vane's own saved state: an internal page has nothing to recover or replay.
        if let page = VanePage(url) { routeVanePage(page, parked: p != nil && Prefs.suspendTabs); return }
        if let p, p.needsRecovery {
            restore(url: url, home: homeURL, parked: p)
        } else if let p, Prefs.suspendTabs { park(url: url, p) } else { go(url) }
    }

    /// An explicit navigation replaces parked state instead of loading its old page first.
    package func navigate(to url: URL) {
        needsRecovery = false
        suspended = false
        parkedState = nil
        parkedURL = nil
        go(url)
    }

    /// Query every registered frame without exposing field contents to the app.
    /// Detection failure defers this attempt and is retried on the next sweep.
    package func hasUnsubmittedInput() async -> Bool {
        guard let web = existingWeb else { return false }
        let generation = readingDocumentGeneration
        let hasDraft = await draftProtection.hasDraft(in: web)
        return hasDraft || existingWeb !== web || readingDocumentGeneration != generation
    }

    /// `blocking: false` is for the one caller that is about to throw this configuration's
    /// content controller away and put its own there — see `freshWebView`. Attaching the
    /// rules to a controller nobody will ever use is not free: reading
    /// `cfg.userContentController` is what brings the default one into existence in the
    /// first place, and every tab paid for one it never ran a page in.
    package static func configuration(isPrivate: Bool = false,
                              profileID: UUID = ProfileManager.shared.active.id,
                              blocking: Bool = true) -> WKWebViewConfiguration {
        let profileID = isPrivate ? Profile.incognito.id : profileID
        let cfg = WKWebViewConfiguration()
        WebKitStartup.configureBrowser(cfg)
        PageRendering.configure(cfg.preferences)
        // Persistent: cookies, logins, media keys — and one persistent store per profile, via
        // WKWebsiteDataStore(forIdentifier:). A private window gets a store that lives only as
        // long as the window does — that is the whole of private browsing.
        cfg.websiteDataStore = isPrivate ? .nonPersistent() : ProfileManager.dataStore(for: profileID)
        // A muted video may start on its own — that is a background loop or a silent GIF
        // replacement, and blocking it leaves a poster frame where a page expects motion.
        // Sound waits for a gesture: an autoplaying ad that is also fetching and decoding
        // audio is the single most expensive thing a page can do to a load it was not asked
        // to do, and there is no version of it the user wanted.
        cfg.mediaTypesRequiringUserActionForPlayback = .audio
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.preferences.isElementFullscreenEnabled = true
        WebFont.applySaved(to: cfg.preferences)
        cfg.preferences.minimumFontSize = CGFloat(ExtensionHooks.minimumFontSize(profileID))
        // The public configuration PiP switch is iOS-only. This macOS preference
        // enables webkitSetPresentationMode and both manual and automatic PiP.
        // An absent or incompatible setter leaves WebKit's default unchanged.
        VaneSetBooleanPreference(cfg.preferences, NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:"), true)
        // True so a popup with no click behind it reaches `createWebViewWith`, which blocks it
        // there and says so. False leaves WebKit to drop it with no trace. See Popups.swift.
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = Popup.readsGesture
        // isInspectable governs remote inspection from Safari's Develop menu. The in-app
        // inspector window and the "Inspect Element" context-menu item are gated on this
        // preference instead, which has no public setter.
        // An absent or incompatible setter leaves WebKit's default unchanged.
        VaneSetBooleanPreference(cfg.preferences, NSSelectorFromString("_setDeveloperExtrasEnabled:"), Settings.inspectorEnabled)
        cfg.webExtensionController = ExtensionHost.host(for: profileID).controller
        if blocking { Blocker.apply(to: cfg, profileID: profileID) }
        return cfg
    }

    /// Never routes to an assistant: a row labelled "Search" must search. "claude …" asking
    /// Claude is the palette's job — it leads with an explicit "Ask Claude" row instead.
    func go(_ input: String) {
        guard let target = Search.url(for: input) else { return }
        editing = false
        let typed = HTTPSOnly.typed(input, target: target, profileID: profileID)
        let before = navigationState.active
        go(typed.url)
        typedUpgrade = typed.upgraded && navigationState.active !== before ? navigationState.active : nil
    }

    /// Only ever over https — filling a saved password into a plaintext page hands it to
    /// anyone on the path, and saving one from there means it was already exposed.
    private var secureOrigin: PasswordOrigin? {
        guard certificateTrusted, let page = existingWeb, let url = page.url, url.scheme == "https" else { return nil }
        if let trust = page.serverTrust {
            var result = SecTrustResultType.invalid
            // Inspect the result already evaluated by WebKit/the challenge handler. Never
            // wait for a network trust evaluation on the UI actor or allow an exception.
            guard SecTrustGetTrustResult(trust, &result) == errSecSuccess,
                  result == .unspecified || result == .proceed else { return nil }
        }
        return PasswordOrigin(url: url)
    }

    /// The origin a `vanepw` message may read, fill or save credentials for, from WebKit's
    /// own account of the sending frame. The main frame must be the tab's secure origin. A
    /// subframe is its own https origin, and only while the page around it is secure.
    nonisolated static func passwordFrameOrigin(scheme: String, host: String, port: Int,
                                                isMainFrame: Bool, page: PasswordOrigin?) -> PasswordOrigin? {
        guard let page, scheme == "https", !host.isEmpty else { return nil }
        let origin = PasswordOrigin(host: host, port: port == 0 ? 443 : port)
        if isMainFrame { return origin == page ? page : nil }
        return origin
    }

    /// Nil frame: the main frame. Fails closed for an opaque origin, a non-https frame, an
    /// insecure page, or a frame whose certificate was only let through by an exception.
    /// `copy` is the subframe script's own id; a subframe message without one is refused.
    private func passwordCredential(of info: WKFrameInfo, copy: String?) -> (origin: PasswordOrigin, frame: PasswordFrame?)? {
        let page = secureOrigin, security = info.securityOrigin
        guard let origin = Tab.passwordFrameOrigin(scheme: security.protocol, host: security.host, port: security.port,
                                                   isMainFrame: info.isMainFrame, page: page), let page else { return nil }
        if info.isMainFrame { return (origin, nil) }
        guard let copy, Tab.isPasswordFrameToken(copy),
              !CertificateTrust.servedWithException(host: origin.host, port: origin.port, in: self) else { return nil }
        return (origin, PasswordFrame(info: info, origin: origin, page: page, copy: copy))
    }

    /// The digits-and-dashes shape of the script's random ids and native's nonces.
    nonisolated static func isPasswordFrameToken(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { $0 == UInt8(ascii: "-") || (48...57).contains($0) }
    }

    nonisolated static func passwordFrameNonce() -> String {
        (0..<4).map { _ in String(UInt32.random(in: .min ... .max)) }.joined(separator: "-")
    }

    /// Whether a cross-origin frame may close the list or end the read or fill in flight.
    /// Only its own: a frame on the page is not the user, and closing someone else's list,
    /// or cancelling a fill waiting on Touch ID, is all a hostile frame could do with it.
    /// `chooser` is the open list's frame (nil: the main frame's, or no list when
    /// `chooserOpen` is false); `reading` is whose read or fill is in flight, if any.
    nonisolated static func passwordFrameMayInterrupt(_ sender: PasswordFrame, chooserOpen: Bool,
                                                      chooser: PasswordFrame?, reading: PasswordFrame?) -> Bool {
        if chooserOpen { return chooser.map(sender.same) ?? false }
        return reading.map(sender.same) ?? false
    }

    /// A fill the user chose (or a continuation), still reading its secret or waiting on
    /// the system prompt.
    private var passwordFillInFlight: Bool {
        passwordPendingExplicitFill?.request == passwordReadRequest || passwordAuthenticatingFill == passwordReadRequest
    }

    private func passwordFrameMayInterrupt(_ sender: PasswordFrame) -> Bool {
        Tab.passwordFrameMayInterrupt(sender, chooserOpen: passwordChoice != nil || passwordGeneration != nil,
                                      chooser: passwordFrame(for: passwordChoice?.target), reading: passwordReadFrame)
    }

    /// Keeps at most 16 frame targets. A frame that floods them evicts its own oldest
    /// first, and the list on screen or the fill in flight is never evicted.
    private func rememberPasswordFrame(_ target: String, _ frame: PasswordFrame) {
        if passwordFrames[target] == nil, passwordFrames.count >= 16 {
            let kept = Set([passwordChoice?.target, passwordPendingExplicitFill?.target].compactMap { $0 })
            let candidates = passwordFrames.filter { !kept.contains($0.key) }
            let own = candidates.filter { $0.value.same(frame) }
            if let oldest = (own.isEmpty ? candidates : own).min(by: { $0.value.serial < $1.value.serial }) {
                passwordFrames[oldest.key] = nil
            } else { return }
        }
        passwordFrameSerial += 1
        var frame = frame
        frame.serial = passwordFrameSerial
        passwordFrames[target] = frame
    }

    /// Whether credentials for `origin` may still go to `frame` (nil: the main frame).
    private func passwordOriginCurrent(_ origin: PasswordOrigin, frame: PasswordFrame?) -> Bool {
        guard let frame else { return secureOrigin == origin }
        return frame.origin == origin && secureOrigin == frame.page
    }

    private func passwordFrame(for target: String?) -> PasswordFrame? {
        target.flatMap { passwordFrames[$0] }
    }

    private func forgetPasswordFrames() {
        passwordFrames.removeAll()
        passwordFrameWaiters.removeAll()
        passwordReadFrame = nil
    }

    /// Runs `then` with the main frame's placement of `frame`, if the frame still wants its
    /// list by then: its dismiss or a navigation ends the wait, not a clock. Nothing asks
    /// again, so a frame whose busy page answered too late would never get its list.
    /// The main frame's script reads no cross-frame message until armed with this nonce,
    /// and the frame posts it only once the main frame is armed.
    private func placePasswordFrame(_ frame: PasswordFrame, then: @escaping @MainActor ([String: Double]) -> Void) {
        guard let page = existingWeb else { return }
        let nonce = Tab.passwordFrameNonce()
        if passwordFrameWaiters.count >= 4 { passwordFrameWaiters.removeAll() }
        passwordFrameWaiters[nonce] = (frame, then)
        page.evaluateQuietly(Autofill.armPlacementJS(nonce: nonce), in: Autofill.world) { [weak self, weak page] result in
            guard let self, let page, self.existingWeb === page, self.passwordFrameWaiters[nonce] != nil,
                  case .success(let armed) = result, armed as? Bool == true else { return }
            page.evaluateQuietly(Autofill.locateJS(nonce: nonce), frame: frame.info, in: Autofill.world) { _ in }
        }
    }

    private func receivePasswordFramePlacement(_ nonce: String, _ placement: [String: Double]) {
        passwordFrameWaiters.removeValue(forKey: nonce)?.then(placement)
    }

    package struct PasswordContinuation {
        let id: UUID
        let expires: Date
    }

    /// A continuation keeps its original authorization through both asynchronous reads.
    /// A replacement username step, navigation or expired choice revokes the pending fill.
    private func permitsPasswordContinuation(_ continuation: PasswordContinuation, origin: PasswordOrigin,
                                              account: String? = nil) -> Bool {
        guard let step = passwordStep, step.id == continuation.id, step.expires == continuation.expires,
              step.continuationAllowed, !step.awaitingNavigation, step.expires > .now,
              passwordContinuationFill?.id != continuation.id,
              step.origin == origin, secureOrigin == origin else { return false }
        return account.map { $0.caseInsensitiveCompare(step.account) == .orderedSame } ?? true
    }

    /// Only ever on request (the menu command). One saved login fills straight in; several
    /// put the list under the username field and wait — guessing which of your two accounts
    /// you meant is worse than asking.
    ///
    /// Names only until something is chosen: deciding *whether* to ask decrypts nothing.
    package func fillPassword(announcing: Bool = false, automatic: Bool = false,
                      target: String? = nil, accountHint: String? = nil, continuation: PasswordContinuation? = nil) {
        // While a main-frame load is pending, WebKit's url already names the destination
        // but the outgoing document is still the one on screen.
        guard !isPrivate, !provisional, let origin = secureOrigin else {
            if announcing {
                Toasts.show(isPrivate ? "Passwords don’t fill in private windows" : "No saved password for this page", kind: .info)
            }
            return
        }
        if let continuation, !permitsPasswordContinuation(continuation, origin: origin, account: accountHint) { return }
        let host = origin.host
        // Capture a concrete target before reading any secret or opening the chooser.
        guard let target else {
            let page = web, pageURL = page.url, document = readingDocumentGeneration
            page.evaluateQuietly("window.__vaneAnchor && window.__vaneAnchor()",
                                 in: Autofill.world) { [weak self, weak page] result in
                guard let self, let page, self.existingWeb === page, page.url == pageURL,
                      self.readingDocumentGeneration == document else { return }
                guard case let .success(value) = result, let raw = value as? String,
                      let data = raw.data(using: .utf8),
                      let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let target = body["target"] as? String else {
                    // Also a sign-in inside another site's frame, which only its own field opens.
                    if announcing {
                        Toasts.show("No sign-in form found", kind: .info,
                                    detail: "If this page has one, click its field to see your saved logins.")
                    }
                    return
                }
                self.fillPassword(announcing: announcing, automatic: automatic, target: target,
                                  accountHint: body["accountHint"] as? String, continuation: continuation)
            }
            return
        }
        readPasswordLogins(origin: origin, announcing: announcing) { [weak self] hits in
            guard let self else { return }
            if let continuation, !self.permitsPasswordContinuation(continuation, origin: origin, account: accountHint) { return }
            var hits = hits
            if automatic, let hint = accountHint, !hint.isEmpty {
                let exact = hits.filter { $0.account == hint }
                hits = exact.isEmpty ? hits.filter { $0.account.caseInsensitiveCompare(hint) == .orderedSame } : exact
            }
            guard hits.count > 1 else {
                if let one = hits.first {
                    self.fill(one, automatic: automatic, target: target, continuation: continuation)
                } else if announcing { Toasts.show("No saved password for \(host)", kind: .info) }
                return
            }
            if automatic { return }
            let page = self.web, pageURL = page.url, document = self.readingDocumentGeneration
            let request = self.passwordReadRequest
            page.evaluateQuietly(Autofill.anchorJS(target: target),
                                 in: Autofill.world) { [weak self, weak page] result in
                guard case let .success(value) = result, let raw = value as? String,
                      let json = raw.data(using: .utf8),
                      let rect = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                      let self, let page, self.existingWeb === page, page.url == pageURL,
                      self.readingDocumentGeneration == document, self.secureOrigin == origin,
                      self.passwordReadRequest == request else { return }
                self.openChooser(host: host, accounts: hits.map(\.account), at: rect.compactMapValues { $0 as? Double },
                                 target: target, accountHint: accountHint, byUser: announcing && !automatic)
            }
        }
    }

    private func readPasswordLogins(origin: PasswordOrigin, announcing: Bool, frame: PasswordFrame? = nil,
                                    completion: @escaping @MainActor ([Passwords.Login]) -> Void) {
        guard !isPrivate, passwordOriginCurrent(origin, frame: frame), let page = existingWeb else { return }
        passwordReadTask?.cancel()
        let request = UUID(), document = readingDocumentGeneration, pageURL = page.url
        let profile = profileID, reader = passwordReader
        passwordReadRequest = request
        passwordReadFrame = frame
        passwordReadTask = Task { [weak self, weak page] in
            do {
                let hits = try await reader.logins(origin: origin, profileID: profile)
                guard let self, let page, !Task.isCancelled, !self.tornDown, !self.suspended,
                      !self.isPrivate, self.profileID == profile, self.existingWeb === page,
                      page.url == pageURL, self.readingDocumentGeneration == document,
                      self.passwordOriginCurrent(origin, frame: frame), self.passwordReadRequest == request else { return }
                completion(hits)
            } catch {
                guard let self, let page, !Task.isCancelled, !self.tornDown,
                      self.existingWeb === page, page.url == pageURL,
                      self.readingDocumentGeneration == document, self.passwordOriginCurrent(origin, frame: frame),
                      self.passwordReadRequest == request else { return }
                self.passwordSaveProblem = error.localizedDescription
                if announcing { Toasts.show("Couldn’t read saved passwords", kind: .error, detail: error.localizedDescription) }
            }
        }
    }

    /// Fills both fields and remembers the choice, so this account leads the list next time.
    /// The password is read here and nowhere else, and lives exactly as long as the call.
    func fill(_ login: Passwords.Login, automatic: Bool = false, target: String? = nil,
              continuation: PasswordContinuation? = nil, focused: Bool = false) {
        // A chooser opened by a cross-origin frame fills that frame and nothing else.
        let frame = passwordFrame(for: target)
        guard !isPrivate, !provisional, passwordOriginCurrent(login.origin, frame: frame),
              frame == nil || continuation == nil else { return }
        if let continuation, !permitsPasswordContinuation(continuation, origin: login.origin, account: login.account) { return }
        guard let target else {
            let page = web, pageURL = page.url, document = readingDocumentGeneration
            page.evaluateQuietly("window.__vaneAnchor && window.__vaneAnchor()",
                                 in: Autofill.world) { [weak self, weak page] result in
                guard let self, let page, self.existingWeb === page, page.url == pageURL,
                      self.readingDocumentGeneration == document,
                      case let .success(value) = result, let raw = value as? String,
                      let data = raw.data(using: .utf8),
                      let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let target = body["target"] as? String else { return }
                self.fill(login, automatic: automatic, target: target, continuation: continuation)
            }
            return
        }
        closeChooser(.filled)
        // A list still on its way has been answered: opening it now would cancel this fill.
        if !automatic { passwordFrameWaiters.removeAll() }
        passwordReadTask?.cancel()
        let request = UUID(), document = readingDocumentGeneration
        let page = web, pageURL = page.url, profile = profileID, reader = passwordReader
        // The isolated script's token says when only a username can be written. That step
        // releases no secret, so it reads none and asks nobody. Anything else fails closed.
        let needsSecret = !target.contains(":username:"), gate = passwordFillGate
        passwordReadRequest = request
        passwordReadFrame = frame
        passwordExplicitFillRequest = automatic ? nil : request
        passwordPendingExplicitFill = automatic ? nil : (request, target)
        passwordAuthenticatingFill = needsSecret && gate.needsPrompt ? request : nil
        passwordPromptTookKey = false
        // Everything a fill was authorized against. Rechecked after each suspension, and the
        // system prompt is the long one: a navigation behind it must end the fill.
        let current: @MainActor () -> Bool = { [weak self, weak page] in
            guard let self, let page else { return false }
            return !Task.isCancelled && !self.tornDown && !self.suspended && !self.isPrivate
                && self.profileID == profile && self.existingWeb === page && page.url == pageURL
                && self.readingDocumentGeneration == document && !self.provisional
                && self.passwordOriginCurrent(login.origin, frame: frame)
                && (frame.map { self.passwordFrames[target]?.info === $0.info } ?? true)
                && self.passwordReadRequest == request
                && (continuation.map { self.permitsPasswordContinuation($0, origin: login.origin, account: login.account) } ?? true)
        }
        passwordReadTask = Task { [weak self, weak page] in
            var delivered = false
            defer {
                if !delivered, self?.passwordAuthenticatingFill == request { self?.passwordAuthenticatingFill = nil }
                if !delivered, self?.passwordPendingExplicitFill?.request == request { self?.passwordPendingExplicitFill = nil }
            }
            do {
                if let continuation {
                    guard !Task.isCancelled,
                          self?.permitsPasswordContinuation(continuation, origin: login.origin, account: login.account) == true else { return }
                }
                var password = ""
                if needsSecret {
                    guard await gate.authorize("fill your password for \(login.host)") else {
                        guard current(), let self else { return }
                        // Closing the prompt refocuses the field; that is not a request to ask again.
                        self.lastFilledAt = .now
                        if let continuation, self.passwordStep?.id == continuation.id {
                            self.passwordStep?.continuationAllowed = false
                        }
                        if !automatic { axAnnounce("Password not filled.") }
                        return
                    }
                    guard current() else { return }
                    guard let secret = try await reader.secret(login, profileID: profile)
                    else { throw Passwords.Failure(status: errSecItemNotFound) }
                    password = secret
                }
                guard current(), let self, let page else { return }
                if let continuation {
                    self.passwordContinuationFill = (continuation.id, request, document, nil)
                }
                delivered = true
                page.evaluateJavaScript(Autofill.fillJS(account: login.account, password: password,
                                                     automatic: automatic, target: target, continuation: continuation != nil,
                                                     focused: focused, origin: login.origin),
                                       in: frame?.info, in: Autofill.world) { [weak self, weak page] result in
                    guard let self else { return }
                    if self.passwordAuthenticatingFill == request { self.passwordAuthenticatingFill = nil }
                    if self.passwordPendingExplicitFill?.request == request { self.passwordPendingExplicitFill = nil }
                    var retryRejectedTarget = false
                    defer {
                        if self.passwordContinuationFill?.request == request {
                            let target = self.passwordContinuationFill?.pendingTarget
                            self.passwordContinuationFill = nil
                            // Only an explicit false reports rejection before delivery.
                            // A queued target still passes every ordinary authorization,
                            // document, origin and DOM-target check on its fresh attempt.
                            if retryRejectedTarget, self.passwordExplicitFillRequest == nil,
                               let continuation, let target {
                                self.fillPassword(automatic: true, target: target, accountHint: login.account,
                                                  continuation: continuation)
                            }
                        }
                    }
                    guard let page, !self.tornDown, !self.suspended, !self.isPrivate,
                          self.existingWeb === page, page.url == pageURL,
                          self.readingDocumentGeneration == document, self.passwordOriginCurrent(login.origin, frame: frame),
                          self.profileID == profile,
                          case let .success(value) = result else { return }
                    if let continuation {
                        guard let claim = self.passwordContinuationFill, claim.request == request,
                              claim.id == continuation.id, claim.document == document else { return }
                        // Focus can supersede the metadata request after WebKit has
                        // already delivered the secret. Consume only this owned,
                        // scoped success, even when that newer request is current.
                        if (value as? Bool) == true, self.passwordStep?.id == continuation.id,
                           self.passwordStep?.expires == continuation.expires {
                            self.passwordStep?.continuationAllowed = false
                        } else if (value as? Bool) == false { retryRejectedTarget = true }
                    }
                    guard self.passwordReadRequest == request else { return }
                    if (value as? Bool) == true {
                        if !automatic {
                            self.chosenAccount = (login.origin, login.account, target, document, .now.addingTimeInterval(120))
                            self.passwordStep?.continuationAllowed = false
                        }
                        self.lastFilledAt = .now
                        Passwords.recordUse(origin: login.origin, account: login.account, profileID: profile)
                    } else if !automatic {
                        Toasts.show("Couldn’t fill password", kind: .error, detail: "The sign-in form changed, or it is for another account.")
                    }
                }
            } catch {
                guard let self, let page, !Task.isCancelled, !self.tornDown,
                      self.existingWeb === page, page.url == pageURL,
                      self.readingDocumentGeneration == document, self.passwordOriginCurrent(login.origin, frame: frame),
                      self.passwordReadRequest == request else { return }
                self.passwordSaveProblem = error.localizedDescription
                if !automatic { Toasts.show("Couldn’t fill password", kind: .error, detail: error.localizedDescription) }
            }
        }
    }

    /// The chooser's row action. It carries its own host and account rather than reading
    /// `passwordChoice`, because by the time a click completes the list may already be gone:
    /// the mouse-*down* takes first responder off the web view, the page reports that as a
    /// blur, and the blur is a dismiss. Reading the state here lost every click.
    func fillChosen(host: String, account: String, port: Int = 443, target: String? = nil) {
        guard !isPrivate else { return }
        // The secret reader resolves an owned persistent reference for this exact
        // account; another metadata enumeration would add a blur/dismiss race here.
        fill(.init(origin: PasswordOrigin(host: host, port: port), account: account), target: target,
             focused: target != nil && target == passwordFocusTarget)
    }

    /// Whether the pointer is over the list. Set by the view; read by `closeChooser` for the
    /// one blur that must not close it — the one caused by pressing a row.
    var chooserHovered = false

    /// Everything that closes the list goes through here, so the rule lives in exactly one
    /// place — `PasswordChooser.opens` — and cannot drift between the page's events, the
    /// window's, and the keyboard's.
    func closeChooser(_ event: ChooserEvent) {
        let choosingBlur = event == .blur && passwordExplicitFillRequest == passwordReadRequest
        let authenticating = (event == .blur || event == .resign) && passwordAuthenticatingFill == passwordReadRequest
        if authenticating { passwordPromptTookKey = true }
        if event != .filled && !choosingBlur && !authenticating && !PasswordChooser.opens(event,
                sinceFill: Date.now.timeIntervalSince(lastFilledAt), pointerInside: chooserHovered) {
            passwordReadTask?.cancel()
            passwordReadRequest = UUID()
            // The page's own events can be the keyboard moving on into a frame's field.
            if event == .resign || event == .tabSwitch { passwordFrameWaiters.removeAll() }
        }

        guard passwordChoice != nil || passwordGeneration != nil,
              !PasswordChooser.opens(event,
                                     sinceFill: Date.now.timeIntervalSince(lastFilledAt),
                                     pointerInside: chooserHovered)
        else { return }
        passwordChoice = nil
        passwordGeneration = nil
        passwordGenerationProblem = nil
    }

    func useGeneratedPassword(_ options: PasswordGenerator.Options) {
        guard !isPrivate, options.hasCharacters, let generation = passwordGeneration,
              secureOrigin == generation.origin else { return }
        let page = web, pageURL = page.url, document = readingDocumentGeneration
        var options = options
        if let max = generation.maxLength { options.length = min(options.length, max) }
        let password = PasswordGenerator.generate(options: options)
        page.evaluateJavaScript(Autofill.generateJS(password: password, target: generation.target),
                                in: nil, in: Autofill.world) { [weak self, weak page] result in
            guard let self, let page, self.existingWeb === page, page.url == pageURL,
                  self.readingDocumentGeneration == document,
                  self.secureOrigin == generation.origin, self.passwordGeneration == generation else { return }
            if case .success(let value) = result, value as? Bool == true {
                self.lastFilledAt = .now
                self.closeChooser(.filled)
                axAnnounce("Generated password filled. Review the form before submitting.")
            } else {
                self.passwordGenerationProblem = "The fields changed or reject this length. Focus the new password and try again."
                axAnnounce(self.passwordGenerationProblem ?? "")
            }
        }
    }

    /// `{x, y, w}` in CSS pixels under the username field, scaled by the page zoom into the
    /// web view's own coordinates; `PasswordChooser.place` then keeps it inside the pane.
    /// ponytail: the anchor is read once, when the list opens — nothing tracks the element
    /// after that, which is why every scroll, blur and click closes the list instead.
    private func openChooser(host: String, accounts: [String], at r: [String: Double],
                             target: String? = nil, accountHint: String? = nil, focused: Bool = false,
                             frame: PasswordFrame? = nil, byUser: Bool = false) {
        guard !isPrivate, !focused || pageHoldsKeyboard else { return }
        guard PasswordChooser.opens(.focus, sinceFill: Date.now.timeIntervalSince(lastFilledAt)),
              let x = r["x"], let y = r["y"], let w = r["w"] else { return }
        let z = web.pageZoom
        let anchor = CGRect(x: x * z, y: y * z, width: w * z, height: 0)
        // Open only if it would actually be on the page. `place` refuses an anchor outside
        // the viewport, and a list that is "open" but drawn nowhere is worse than no list at
        // all: the keyboard handler still swallows the arrows and Return still fills, with
        // nothing on screen to say why.
        guard PasswordChooser.place(anchor: anchor, in: web.bounds.size,
                                    height: PasswordChooser.height(rows: accounts.count, in: web.bounds.size)) != nil
        else { return }
        guard let origin = frame?.origin ?? secureOrigin, origin.host == host,
              passwordOriginCurrent(origin, frame: frame),
              frame.map({ f in target.flatMap { passwordFrames[$0] }?.info === f.info }) ?? true else { return }
        passwordGeneration = nil
        passwordFocusTarget = focused ? target : nil
        passwordChoice = PasswordChoice(target: target, port: origin.port, host: host, accounts: accounts, anchor: anchor,
                                        selected: accountHint.flatMap { accounts.firstIndex(of: $0) } ?? 0,
                                        walked: byUser) // Fill Password from the menu: no page opened it
    }

    func expectNavigation(_ navigation: WKNavigation?) {
        guard !tornDown, !suspended else { return }
        if navigationState.expect(navigation) { CertificateTrust.navigationStarted(in: self) }
    }

    private func ownsNavigation(_ navigation: WKNavigation?, in w: WKWebView) -> Bool {
        w === existingWeb && !tornDown && !suspended && navigationState.accepts(navigation)
    }

    /// Whether the page on screen has an article Reader could show.
    private func probeReader(_ url: URL, in w: WKWebView, after wait: Duration? = nil) {
        readerProbe?.cancel()
        let document = readingDocumentGeneration
        readerProbe = Task { [weak self, weak w] in
            if let wait { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, let w, self?.existingWeb === w, w.url == url,
                  self?.readingDocumentGeneration == document else { return }
            Trace.note("reader probe")
            // A page probe may finish after Close. Keep the tab weak across WebKit's
            // async reply so this background check cannot prolong the closed tab's life.
            let available = await ReaderHooks.isAvailable(w)
            guard let self, self.existingWeb === w, w.url == url,
                  self.readingDocumentGeneration == document else { return }
            self.readerAvailable = available
            Trace.note("reader probe answered")
        }
    }

    private func recordSameDocumentVisit(in w: WKWebView) {
        guard !loading, !w.isLoading, !displayingNavigationError,
              navigationState.lastHistoryURL != nil, let url = w.url,
              w.backForwardList.currentItem?.url == url,
              navigationState.lastHistoryURL != url else { return }
        // A site that shows its next page without loading one gives the address first and the
        // text after. A place further down the same page changes nothing.
        if !Self.sameDocument(url, from: navigationState.lastHistoryURL) { probeReader(url, in: w, after: .seconds(1.5)) }
        navigationState.lastHistoryURL = url
        if !isPrivate { history.recordNavigation(url, title: w.title ?? "") }
    }

    func allowCertificateNavigation(to url: URL?, byUser: Bool = false, link: Bool = false) {
        if followedSubmission?.mayBeOwn(active: navigationState.active, finished: navigationState.finished,
                                        byUser: byUser, link: link) != true {
            followedSubmission = nil
            validatePasswordSubmissionNavigation(to: url)
        }
        navigationState.cancelPrompt()
        CertificateTrust.navigationStarted(in: self)
        // WebKit may cancel the previous navigation after this policy answer and
        // before starting the new one. That old callback must not clear this target.
        certificateNavigation = nil
        certificateDestinationURL = url
    }

    private func finishCertificateNavigation(_ navigation: WKNavigation?, in w: WKWebView) {
        guard w === existingWeb, let navigation, certificateNavigation === navigation else { return }
        certificateDestinationURL = nil
        certificateNavigation = nil
    }

    package func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        guard w === existingWeb else { return }
        DiagnosticLog.shared.record(.webContentTerminated, isPrivate: isPrivate)
        // Retain URL/title, but never feed the dead page's opaque POST history back into
        // WebKit. Selection, split mounting and autosave must not cause another load.
        parkedURL = currentURL ?? URL(string: address)
        parkedState = nil
        needsRecovery = true
        suspended = true
        loading = false
        progress = 0
        canGoBack = false; canGoForward = false
        windowSnapshot = nil
        passwordChoice = nil; passwordGeneration = nil; pendingSave = nil
        editableFrames.removeAll()
        SiteBoosts.navigation(tab: self)
        FileUploads.cancel(tabID: id)
        PageDialogs.cancel(tabID: id)
        endPermissionDocument()
        pictureInPicture = false
        pipFrame = nil
        MediaState.shared.forget(id)
        release()
    }

    private func cancelPasswordRead() {
        passwordReadTask?.cancel()
        passwordReadRequest = UUID()
        passwordFrameWaiters.removeAll()
    }

    package func webView(_ w: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        #if DEBUG
        recordNavigationStage("provisional-received", navigation: navigation,
                              detail: "viewOwned=\(w === existingWeb), tornDown=\(tornDown), suspended=\(suspended)")
        #endif
        guard w === existingWeb, !tornDown, !suspended else { return }
        (w as? LinkContextWebView)?.steps.started()
        guard navigationState.begin(navigation) else { return }
        DiagnosticLog.shared.record(.navigationStarted, isPrivate: isPrivate)
        #if DEBUG
        recordNavigationStage("provisional-accepted", navigation: navigation)
        #endif
        provisional = true
        if displayingNavigationError, let typedFailure, w.url == typedFailure, navigation !== navigationState.simulated {
            typedUpgrade = navigation
        }
        retitleTask?.cancel()
        if var follow = followedSubmission {
            if follow.started(navigation) { followedSubmission = follow }
            else { followedSubmission = nil; validatePasswordSubmissionNavigation(to: w.url) }
        }
        // A fill waiting on Touch ID belongs to the page that asked; cancelling it takes the
        // prompt down, so approving it afterwards cannot open the window for nothing.
        cancelPasswordRead()
        if w === existingWeb {
            readingDocumentGeneration = UUID()
            passwordContinuationFill = nil
            chosenAccount = nil
            // The reader page stays until a commit: a download or Stop leaves it on screen.
            Reader.entering[id] = nil
        }
        if w === existingWeb { SiteBoosts.beginNavigation(tab: self) }
        if w === existingWeb {
            FileUploads.cancel(tabID: id)
            PageDialogs.cancel(tabID: id, moved: true)
            endPermissionDocument(navigationStarted: true)
            certificateNavigation = navigation
        }
        Trace.begin(id)
        hoveredLink = nil
        (w as? LinkContextWebView)?.navigationStarted()
        CertificateTrust.navigationStarted(in: self)
        Previews.shared.cancel(from: self)      // this page's hovered link is gone
        // Whatever was focused belongs to the page being left, frames and all; the incoming
        // one says so itself as soon as its script runs in each of them.
        editableFrames = []
        closeChooser(.navigate)       // …and so is the form the account list was anchored to
        loading = true
        hasEverLoaded = true          // whatever it turns out to be, this tab has a page now
        progress = 0.08        // a sliver immediately, so the bar never appears to stall at 0
    }

    package func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        #if DEBUG
        recordNavigationStage("failure-received", navigation: navigation,
                              detail: "code=\((error as NSError).code), owned=\(ownsNavigation(navigation, in: w))")
        #endif
        guard ownsNavigation(navigation, in: w) else { return }
        DiagnosticLog.shared.record(.navigationFailed, code: (error as NSError).code, isPrivate: isPrivate)
        #if DEBUG
        recordNavigationStage("failure-accepted", navigation: navigation)
        #endif
        navigationState.finished = true
        finishCertificateNavigation(navigation, in: w)
        loading = false
        extensions.setNeedsSync()
        // No error page: this document committed, and what arrived of it is still worth reading.
        recordStoppedVisit(in: w)
    }

    /// A committed page that never finishes (Stop once it is on screen, `window.stop()`, a body
    /// cut off midway) is still a visit: didFinish, where History and a pinned tab's saved
    /// record follow the page, never comes for it.
    private func recordStoppedVisit(in w: WKWebView) {
        // A link clicked before the page finished ends it too, and `w.url` is the link's by then.
        guard let url = provisional ? committedURL : w.url else { return }
        navigationState.lastHistoryURL = displayingNavigationError ? nil : url
        if !displayingNavigationError, !isPrivate { history.recordNavigation(url, title: w.title ?? "") }
        if stays { TabStore.savePins(owning: self) }
    }

    package func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        #if DEBUG
        recordNavigationStage("provisional-failure-received", navigation: navigation,
                              detail: "code=\((error as NSError).code), owned=\(ownsNavigation(navigation, in: w))")
        #endif
        // Only the current navigation's failure means nothing is pending: a superseded
        // load fails after its replacement was allowed.
        if ownsNavigation(navigation, in: w) { (w as? LinkContextWebView)?.steps.ownLoad = false }
        guard ownsNavigation(navigation, in: w) else {
            // Stop had retired it already. Only now has WebKit's url fallen back as well.
            if w === existingWeb, let navigation, navigation === stoppedLoad {
                stoppedLoad = nil
                (w as? LinkContextWebView)?.steps.ownLoad = false
                provisional = false
                provisionalTarget = nil
                // Nothing committed yet: the typed address stays, to correct or try again. The
                // page's own url, not the one it came with: its script may have changed it since.
                // A tab stopped while waking has no page to fall back to, and keeps its address.
                if committedURL != nil, w.url != nil {
                    showCommitted(w, sameDocument: true)
                    recordSameDocumentVisit(in: w)
                }
            }
            return
        }
        DiagnosticLog.shared.record(.provisionalNavigationFailed, code: (error as NSError).code, isPrivate: isPrivate)
        TabShareHooks.responseAbandoned(self)
        #if DEBUG
        recordNavigationStage("provisional-failure-accepted", navigation: navigation)
        #endif
        // Back to the page that never left; WebKit's url falls back to it as well. With no page yet
        // (Go Back on a certificate warning in a new tab) the address asked for stays, as after Stop.
        provisional = false
        if !editing, let committedURL { address = committedURL.absoluteString }
        navigationState.finished = true
        finishCertificateNavigation(navigation, in: w)
        loading = false
        extensions.setNeedsSync()
        if continueWithoutWorker(after: error, navigation: navigation, in: w) { return }
        continuedWithoutWorker = false
        failedForm = provisionalForm
        let first = navigation != nil && navigation === plainTry?.load ? plainTry?.from : nil
        plainTry = nil
        show(error, in: w, requested: provisionalTarget, typed: navigation === typedUpgrade, first: first)
    }

    /// Under memory pressure WebKit stops a site's service worker the moment its last page
    /// goes. A redirect takes that page away mid-load, so the load fails (WebKitInternal 0,
    /// "Service Worker context closed") every time it is tried. Ask for where the redirect
    /// was going instead. Once, and only for a load Vane started: a page's own navigation
    /// re-issued as Vane's would pass for the user's (SameSite cookies).
    private func continueWithoutWorker(after error: Error, navigation: WKNavigation?, in w: WKWebView) -> Bool {
        let e = error as NSError
        // Worker failures that name a URL may have reached the server; those are not sent again.
        guard e.domain == "WebKitInternal", e.code == 0, e.userInfo[NSURLErrorFailingURLErrorKey] == nil,
              !continuedWithoutWorker, provisionalIsGET,
              let navigation, navigation === actAsChromeOwn, let target = provisionalTarget else { return false }
        continuedWithoutWorker = true
        leaveAgreed = true   // the page let this navigation go already
        expectNavigation(w.load(URLRequest(url: target)))
        return true
    }

    package func webView(_ w: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard ownsNavigation(navigation, in: w) else { return }
        typedUpgrade = nil
        plainTry = nil
        certificateNavigation = navigation
        certificateDestinationURL = w.url
        provisionalForm = nil   // the site has it
        if followedSubmission?.owns(navigation) == true { followSubmission(to: w.url) }
        else { validatePasswordSubmissionNavigation(to: w.url) }
    }

    /// loadSimulatedRequest, not loadHTMLString: it leaves the failed url in the address bar
    /// and in `location`, so the page's own Try Again button retries the right thing.
    /// `requested`: what was being loaded, for an error that names no URL.
    /// `typed`: it was what `typedUpgrade` loads.
    /// `first`: the address tried before this one, which Try Again starts from.
    func show(_ error: Error, in w: WKWebView, requested: URL? = nil, typed: Bool = false, first: URL? = nil) {
        guard w === existingWeb, !tornDown, !suspended else { return }
        guard ErrorPage.shouldShow(error) else {
            // Nothing to draw and nothing coming: the navigation was cancelled — by a
            // download, by a policy decision — and a Peek opened for it would sit there as
            // an empty card with no way to know it was finished. See Peek.swift.
            Peek.dismissIfBlank(self)
            return
        }
        let failed = first ?? (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL
            ?? requested ?? URL(string: address)
        guard let failed else { return }
        // Only the address that was typed: a rule may have led the load to another one.
        let typed = typed && failed.host == requested?.host
        // An https attempt we made ourselves that never connected. The honest page is the
        // https-only interstitial, which offers a way through; "the secure connection
        // failed" offers none.
        let http = first == nil ? HTTPSOnly.downgradeOffer(after: error, url: failed, typed: typed, profileID: profileID) : nil
        openPortal(after: error, in: w, shown: (http ?? failed).host)
        leaveAgreed = true   // the page let the failed navigation go already
        if let http {
            // With the mode off nobody asked to be stopped: a typed name is tried on http, as in other browsers.
            if typed, !HTTPSOnly.enabled {
                plainTry = (w.load(URLRequest(url: http)), failed)
                expectNavigation(plainTry?.load)
                return
            }
            let sentinel = HTTPSOnly.sentinel(for: http)!
            navigationState.simulated = w.loadSimulatedRequest(URLRequest(url: http),
                                   responseHTML: HTTPSOnly.interstitial(for: http, sentinel: sentinel, in: w))
            httpsOnlyContinuation = (http, sentinel)
            expectNavigation(navigationState.simulated)
            return
        }
        typedFailure = first ?? (typed ? failed : nil)
        // Exclude this exact simulated navigation, even if another load replaces it.
        navigationState.simulated = w.loadSimulatedRequest(URLRequest(url: failed),
                               responseHTML: ErrorPage.html(for: error, url: failed))
        expectNavigation(navigationState.simulated)
    }

    /// A Wi-Fi network that wants a login first: this tab opens its login page. The check
    /// takes up to 5 s; if by then you've gone elsewhere (another site), the tab is left alone.
    /// `certificate`: the load whose certificate is being asked about, which Go Back ends.
    package func openPortal(after error: Error, in w: WKWebView, shown: String?, certificate: URL? = nil) {
        CaptivePortal.check(after: error) { [weak self, weak w] portal in
            guard let self, let w, w === self.existingWeb, !self.tornDown, !self.suspended,
                  w.url?.host == shown, certificate == nil || self.certificateNavigationURL == certificate else { return false }
            self.portalChain = true
            self.leaveAgreed = true   // the page let the failed navigation go already
            w.load(URLRequest(url: portal))
            return true
        }
    }

    package func webView(_ w: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Trace.note("trust")
        defer { Trace.note("trust answered") }
        #if DEBUG
        if let answer = challengeAnswerForTesting?(challenge) { return answer }
        #endif
        return await CertificateTrust.handle(challenge: challenge, tab: self, web: w)
    }
    #if DEBUG
    /// A fixture's own answer, so a local TLS server can stand in for a publicly trusted
    /// site without a certificate exception (which would rightly bar its passwords).
    var challengeAnswerForTesting: ((URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)?)?
    #endif

    package func webView(_ w: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        guard let kind = SitePermissions.Kind(type) else { decisionHandler(.deny); return }
        SitePermissions.handle(origin: origin, frame: frame, type: kind, tab: self, web: w, completion: decisionHandler)
    }

    /// macOS 26 WebKit uses this pre-public delegate selector (available since macOS 12).
    /// Keep the same permission path and document/origin checks as the public callback.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func legacyLocationPermission(_ w: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                                  decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        SitePermissions.handle(origin: origin, frame: frame, type: .location, tab: self, web: w, completion: decisionHandler)
    }

    /// `navigator.permissions.query`. Unanswered, WebKit says "prompt" even to a site that is always
    /// allowed, and a call page then stops to ask for a camera it already has. No public API yet.
    @objc(_webView:queryPermission:forOrigin:completionHandler:)
    func queryPermission(_ w: WKWebView, name: String, origin: WKSecurityOrigin,
                         completionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let scope = SitePermissions.Scope(scheme: origin.protocol, host: origin.host, port: origin.port,
                                          profileID: profileID, privateTabID: isPrivate ? id : nil)
        completionHandler(SitePermissions.queried(name, scope: scope, tabID: id,
                                                  visible: w.window?.isVisible == true && !w.isOutOfSight))
    }

    /// The page that has the pointer (`requestPointerLock`), as 3D games and design tools do.
    private(set) static weak var pointerHolder: WKWebView?

    /// Unanswered, WebKit refuses every request. As in Chrome there is no question: WebKit has
    /// already asked for a click and the keyboard focus, and it lets go by itself on Escape and
    /// whenever the page loses its focus, its window or its document. No public API yet.
    @objc(_webViewDidRequestPointerLock:completionHandler:)
    func pointerLockRequested(_ w: WKWebView, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard existingWeb === w, !tornDown, w.window?.isKeyWindow == true, !w.isOutOfSight else { return completionHandler(false) }
        Tab.pointerHolder = w
        completionHandler(true)
        FullscreenNotice.pointerTaken(pageURL: currentURL, over: w)
    }

    @objc(_webViewDidLosePointerLock:)
    func pointerLockLost(_ w: WKWebView) {
        guard Tab.pointerHolder === w else { return }
        Tab.pointerWasFreed()
        FullscreenNotice.pointerFreed(over: w)
    }

    private static func pointerWasFreed() {
        pointerHolder = nil
        escapeDeadline?.cancel(); escapeDeadline = nil
    }

    /// When the Escape that went to the page was pressed, and what to do if the page is stuck.
    private static var escapeSent: TimeInterval?
    private static var escapeDeadline: DispatchWorkItem?

    /// Escape gives the pointer back, and WebKit does that when the page gets the key. So it goes
    /// there past everything else Escape does here: a page that never stops loading, or one in
    /// a Peek, would otherwise keep the pointer.
    package static func escapeFreesPointer(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53 else { return false }
        // WebKit sends a key the page left alone through the app once more, and held down it
        // repeats. The pointer is back by then, but it is still the same press.
        if let escapeSent, event.isARepeat || event.timestamp == escapeSent { return true }
        escapeSent = nil
        guard let web = pointerHolder, let window = web.window, window === event.window else { return false }
        escapeSent = event.timestamp
        web.keyDown(with: event)
        // Only a page that still runs gives it back on Escape; WebKit takes it from any that loses the focus.
        let deadline = DispatchWorkItem { [weak web] in
            if let web, pointerHolder === web { web.window?.makeFirstResponder(nil) }
        }
        escapeDeadline?.cancel()
        escapeDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: deadline)
        return true
    }

    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    package func webView(_ w: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        SitePermissions.handle(origin: origin, frame: frame, type: .location, tab: self, web: w, completion: decisionHandler)
    }
    #endif

    /// The destination is final here — redirects are done — and the new document has not
    /// laid out yet, so the remembered zoom is on before the page is ever painted.
    /// didStartProvisionalNavigation is too early (the url is still provisional, so a
    /// redirect applies the wrong site's level) and didFinish is too late (the page has
    /// already painted at the old zoom, which reads as a visible reflow bug).
    package func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) {
        #if DEBUG
        recordNavigationStage("commit-received", navigation: navigation,
                              detail: "owned=\(ownsNavigation(navigation, in: w))")
        #endif
        if w === existingWeb { (w as? LinkContextWebView)?.steps.committed(in: w.backForwardList) }
        guard ownsNavigation(navigation, in: w) else { return }
        cancelPasswordRead()
        if navigationState.simulated !== navigation {
            httpsOnlyContinuation = nil
            failedForm = nil
            waking = nil
            HTTPSOnly.noteCommitted(w.url, upgraded: httpsUpgrading, profileID: profileID)
        }
        httpsUpgrading = []
        DiagnosticLog.shared.record(.navigationCommitted, isPrivate: isPrivate)
        // A canceled provisional load/download leaves the old call document alive.
        // Release its status and floating host only when a document replaces it.
        MeetCall.reset(self)
        #if DEBUG
        recordNavigationStage("commit-accepted", navigation: navigation)
        #endif
        continuedWithoutWorker = false
        navigationState.commitDocumentResponse(navigation, at: w.url)
        provisional = false; showCommitted(w)
        if let item = w.backForwardList.currentItem {
            if navigationState.simulated === navigation {
                navigationState.simulatedItems.add(item)
            } else if !navigationState.restoringHistory || navigationState.receivedResponse {
                // Reload reuses the list item. A real response replaces its error document.
                navigationState.simulatedItems.remove(item)
            }
        }
        displayingNavigationError = navigationState.simulated === navigation
            || w.backForwardList.currentItem.map { navigationState.simulatedItems.contains($0) } == true
        updatePageTitle(from: w)
        // Show the cached icon (or start the root probe) now; didFinish only adds the
        // page's declared icons. Heavy pages like Gmail paint seconds before they finish.
        favicons.load(for: self)
        if w === existingWeb {
            touched = false; objectedAt = nil
            previousDocument = committedDocument; committedDocument = readingDocumentGeneration
            Reader.navigationCommitted(self)
            // At commit, not provisional start: a link that turns out to be a download
            // leaves the translated page on screen, and its state with it.
            PageTranslation.forget(tab: self)
            Find.pageChanged(in: self)
            for hook in Array(documentCommitHooks.values) { hook() }
            FileUploads.cancel(tabID: id)
            PageDialogs.cancel(tabID: id, moved: true)
            endPermissionDocument()
            WebNotifications.committed(self)
        }
        finishCertificateNavigation(navigation, in: w)
        Trace.note("committed")
        Zoom.apply(to: self)
        DeveloperMode.apply(to: self)   // localhost → deployed site, and back
        closeChooser(.navigate)       // a redirect lands here without a fresh provisional
        // A password's submission lands with its own navigation, wherever that is.
        if followedSubmission?.owns(navigation) == true {
            followSubmission(to: w.url)
            followedSubmission?.land(at: w.url)
        } else { followedSubmission = nil }
        validatePasswordSubmissionNavigation(to: w.url)
        forgetPasswordFrames()
        if let offer = pendingSave, offer.pageOrigin != secureOrigin { pendingSave = nil; passwordSaveProblem = nil }
        offerPressedLogin()
        if let step = passwordStep, step.awaitingNavigation, step.origin == secureOrigin, step.expires > .now {
            passwordStep?.awaitingNavigation = false
        } else { passwordStep = nil }
        pipFrame = nil                // main-frame navigation: every frame it named has gone
        pictureInPicture = false      // and the document that would have said its video came back
        MediaState.shared.forget(id)   // old documents and their rate limits have gone too
    }

    package func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        guard ownsNavigation(navigation, in: w) else { return }
        DiagnosticLog.shared.record(.navigationFinished, isPrivate: isPrivate)
        if provisional {
            navigationState.commitDocumentResponse(navigation, at: w.url)
            provisional = false; showCommitted(w)
        }
        navigationState.finished = true
        finishCertificateNavigation(navigation, in: w)
        progress = 1
        loading = false
        PageResizeStyle.warm(w)
        CaptivePortal.recheck()
        updatePageTitle(from: w)
        Trace.end(id)
        Trace.note("favicon")
        favicons.load(for: self)
        guard let url = w.url else { return }
        if !displayingNavigationError { PageTranslation.offer(self) }
        probeReader(url, in: w)
        TabAudio.reapply(self)         // no-op unless this tab is muted
        // A page's own window takes its opener's address: not another visit to it.
        let isVisit = !displayingNavigationError && !isPictureInPictureWindow
        navigationState.lastHistoryURL = isVisit ? url : nil
        if isVisit, !isPrivate {
            Trace.note("history")
            history.recordNavigation(url, title: w.title ?? "")
        }
        // A favourite or a pinned tab is the tab itself, wherever it has gone: the record
        // on disk follows it.
        if stays { TabStore.savePins(owning: self) }
    }

    /// WebKit calls this variant when it exists. It only adds the per-site identity (Act as
    /// Chrome) to an allowed main-frame load, before the request goes out.
    package func webView(_ w: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        webView(w, decidePolicyFor: navigationAction) { [weak self] policy in
            if policy == .allow, navigationAction.targetFrame?.isMainFrame == true {
                (w as? LinkContextWebView)?.steps.returning =
                    [.backForward, .reload, .formResubmitted].contains(navigationAction.navigationType)
            }
            // Before the next site's first request, redirects included.
            // ponytail: a download from another host ends it too; this can't tell it from a page yet.
            if policy == .allow, navigationAction.targetFrame?.isMainFrame == true, let self,
               let host = self.adsAllowedOnceHost, navigationAction.request.url?.host()?.lowercased() != host {
                self.adsAllowedOnceHost = nil
            }
            guard policy == .allow, navigationAction.targetFrame?.isMainFrame == true, let self,
                  let retry = ActAsChrome.apply(navigationAction, to: w, preferences: preferences, tab: self)
            else { decisionHandler(policy, preferences); return }
            // Like HTTPS-only: cancel plus a re-load is the only way to change the header.
            decisionHandler(.cancel, preferences)
            #if DEBUG
            self.navigationStageObserver?(NavigationStageEvent(stage: "act-as-chrome-retry",
                identity: .action(self.navigationActionStageSerial), detail: "policy=cancel"))
            #endif
            let n = self.actAsChromeRetries + 1
            let downloads = self.autoDownloads   // the page's own navigation, re-issued
            let follow = self.followedSubmission   // still the page's, though Vane re-loads it
            self.expectNavigation(w.load(retry))   // requested() marks it ours and resets the count
            self.autoDownloads = downloads
            self.followedSubmission = follow
            self.actAsChromeRetries = n
        }
    }

    /// HTTPS-only mode. `.cancel` plus a re-load is the only way to change a navigation's
    /// scheme from here — WebKit does not let the delegate rewrite the request.
    package func webView(_ w: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        #if DEBUG
        let policyHandler: @MainActor (WKNavigationActionPolicy) -> Void
        if let observer = navigationStageObserver {
            navigationActionStageSerial &+= 1
            let identity = NavigationStageIdentity.action(navigationActionStageSerial)
            let method = navigationAction.request.httpMethod ?? "GET"
            let normalizedMethod = ["GET", "HEAD", "POST"].contains(method) ? method : "OTHER"
            observer(NavigationStageEvent(stage: "action-received", identity: identity,
                detail: "type=\(navigationAction.navigationType.rawValue), method=\(normalizedMethod), main=\(navigationAction.targetFrame?.isMainFrame == true), viewOwned=\(w === existingWeb), tornDown=\(tornDown), suspended=\(suspended)"))
            policyHandler = { policy in
                decisionHandler(policy)
                observer(NavigationStageEvent(stage: "action-decision-returned", identity: identity,
                                               detail: "policy=\(policy.rawValue)"))
            }
        } else { policyHandler = decisionHandler }
        #else
        let policyHandler = decisionHandler
        #endif
        guard w === existingWeb, !tornDown, !suspended else { policyHandler(.cancel); return }
        // The address stops following WebKit's url from the moment a main-frame load is
        // allowed: a cross-site load that swaps processes publishes its destination as the
        // url before didStartProvisionalNavigation arrives.
        let decided = policyHandler
        let decisionHandler: @MainActor (WKNavigationActionPolicy) -> Void = { [weak self] policy in
            if policy == .allow, navigationAction.targetFrame?.isMainFrame == true,
               !Tab.sameDocument(navigationAction, from: self?.committedURL) {
                self?.provisional = true
                self?.provisionalTarget = navigationAction.request.url
                self?.provisionalIsGET = (navigationAction.request.httpMethod ?? "GET") == "GET"
                self?.provisionalForm = self?.form(sentBy: navigationAction)
            } else if policy == .cancel {
                if navigationAction.targetFrame?.isMainFrame == true { self?.leaveAgreed = false }
                self?.refusedBeforeStart(navigationAction)
            }
            decided(policy)
        }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *), let navigation = navigationAction.mainFrameNavigation,
           navigationState.isRetired(navigation) { decided(.cancel); return }   // its successor owns `provisional`
        #endif
        // Reload, or Try Again, where a form could not be sent sends the form. WebKit would ask
        // for the address alone, which the site answers with an error of its own.
        if navigationAction.navigationType == .reload, navigationAction.targetFrame?.isMainFrame == true,
           displayingNavigationError, let form = failedForm, form.url == navigationAction.request.url {
            let requestGeneration = navigationState.policyGeneration
            Task { @MainActor [weak self, weak w] in
                guard let self, let w else { decisionHandler(.cancel); return }
                let send = await self.navigationState.confirmResubmission(tab: self, web: w, requestGeneration: requestGeneration,
                                                                          to: form.url)
                decisionHandler(.cancel)
                if send { self.expectNavigation(w.load(form)) }
            }
            return
        }
        // Try Again on a tab that could not load as it woke wakes it again, with its Back list.
        if navigationAction.navigationType == .reload, navigationAction.targetFrame?.isMainFrame == true,
           stillWaking, waking?.url == navigationAction.request.url {
            decisionHandler(.cancel)
            Task { @MainActor [weak self] in self?.revive() }
            return
        }
        if NavigationState.needsResubmissionConsent(navigationAction) {
            let requestGeneration = navigationState.policyGeneration
            Task { @MainActor [weak self, weak w] in
                guard let self, let w,
                      await self.navigationState.confirmResubmission(tab: self, web: w, requestGeneration: requestGeneration,
                                                                    to: navigationAction.request.url) else {
                    decisionHandler(.cancel); return
                }
                self.decideNavigationPolicy(w, action: navigationAction, decisionHandler: decisionHandler)
            }
            return
        }
        decideNavigationPolicy(w, action: navigationAction, decisionHandler: decisionHandler)
    }

    /// The form `action` sends, if Vane can send the same again: see `HTTPSOnly.request(upgrading:)`.
    private func form(sentBy action: WKNavigationAction) -> URLRequest? {
        let request = action.request
        guard let url = request.url, !["GET", "HEAD"].contains((request.httpMethod ?? "GET").uppercased()) else { return nil }
        let source = (action.sourceFrame as WKFrameInfo?)?.securityOrigin.host
        guard var form = HTTPSOnly.request(upgrading: request, to: url, from: source) else {
            // Sent again by Vane, which is no page: still the one it was.
            return failedForm?.url == url ? failedForm : nil
        }
        form.timeoutInterval = request.timeoutInterval
        return form
    }

    /// `asked`: the page on screen has already agreed to be left.
    private func decideNavigationPolicy(_ w: WKWebView, action navigationAction: WKNavigationAction, asked: Bool = false,
                                       decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.scheme?.lowercased() == HTTPSOnly.insecureScheme {
            decisionHandler(.cancel)
            guard navigationAction.navigationType == .linkActivated,
                  navigationAction.sourceFrame.isMainFrame,
                  displayingNavigationError,
                  let at = HTTPSOnly.continuationTarget(url, expected: httpsOnlyContinuation,
                      sourceURL: committedURL,
                      isMainFrame: navigationAction.targetFrame?.isMainFrame == true),
                  w.url == at else { return }
            if HTTPSOnly.confirmAndRemember(at, profileID: profileID) {
                httpsOnlyContinuation = nil
                expectNavigation(w.load(URLRequest(url: at)))
            }
            return
        }
        // Vane's own scheme, before anything else: `vane://oauth/github` is where GitHub
        // sends the answer to a live folder's sign-in, and this is the only place in the
        // system that ever reads one. Cancelled unconditionally, whatever the rest of the
        // url says — WebKit has no loader for it, macOS has no handler for it because the
        // bundle deliberately declares none, and a page that redirects to `vane://anything`
        // gets nothing back at all.
        //
        // Cancelled here, answered only there: `finish` acts on the main frame of the one
        // tab the consent page was opened in and drops every other `vane:` navigation
        // without a trace — see `LiveFolders.accepts`. An iframe on an unrelated page
        // setting `location = "vane://oauth/github?error=x"` must not be able to cancel a
        // sign-in the user is in the middle of in another tab, or to learn from a toast or
        // a closing tab that there was one.
        if let url = navigationAction.request.url, ExternalApps.isOwn(url.scheme) {
            decisionHandler(.cancel)
            LiveFoldersHooks.finish(profileID, url, self,
                                    navigationAction.targetFrame?.isMainFrame == true)
            return
        }
        // A link to another app — zoommtg:, msteams:, mailto:, tel: — is not something
        // WebKit has a loader for: allowing it failed the navigation with "unsupported URL"
        // and the click looked like it did nothing at all. So it is cancelled and asked
        // about instead. Early, because the question is the same wherever the navigation
        // came from and whatever else it also is: the main frame, an iframe, a `location =`
        // redirect, a ⌘-click that would otherwise open a tab that cannot load, or a
        // target=_blank on its way to `createWebViewWith`.
        //
        // Credit the initiating frame's security origin, never the top-level URL.
        if let url = navigationAction.request.url, ExternalApps.isExternal(url.scheme) {
            decisionHandler(.cancel)
            let activated = Popup.readsGesture ? hadInput(in: w) && Popup.userInitiated(navigationAction) : nil
            ExternalApps.offer(url, from: navigationAction.sourceFrame, tab: self,
                               userInitiated: navigationAction.navigationType == .linkActivated || activated == true, activated: activated)
            return
        }
        // A plain click from another site into an installed site web app (Add to Dock)
        // opens that app, as Safari does with its web apps. Never in a private tab.
        if !isPrivate, let url = navigationAction.request.url,
           WebApps.shouldRoute(navigationAction, from: currentURL, profile: profileID),
           WebApps.open(url, profile: profileID) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url {
            guard LinkInteraction.allows(url, from: navigationAction.sourceFrame.request.url) else {
                decisionHandler(.cancel); return
            }
            let target: LinkInteraction.Target = navigationAction.targetFrame.map {
                $0.isMainFrame ? .main : .subframe
            } ?? .newWindow
            // WebKit can retain about:blank in sourceFrame.request after a real page
            // loads. Compare with the tab's live URL so in-page controls stay in place.
            var action = LinkInteraction.route(to: url,
                context: linkContext(target: target),
                modifiers: navigationAction.modifierFlags,
                button: navigationAction.buttonNumber,
                preferences: .current)
            if Popup.readsGesture, !Popup.userInitiated(navigationAction) {
                action = LinkInteraction.scripted(action, canPeek: onPeek != nil, target: target)
            }
            switch action {
            case .little:
                decisionHandler(.cancel)
                LittleArc.open(url, isPrivate: isPrivate, profileID: profileID)
                return
            case .split:
                decisionHandler(.cancel)
                onOpenInSplit?(url)
                return
            case .peek:
                decisionHandler(.cancel)
                onPeek?(url)
                return
            case .tab(let focus):
                if let open = onOpenBeside {
                    decisionHandler(.cancel)
                    open(url, focus)
                    return
                }
            case .navigate, .popup:
                // WebKit must create ordinary target=_blank windows itself so its
                // configuration retains window.opener and scripted close, including
                // from a floating window. createWebViewWith chooses the placement.
                break
            }
        }
        // A link with the download attribute becomes a download here, so it meets the
        // per-page download limit; WebKit sends it to navigationAction:didBecome:,
        // and the response policy never sees it.
        // A local file is never copied into Downloads; a new window's link goes the pop-up path first.
        // Before HTTPS-Only's navigation policy: an upgrade re-issued as a load would turn
        // the download into a navigation, so a cleartext one is fetched over https instead.
        if navigationAction.shouldPerformDownload, navigationAction.targetFrame != nil {
            guard let url = navigationAction.request.url, !url.isFileURL else { decisionHandler(.cancel); return }
            guard HTTPSOnly.blocksDownload(url, profileID: profileID) else {
                AutoDownloads.gate(self, web: w, decision: navigationAction) { [weak self, weak w] allowed in
                    decisionHandler(allowed ? .download : .cancel)
                    if !allowed, let self, let w { dismissDownloadTabIfBlank(w) }
                }
                return
            }
            decisionHandler(.cancel)
            AutoDownloads.gate(self, web: w) { [weak self, weak w] allowed in
                guard let self, let w, w === self.existingWeb, !self.tornDown, !self.suspended else { return }
                guard allowed else { return dismissDownloadTabIfBlank(w) }
                downloadSecurely(url, from: w)
            }
            return
        }
        // `DocumentPictureInPicture`: the window holds what its page put there, and going anywhere else ends it.
        if isPictureInPictureWindow, navigationAction.targetFrame?.isMainFrame == true,
           committedURL != nil || DocumentPictureInPicture.ask(navigationAction.request.url) == nil,   // not the blank page it opens with
           !Self.sameDocument(navigationAction, from: committedURL) {
            decisionHandler(.cancel)
            onClose?()
            return
        }
        // Everything that only looked like leaving the page has gone its own way by now.
        if !asked, navigationAction.targetFrame?.isMainFrame == true, !Self.sameDocument(navigationAction, from: committedURL) {
            let generation = navigationState.policyGeneration
            guard canNavigateAway({ [weak self, weak w] leave in
                guard leave, let self, let w, w === self.existingWeb, !self.tornDown, !self.suspended,
                      self.navigationState.policyGeneration == generation else { decisionHandler(.cancel); return }
                self.decideNavigationPolicy(w, action: navigationAction, asked: true, decisionHandler: decisionHandler)
            }) else { return }
        }
        // The login page's own forms, links and script redirects stay on http until the network lets Apple answer.
        if !CaptivePortal.active { portalChain = false }
        let host = navigationAction.request.url?.host.map(HTTPSOnly.canonical)
        switch HTTPSOnly.decide(navigationAction, profileID: profileID, portal: portalChain && CaptivePortal.active,
                                fresh: host.map { !httpsUpgraded.contains($0) } ?? false) {
        case .allow:
            if navigationAction.targetFrame?.isMainFrame == true {
                let request = navigationAction.request
                if !isPrivate, let owner = ExtensionHost.running(for: profileID)?.owner(of: request.url) {
                    let page = ExtensionHooks.sharedPage(navigationAction, owner)
                    if ExtensionHost.isMade(w, from: owner), page == nil || page == request.url {
                        // WebKit loads any of the extension's pages here, for a website it frames too.
                        // One not shared with whoever asks is Vane's own to load, which has no source.
                        let source = navigationAction.sourceFrame as WKFrameInfo?
                        if page == nil, owner !== extensionPageContext || source?.isMainFrame == false
                            || source?.securityOrigin.host.isEmpty == false {
                            decisionHandler(.cancel)
                            return
                        }
                        extensionPageContext = owner    // a window the extension's own page opened, too
                    } else if let page, owner !== extensionPageContext || page != request.url {
                        decisionHandler(.cancel)
                        leaveAgreed = true   // the page let this navigation go already
                        navigate(to: page, ownedBy: owner)
                        return
                    }   // WebKit refuses the rest, and the tab says so.
                }
                if let context = extensionPageContext, !(request.url.map { ExtensionHost.ownsPage($0, context: context) } ?? false) {
                    decisionHandler(.cancel)
                    leaveExtensionPage(sending: request, from: (navigationAction.sourceFrame as WKFrameInfo?)?.securityOrigin.host)
                    return
                }
                if navigationAction.request.url != httpsOnlyContinuation?.target { httpsOnlyContinuation = nil }
                #if compiler(>=6.4)
                if #available(macOS 27.0, *) { expectNavigation(navigationAction.mainFrameNavigation) }
                #endif
                navigationState.restoringHistory = navigationAction.navigationType == .backForward
                // A sleeping tab's page comes back as Chrome's does: by a reload.
                extensionArrival = stillWaking ? .reload : navigationAction.navigationType
                allowCertificateNavigation(to: navigationAction.request.url, byUser: Popup.userInitiated(navigationAction),
                                           link: navigationAction.navigationType == .linkActivated
                                               && !Self.sameDocument(navigationAction, from: committedURL))
            }
            decisionHandler(.allow)
        case .upgrade(let to):
            let agreed = leaveAgreed   // still the navigation the user answered for
            decisionHandler(.cancel)
            leaveAgreed = agreed
            if let host { httpsUpgraded.insert(host); httpsUpgrading.insert(host) }
            // The page's own request — a form's method and body included — at the https url;
            // a body only when the posting frame is same-site (see `request(upgrading:)`).
            // Optional on purpose: WebKit can hand over no source frame despite the header.
            let source = (navigationAction.sourceFrame as WKFrameInfo?)?.securityOrigin.host
            // Upgrades are main-frame only, so an extension's tab always leaves its web view here.
            let destination = leaveExtensionPage(for: to) ? web : w
            guard let request = HTTPSOnly.request(upgrading: navigationAction.request, to: to,
                                                  from: source) else {
                if let from = navigationAction.request.url {
                    show(HTTPSOnly.refuseUnsendable(from, profileID: profileID), in: destination)
                }
                return
            }
            let downloads = autoDownloads   // the page's own navigation, re-issued
            expectNavigation(destination.load(request))  // a shorter leash than the 60s default
            autoDownloads = downloads
        case .block(let at):
            decisionHandler(.cancel)
            leaveAgreed = true
            let view = leaveExtensionPage(for: at) ? web : w
            let sentinel = HTTPSOnly.sentinel(for: at)!
            navigationState.simulated = view.loadSimulatedRequest(URLRequest(url: at),
                                   responseHTML: HTTPSOnly.interstitial(for: at, sentinel: sentinel, in: view))
            httpsOnlyContinuation = (at, sentinel)
            expectNavigation(navigationState.simulated)
        }
    }

    /// Without this nothing is ever routed to a download. WebKit only calls
    /// navigationResponse:didBecome: for a response the app answered `.download` to, so a
    /// Content-Disposition: attachment link simply navigated and rendered nothing.
    package func webView(_ w: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        guard w === existingWeb, !tornDown, !suspended else { decisionHandler(.cancel); return }
        var responseNavigation = navigationState.active
        #if compiler(>=6.4)
        if #available(macOS 27.0, *), navigationResponse.isForMainFrame,
           let navigation = navigationResponse.mainFrameNavigation {
            guard ownsNavigation(navigation, in: w) else { decisionHandler(.cancel); return }
            responseNavigation = navigation
        }
        #endif
        if navigationResponse.isForMainFrame { navigationState.receivedResponse = true }
        let http = navigationResponse.response as? HTTPURLResponse
        if navigationResponse.isForMainFrame { TabShareHooks.mainResponse(self, http) }
        // Private browsing leaves no trace, HSTS included. The exception scan runs only
        // when the stored entry would change (see `noteHSTS`).
        if !isPrivate, let http, let url = http.url, let host = url.host() {
            CertificateTrust.noteHSTS(http, profileID: profileID,
                                      servedWithException: CertificateTrust.servedWithException(host: host, port: url.port ?? 443, in: self))
        }
        let disposition = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        // The server asked for a save, or WebKit has no way to display it.
        let save = disposition.hasPrefix("attachment") || !navigationResponse.canShowMIMEType
        // A response that becomes a download skips navigation policy (subframes, and
        // redirects before the download delegate attaches). Refuse cleartext HTTPS-Only
        // would upgrade.
        // A local file WebKit can't show is never copied into Downloads: a local page could
        // otherwise hand Vane any file it can read (a database, an archive) by name.
        if save, navigationResponse.response.url?.isFileURL == true { decisionHandler(.cancel); return }
        if save, let url = navigationResponse.response.url, HTTPSOnly.blocksDownload(url, profileID: profileID) {
            decisionHandler(.cancel)
            let name = navigationResponse.response.suggestedFilename
            AutoDownloads.gate(self, web: w) { [weak self, weak w] allowed in
                if allowed, let self { Downloads.manager(for: profileID).block(url, named: name, from: w) }
            }
            return
        }
        if navigationResponse.isForMainFrame, !save {
            navigationState.receiveDocumentResponse(navigationResponse.response, navigation: responseNavigation)
        }
        guard save else { decisionHandler(.allow); return }
        AutoDownloads.gate(self, web: w, decision: navigationResponse) { [weak self, weak w] allowed in
            decisionHandler(allowed ? .download : .cancel)
            // A pop-up opened only for the file has nothing to show without it, either.
            if !allowed, let self, let w, navigationResponse.isForMainFrame { dismissDownloadTabIfBlank(w) }
        }
    }

    package func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        guard w === existingWeb, !tornDown, !suspended else { Task { _ = await download.cancel() }; return }
        TidyHooks.rememberDownload(download, w.title)   // the page title only exists here
        DownloadAnswer.pass(from: navigationAction, to: download)
        Downloads.manager(for: profileID).attach(download, from: w)
        httpsUpgraded = []   // https answered, with a file
        if navigationAction.targetFrame?.isMainFrame == true { dismissDownloadTab(w, after: download) }
    }

    package func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        guard w === existingWeb, !tornDown, !suspended else { Task { _ = await download.cancel() }; return }
        TidyHooks.rememberDownload(download, w.title)   // the page title only exists here
        DownloadAnswer.pass(from: navigationResponse, to: download)
        Downloads.manager(for: profileID).attach(download, from: w)
        httpsUpgraded = []
        if navigationResponse.isForMainFrame { TabShareHooks.responseAbandoned(self); dismissDownloadTab(w, after: download) }
    }

    /// WebKit delivers native context-menu downloads through this delegate selector
    /// because choosing Download Image does not start a navigation.
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreateDownload(_ w: WKWebView, download: WKDownload) {
        guard w === existingWeb, !tornDown, !suspended,
              let url = download.originalRequest?.url, !url.isFileURL else {   // never copy a local file out
            download.cancel { _ in }
            return
        }
        // WebKit shows an https page's `http:` picture over https, but downloads it as it is written.
        guard !HTTPSOnly.blocksDownload(url, profileID: profileID) else {
            download.cancel { _ in }
            downloadSecurely(url, from: w)
            return
        }
        TidyHooks.rememberDownload(download, w.title)
        Downloads.manager(for: profileID).attach(download, from: w)
    }

    /// A cleartext download HTTPS-Only stands in the way of, fetched over https instead.
    private func downloadSecurely(_ url: URL, from w: WKWebView) {
        w.startDownload(using: HTTPSOnly.downloadRequest(url, profileID: profileID)) { [weak self, weak w] download in
            guard let self, let w, w === self.existingWeb, !self.tornDown, !self.suspended else {
                download.cancel { _ in }; return
            }
            TidyHooks.rememberDownload(download, w.title)
            Downloads.manager(for: self.profileID).attach(download, from: w)
        }
    }

    /// The save button of WebKit's PDF viewer, which hands over the document and does nothing else.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func savePDF(_ w: WKWebView, data: Data, suggestedFilename: String, mimeType: String, originatingURL: URL?) {
        guard w === existingWeb, !tornDown, !suspended else { return }
        DownloadsHooks.savePDF(Downloads.manager(for: profileID), data, suggestedFilename, originatingURL, w)
    }

    /// Not while the download waits for its answer: the question may be on this pop-up's window.
    private func dismissDownloadTab(_ w: WKWebView, after download: WKDownload) {
        DownloadAnswer.wait(download) { [weak self, weak w] _ in
            if let self, let w { dismissDownloadTabIfBlank(w) }
        }
    }

    /// A new tab whose first navigation became a download has no document to keep.
    /// The URL can already name the provisional download, so use committed history
    /// rather than `url` or `hasEverLoaded` (which is set at provisional start).
    private func dismissDownloadTabIfBlank(_ w: WKWebView) {
        Peek.dismissIfBlank(self)
        guard w === existingWeb, !stays else { return }
        let item = w.backForwardList.currentItem
        let history = w.backForwardList.backList + w.backForwardList.forwardList + [item].compactMap { $0 }
        guard history.allSatisfy({ $0.url.absoluteString == "about:blank" }) else { return }
        let generation = navigationState.policyGeneration
        Task { @MainActor [weak self, weak w] in
            guard let self, let w else { return }
            // window.open('about:blank') can commit an empty history item first.
            // Preserve a document written there by its opener, even without a URL.
            let empty = try? await w.evaluateJavaScript("!document.body || !document.body.hasChildNodes()", contentWorld: .vane) as? Bool
            guard empty == true, w === self.existingWeb, !self.tornDown, !self.suspended,
                  !self.stays, self.navigationState.policyGeneration == generation,
                  w.backForwardList.currentItem === item else { return }
            // The owner's close callback defers teardown until WebKit's delegate returns
            // and omits the empty tab from Reopen Closed Tab, just like script close.
            self.openedByScript = true
            self.onClose?()
        }
    }

    /// Asked each time: another tab, window or Manage Bookmarks may have changed it.
    package var bookmarked: Bool { currentURL.map(history.isBookmarked) == true }
    package func toggleBookmark() {
        // The page on screen: WebKit's url already names a link still loading.
        guard let url = currentURL, url.scheme?.hasPrefix("http") == true else { return }
        history.toggleBookmark(url, title: title.isEmpty ? url.absoluteString : title)
    }

    /// ⌘F. WebKit owns the search itself, including wrapping and highlight.
    func find(_ text: String, forward: Bool = true) async -> Bool {
        guard !text.isEmpty else { return true }
        let cfg = WKFindConfiguration()
        cfg.backwards = !forward
        cfg.wraps = true
        return (try? await web.find(text, configuration: cfg))?.matchFound ?? false
    }

    package func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        // A queued message from a released document must not recreate its page or media state.
        guard !tornDown, let currentWeb = existingWeb, m.webView === currentWeb else { return }
        if m.name == ChromeWebStorePage.messageName { ExtensionHooks.storeInstallMessage(m, self); return }
        if m.name == SiteBoostScripts.messageName { ReaderHooks.boostMessage(m, self); return }
        if m.name == UserInput.messageName {
            userInputAt = .now
            (currentWeb as? LinkContextWebView)?.steps.input()
            return
        }
        if DevicesHooks.gesture(m, self) { return }
        if m.name == LinkContextWebView.messageName {
            guard let linkView = existingWeb as? LinkContextWebView else { return }
            linkView.receiveContextLink(m.body, sourceURL: m.frameInfo.request.url)
            return
        }
        if m.name == TabAudio.messageName { TabAudio.handle(m.body, for: self); return }
        if m.name == LiveFavicon.messageName { LiveFavicon.receive(m, tab: self); return }
        if m.name == MeetCall.messageName { MeetCall.receive(m, tab: self); return }
        if m.name == MediaTray.messageName {
            MediaState.shared.handle(m.body, for: self, from: m.frameInfo)
            return
        }
        // Both scripts are main-frame only, so a message from any other frame is an
        // embedded page speaking for the tab.
        if m.name == StatusBar.messageName || m.name == Previews.messageName,
           !m.frameInfo.isMainFrame { return }
        if m.name == StatusBar.messageName { hoveredLink = StatusBar.hover(from: m.body); Predictive.linkHovered(in: self); return }
        if m.name == Reader.messageName { Reader.forget(tab: self); return }
        if m.name == PageFocus.messageName {
            editableFrames = PageFocus.frames(m.body, in: editableFrames)
            return
        }
        if m.name == Previews.messageName {
            guard let body = m.body as? [String: Any] else { return }
            if body["gone"] as? Bool == true { Previews.shared.cancel(from: self); return }
            guard let raw = body["url"] as? String, let url = URL(page: raw) else { return }
            let rect = Previews.rect(from: body, pageZoom: m.webView?.pageZoom ?? 1) ?? .zero
            Previews.shared.request(url, from: self, rect: rect, shift: body["shift"] as? Bool == true)
            return
        }
        if m.name == PictureInPicture.messageName {
            // Not a mode: the frame this page's video is in, so the toggle can be aimed at it.
            if m.body as? String == "has-video" {
                // A later ad/player announcement must not steal the video already detached
                // or collapsed into the tray. Its actual frame was fixed on PiP entry.
                if !pictureInPicture && !PiPMinimizeControls.isReturningToTab(self),
                   !MediaState.shared.minimized.contains(id) { pipFrame = m.frameInfo }
                return
            }
            // Nor this: the PiP window's ⤢, which wants the tab as well as the video back.
            if m.body as? String == "return" {
                if PictureInPicture.returnFollowsAClick() {
                    PictureInPicture.returnToTab(self)
                }
                return
            }
            if let active = PictureInPicture.state(from: m.body) {
                pictureInPicture = active
                if active {
                    pipFrame = m.frameInfo
                    PictureInPicture.watchPanelClicks()
                    MediaState.shared.restored(id, source: (m.body as? [String: Any])?["source"] as? String)
                    PiPMinimizeControls.install(for: self)
                }
                else { PiPMinimizeControls.returnedInline(self); MediaState.shared.leftPiP(id) }
            }
            return
        }
        guard let body = m.body as? [String: Any] else { return }
        // Authenticated by WebKit's frame info alone: what the script says about where it
        // runs is never consulted for which origin a credential belongs to.
        guard m.name == "vanepw", m.webView === existingWeb, !isPrivate,
              let credential = passwordCredential(of: m.frameInfo, copy: body["frame"] as? String) else { return }
        let subframe = credential.frame
        // Only the main frame's copy places frames; only a frame's own copy reports its login.
        if let nonce = body["frameRect"] as? String {
            guard subframe == nil, Tab.isPasswordFrameToken(nonce), let x = body["x"] as? Double, let y = body["y"] as? Double,
                  let sx = body["sx"] as? Double, let sy = body["sy"] as? Double,
                  x.isFinite, y.isFinite, sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return }
            receivePasswordFramePlacement(nonce, ["x": x, "y": y, "sx": sx, "sy": sy, "hidden": body["hidden"] as? Double ?? 0])
            return
        }
        if let rejected = body["rejectedAttempt"] as? String {
            if lastPasswordAttempt == rejected {
                passwordSaveReadTask?.cancel()
                passwordSaveReadRequest = UUID()
                passwordSubmission = nil
            }
            if pendingSave?.attempt == rejected { pendingSave = nil; passwordSaveProblem = nil }
            return
        }
        if body["generate"] as? Bool == true {
            guard subframe == nil, let origin = secureOrigin, let target = body["target"] as? String,
                  PasswordChooser.opens(.focus, sinceFill: Date.now.timeIntervalSince(lastFilledAt)),
                  let x = body["x"] as? Double, let y = body["y"] as? Double,
                  let width = body["w"] as? Double else { return }
            let z = web.pageZoom
            let anchor = CGRect(x: x * z, y: y * z, width: width * z, height: 0)
            guard PasswordChooser.place(anchor: anchor, in: web.bounds.size, height: 280) != nil else { return }
            passwordChoice = nil
            passwordGenerationProblem = nil
            let max = (body["max"] as? NSNumber)?.intValue ?? -1
            passwordGeneration = PasswordGeneration(origin: origin, target: target, anchor: anchor,
                                                    maxLength: max >= 0 ? max : nil)
            return
        }
        if let account = body["usernameStep"] as? String, !account.isEmpty,
           body["mainDocument"] as? Bool == true, subframe == nil, let origin = secureOrigin {
            let target = body["target"] as? String, guess = body["guess"] as? Bool == true
            #if DEBUG
            if let boundary = usernameStepBoundary {
                let scope = UsernameStepScope(tab: self, web: currentWeb), request = UUID()
                var pending = true
                boundary(UsernameStepEvent(scope: scope, request: request, phase: .received)) { [weak self, weak currentWeb] in
                    guard pending else { return }
                    pending = false
                    guard let self, let currentWeb, !self.tornDown, !self.suspended, !self.isPrivate,
                          self.existingWeb === currentWeb, self.secureOrigin == origin,
                          UsernameStepScope(tab: self, web: currentWeb) == scope else {
                        boundary(UsernameStepEvent(scope: scope, request: request, phase: .discarded), nil)
                        return
                    }
                    let allowed = self.acceptUsernameStep(account: account, target: target, origin: origin, guess: guess)
                    boundary(UsernameStepEvent(scope: scope, request: request,
                        phase: .processed(continuationAllowed: allowed)), nil)
                }
                return
            }
            #endif
            acceptUsernameStep(account: account, target: target, origin: origin, guess: guess)
            return
        }
        // A form appearing is not consent: nothing fills until the user picks a login from
        // the chooser or the menu. The one exception is the same sign-in carrying on — the
        // password page after the username page where that account was picked.
        if body["ready"] as? Bool == true {
            // The page a sign-in led to asks for the password again: the site refused the one sent.
            // Not where its field goes by another name that is no password's: a masked code.
            let field = body["field"] as? String ?? ""
            let again = body["named"] as? Bool == true || field.isEmpty || field == sentPasswordField
            if again, subframe == nil, !provisional, body["mainDocument"] as? Bool == true,
               (body["target"] as? String)?.contains(":password:") == true, let offer = pendingSave, offer.update,
               offer.signedInFrom != nil, offer.signedInFrom == previousDocument, offer.origin == secureOrigin {
                pendingSave?.refused = true
            }
            guard subframe == nil, let target = body["target"] as? String,
                  body["mainDocument"] as? Bool == true, body["passwordOnly"] as? Bool == true,
                  let step = passwordStep, !step.awaitingNavigation, step.continuationAllowed,
                  step.origin == secureOrigin, step.expires > .now else { return }
            let hint = body["accountHint"] as? String ?? ""
            guard hint.isEmpty || hint.caseInsensitiveCompare(step.account) == .orderedSame else { return }
            if let claim = passwordContinuationFill, claim.id == step.id,
               claim.document == readingDocumentGeneration {
                passwordContinuationFill?.pendingTarget = target
                return
            }
            fillPassword(automatic: true, target: target, accountHint: step.account,
                         continuation: PasswordContinuation(id: step.id, expires: step.expires))
            return
        }
        // The page saying the list is no longer wanted: a blur, a click elsewhere, a scroll,
        // or a history move inside a single-page app.
        if let why = body["dismiss"] as? String {
            // A frame closes only its own list; a sibling cannot close another's, nor end
            // a fill another frame or the page is waiting on.
            // Its list may still be on the way: that one is no longer wanted either.
            if let subframe { passwordFrameWaiters = passwordFrameWaiters.filter { !$0.value.frame.same(subframe) } }
            if let subframe, !passwordFrameMayInterrupt(subframe) { return }
            // The main frame's scroll after it placed a frame is for that frame's list.
            if body["frameScroll"] as? Bool == true, passwordFrame(for: passwordChoice?.target) == nil { return }
            closeChooser(ChooserEvent(page: why))
            return
        }
        // A login field was focused: the list opens for any saved login, and choosing a row
        // is what fills. Names only: nothing is decrypted to answer "is there a choice here".
        if body["focus"] as? Bool == true {
            // The prompt handing key back is this fill's own echo, not a new request, and
            // reading names for it would cancel the fill it belongs to.
            // Without a target there is no field to hold the fill to. A focus reported
            // while the keyboard is somewhere else is the page's doing, not the user's.
            guard !(passwordPromptTookKey && passwordAuthenticatingFill == passwordReadRequest), pageHoldsKeyboard,
                  let target = body["target"] as? String else { return }
            let origin = credential.origin
            if let pending = passwordPendingExplicitFill, pending.request == passwordReadRequest,
               pending.target == target { return }
            let host = origin.host
            let anchor = body.compactMapValues { $0 as? Double }
            let hint = body["accountHint"] as? String
            if let subframe {
                // A focus in one frame must not cancel a fill another asked for, which may be
                // waiting on Touch ID; its own re-focus is a new request like the page's.
                guard !passwordFillInFlight || passwordReadFrame.map(subframe.same) == true else { return }
                // Its anchor is in the frame's own viewport; the main frame says where that is.
                rememberPasswordFrame(target, subframe)
                placePasswordFrame(subframe) { [weak self] placement in
                    // A frame the page hides or covers is not filled, now or by a later command.
                    if (placement["hidden"] ?? 0) != 0 {
                        if self?.passwordFrames[target]?.info === subframe.info { self?.passwordFrames[target] = nil }
                        return
                    }
                    guard let self, self.passwordFrames[target]?.info === subframe.info,
                          !self.passwordFillInFlight || self.passwordReadFrame.map(subframe.same) == true,
                          let x = anchor["x"], let y = anchor["y"], let w = anchor["w"],
                          let px = placement["x"], let py = placement["y"],
                          let sx = placement["sx"], let sy = placement["sy"] else { return }
                    let placed = ["x": px + x * sx, "y": py + y * sy, "w": w * sx]
                    self.readPasswordLogins(origin: origin, announcing: true, frame: subframe) { [weak self] hits in
                        guard !hits.isEmpty else { return }
                        self?.openChooser(host: host, accounts: hits.map(\.account), at: placed,
                                          target: target, accountHint: hint, focused: true, frame: subframe)
                    }
                }
                return
            }
            readPasswordLogins(origin: origin, announcing: true) { [weak self] hits in
                guard !hits.isEmpty else { return }
                self?.openChooser(host: host, accounts: hits.map(\.account), at: anchor,
                                  target: target, accountHint: hint, focused: true)
            }
            return
        }
        // A press is held, and null takes it back: another try, or another button.
        let pressed = body["pressed"] as? [String: Any], login = pressed ?? body
        if pressed == nil, body["pressed"] != nil {
            if let held = pressedLogin, held.request == followedSubmission?.request { followedSubmission = nil }
            pressedLogin = nil
            return
        }
        guard let password = login["password"] as? String, !password.isEmpty else { return }
        let host = credential.origin.host
        // A private window is a window that leaves nothing behind, and an offer the user
        // says yes to on autopilot leaves the most personal thing there is.
        guard !isPrivate, !Passwords.isNeverSaved(host: host, profileID: profileID) else { return }
        var account = (login["account"] as? String) ?? ""
        var step = "", guessed = login["guess"] as? Bool == true && !account.isEmpty
        // The one text field of a sign-in form: the name, unless the page before asked for that.
        let lone = login["lone"] as? Bool == true
        if account.isEmpty || guessed || lone, subframe == nil, body["mainDocument"] as? Bool == true, let sent = passwordStep,
           sent.origin == secureOrigin, sent.expires > .now {
            // Still awaiting its navigation, it came from the document on screen: the step before
            // this one on a single-page site, or an address sent for something else.
            if !sent.awaitingNavigation, !sent.guess { account = sent.account; guessed = false }
            // Both guesses: the only field of its page is the better one, unless this one holds an
            // address, which may be another person's than the one that page was sent.
            else if account.isEmpty || !lone && !sent.awaitingNavigation && !account.contains("@") { step = sent.account; account = ""; guessed = false }
        }
        // A field that only looks like the name, such as a phone number: a saved login with this
        // password is what the form is about, whatever else it holds.
        if guessed { step = account; account = "" }
        // A masked field that nothing calls a password, on a page after a sign-in, is its code,
        // unless it goes by the name the password's had or the form sets a new one.
        let field = login["field"] as? String ?? ""
        let code = login["signIn"] as? Bool == true && login["named"] as? Bool != true && (field.isEmpty || field != sentPasswordField)
            && (pendingSave?.origin == credential.origin || pressedLogin == nil && followedSubmission?.origin == credential.origin)
        guard !code else { return }
        if pressed != nil {
            // A second click while the first one's navigation runs changes nothing.
            guard subframe == nil, body["mainDocument"] as? Bool == true, Passwords.offersSaving(profileID: profileID),
                  !(pressedLogin?.password == password && followedSubmission?.bound == true) else { return }
            let follow = FollowedSubmission(request: UUID(), origin: credential.origin)
            followedSubmission = follow
            sentPasswordField = field
            pressedLogin = PressedLogin(request: follow.request, origin: credential.origin, at: .now, account: account, password: password,
                                        current: login["current"] as? String, step: step, signIn: login["signIn"] as? Bool == true)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                if self?.pressedLogin?.request == follow.request { self?.pressedLogin = nil }
            }
            return
        }
        sentPasswordField = field
        // Already stored and unchanged — nothing to ask about. Only the account being
        // submitted is decrypted (without a name, this site's logins), and only to answer that.
        offerSubmittedPassword(origin: credential.origin, account: account, password: password,
                               attempt: body["attempt"] as? String, page: subframe?.page,
                               replacing: body["current"] as? String, step: step, signIn: body["signIn"] as? Bool == true)
    }

    @discardableResult
    private func acceptUsernameStep(account: String, target: String?, origin: PasswordOrigin, guess: Bool) -> Bool {
        let selected = chosenAccount.flatMap { chosen in
            chosen.origin == origin && chosen.account.caseInsensitiveCompare(account) == .orderedSame
                && chosen.document == readingDocumentGeneration
                && chosen.target == target && chosen.expires > .now ? chosen : nil
        }
        // Typed usernames still carry into save prompts. Only a choice in this exact
        // main-document username target authorizes the next page to read a secret: the
        // login that was chosen, in its own spelling, whatever the page made of it.
        let allowed = selected != nil
        passwordContinuationFill = nil
        passwordStep = (UUID(), origin, selected?.account ?? account,
                        selected?.expires ?? .now.addingTimeInterval(120), true, allowed, guess)
        return allowed
    }

    /// Submission authorization belongs to this account/origin, rather than the document
    /// that a successful form normally replaces before a slow Keychain query returns.
    /// `page` is the top-level origin when the login was in a cross-origin frame: the offer
    /// is still for `origin`, the frame's own site, and lasts while the tab stays on `page`.
    /// `current` is the old password a change was sent with, and `step` the account a form
    /// without a name may belong to when neither password names a saved one. `signIn`: the form
    /// asked for a password, rather than for a new one.
    func offerSubmittedPassword(origin: PasswordOrigin, account: String, password: String, attempt: String?,
                                page: PasswordOrigin? = nil, replacing current: String? = nil, step: String = "",
                                signIn: Bool = false) {
        let pageOrigin = page ?? origin
        guard !isPrivate, Passwords.offersSaving(profileID: profileID),
              !password.isEmpty, secureOrigin == pageOrigin,
              !Passwords.isNeverSaved(host: origin.host, profileID: profileID) else { return }
        let host = origin.host
        if let attempt, lastPasswordAttempt == attempt { return }
        lastPasswordAttempt = attempt
        // After a wrong password, many sites ask for the password alone: the same account.
        let step = step.isEmpty && pendingSave?.origin == origin ? pendingSave?.account ?? "" : step
        passwordSaveReadTask?.cancel()
        let request = UUID()
        let page = web, profile = profileID, reader = passwordReader, document = committedDocument
        passwordSaveReadRequest = request
        passwordSubmission = (request, pageOrigin, .now.addingTimeInterval(300))
        // Held since its button was pressed, its navigation may be on the way or there already.
        let own = pressedLogin.flatMap {
            $0.origin == origin && $0.password == password && $0.request == followedSubmission?.request ? followedSubmission : nil
        }
        pressedLogin = nil
        followedSubmission = own?.following(request)
            ?? (pageOrigin == origin ? FollowedSubmission(request: request, origin: origin) : nil)
        passwordSaveReadTask = Task { [weak self, weak page] in
            let outcome: Result<(String, String?, Passwords.Revision?), Error>
            do { outcome = .success(try await reader.submitted(origin: origin, account: account, step: step,
                                                               password: password, current: current, profileID: profile)) }
            catch { outcome = .failure(error) }
            // The page the offer lives on: where it was submitted, or where its own
            // navigation has since gone, which may still be loading.
            let following = self?.followedSubmission?.request == request
            guard let self, let page, !Task.isCancelled, !self.tornDown, !self.suspended,
                  !self.isPrivate, self.profileID == profile, self.existingWeb === page,
                  Passwords.offersSaving(profileID: profile),
                  let pageOrigin = self.passwordSubmission?.origin,
                  self.secureOrigin == pageOrigin || (following && self.secureOrigin != nil),
                  self.passwordSaveReadRequest == request,
                  self.passwordSubmission?.request == request,
                  self.passwordSubmission.map({ $0.expires > .now }) == true,
                  !Passwords.isNeverSaved(host: host, profileID: profile) else { return }
            self.passwordSubmission = nil
            switch outcome {
            case .success(let (account, stored, revision)):
                guard stored != password else {
                    // The saved one after all: an offer to replace it, from a mistyped try just
                    // before, would now overwrite a password that works, and one for a mistyped
                    // name would save it under a name that does not.
                    if let old = self.pendingSave, old.host == host, old.port == origin.port,
                       old.account == account || old.password == password {
                        self.pendingSave = nil; self.passwordSaveProblem = nil
                    }
                    return
                }
                self.passwordSaveProblem = nil
                self.pendingSave = PendingSave(attempt: attempt, revision: revision, port: origin.port,
                    host: host, account: account, password: password, update: stored != nil,
                    page: pageOrigin == origin ? nil : pageOrigin)
                if signIn { self.pendingSave?.signedInFrom = document }
            case .failure(let error):
                self.passwordSaveProblem = error.localizedDescription
                self.pendingSave = PendingSave(attempt: attempt, port: origin.port, host: host,
                    account: account.isEmpty ? step : account, password: password,
                    page: pageOrigin == origin ? nil : pageOrigin)
            }
            if following { self.followedSubmission?.offer = self.pendingSave?.id }
        }
    }

    /// A sign-in with no form to send (accounts.example.com's own script, say) that went straight on
    /// to another site: the page it was typed on could not say so any more. Still offered for that
    /// one, on the page it led to.
    private func offerPressedLogin() {
        defer { pressedLogin = nil }
        // Going back is no sign-in.
        guard let login = pressedLogin, login.request == followedSubmission?.request, login.at.timeIntervalSinceNow > -30,
              !navigationState.restoringHistory,
              let here = secureOrigin, here != login.origin else { return }
        offerSubmittedPassword(origin: login.origin, account: login.account, password: login.password, attempt: nil,
                               page: here, replacing: login.current, step: login.step, signIn: login.signIn)
    }

    /// The submission's own navigation moved to `url`: it and its offer move
    /// with it. A page that is not HTTPS ends the following, and the ordinary check applies.
    private func followSubmission(to url: URL?) {
        guard let follow = followedSubmission, let landed = url.flatMap(PasswordOrigin.init(url:)),
              landed.scheme == "https" else {
            followedSubmission = nil; validatePasswordSubmissionNavigation(to: url); return
        }
        if passwordSubmission?.request == follow.request { passwordSubmission?.origin = landed }
        if let offer = pendingSave, offer.id == follow.offer {
            pendingSave?.page = landed == offer.origin ? nil : landed
        }
    }

    private func validatePasswordSubmissionNavigation(to url: URL?) {
        guard let submission = passwordSubmission,
              url.flatMap(PasswordOrigin.init(url:)) != submission.origin else { return }
        passwordSubmission = nil
        passwordSaveReadTask?.cancel()
        passwordSaveReadRequest = UUID()
    }

    func confirmSave(origin reviewedOrigin: PasswordOrigin? = nil, account reviewedAccount: String? = nil,
                     password reviewedPassword: String? = nil) {
        guard Passwords.offersSaving(profileID: profileID) else { cancelPasswordSaveOffer(); return }
        guard !isPrivate, let p = pendingSave else { return }
        let origin = reviewedOrigin ?? p.origin, account = reviewedAccount ?? p.account
        let password = reviewedPassword ?? p.password
        guard origin.scheme == "https", !password.isEmpty else { return }
        guard origin == p.origin else {
            passwordSaveProblem = Passwords.SaveOriginChanged().localizedDescription
            axAnnounce(passwordSaveProblem ?? "")
            return
        }
        do {
            applyPasswordSave(try Passwords.reviewedSave(p, origin: origin, account: account,
                password: password, profileID: profileID), offer: p)
        } catch {
            passwordSaveProblem = error.localizedDescription
            axAnnounce(passwordSaveProblem ?? "")
        }
    }

    /// The UI path; the synchronous counterpart remains for offline checks and fixtures.
    func confirmSaveAsync(origin reviewedOrigin: PasswordOrigin? = nil, account reviewedAccount: String? = nil,
                          password reviewedPassword: String? = nil) {
        guard Passwords.offersSaving(profileID: profileID) else { cancelPasswordSaveOffer(); return }
        guard !isPrivate, let offer = pendingSave, passwordCommitOffer != offer.id else { return }
        let origin = reviewedOrigin ?? offer.origin, account = reviewedAccount ?? offer.account
        let password = reviewedPassword ?? offer.password
        guard origin == offer.origin else {
            passwordSaveProblem = Passwords.SaveOriginChanged().localizedDescription
            axAnnounce(passwordSaveProblem ?? "")
            return
        }
        guard origin.scheme == "https", !password.isEmpty,
              let operation = Passwords.beginUIOperation() else { return }
        let profile = profileID, reader = passwordReader
        passwordSaveReadTask?.cancel()
        passwordSaveReadRequest = UUID()
        passwordCommitOffer = offer.id
        passwordSaveReadTask = Task { [weak self] in
            defer {
                operation.finish()
                if self?.passwordCommitOffer == offer.id { self?.passwordCommitOffer = nil }
            }
            do {
                let decision = try await reader.save(offer, origin: origin, account: account,
                    password: password, profileID: profile)
                guard let self, !Task.isCancelled, !self.tornDown, !self.isPrivate,
                      self.profileID == profile, self.pendingSave?.id == offer.id else { return }
                self.applyPasswordSave(decision, offer: offer)
            } catch {
                guard let self, !Task.isCancelled, !self.tornDown,
                      self.profileID == profile, self.pendingSave?.id == offer.id else { return }
                self.passwordSaveProblem = error.localizedDescription
                axAnnounce(error.localizedDescription)
            }
        }
    }

    func cancelPasswordSaveOffer() {
        passwordSaveReadTask?.cancel()
        passwordSaveReadRequest = UUID()
        passwordSubmission = nil
        pendingSave = nil
        passwordSaveProblem = nil
        lastPasswordAttempt = nil
    }

    private func applyPasswordSave(_ decision: Passwords.SaveDecision, offer: PendingSave) {
        guard Passwords.offersSaving(profileID: profileID) else { cancelPasswordSaveOffer(); return }
        switch decision {
        case .review(var updated):
            updated.page = offer.page
            pendingSave = updated
            passwordSaveProblem = updated.update
                ? "A saved login exists or changed since this offer. Review it before choosing Update."
                : "The saved login was deleted since this offer. Choose Save to keep this password."
            axAnnounce(passwordSaveProblem ?? "")
        case .saved:
            passwordSaveProblem = nil
            axAnnounce(offer.update ? "Password updated." : "Password saved.")
            pendingSave = nil
        }
    }

    /// "Never for this site". Saying no once is a decision about this password; saying never
    /// is a decision about the site, so it is the only one of the two that is remembered.
    func neverSaveHere() {
        guard !isPrivate, let p = pendingSave else { return }
        Passwords.neverSave(host: p.host, profileID: profileID)
        axAnnounce("Vane will not offer to save passwords for \(p.host).")
        pendingSave = nil
    }

    /// ↑↓ in the account list. Wraps, the way every menu-shaped popup on the Mac does.
    func moveChoice(_ delta: Int) {
        guard let choice = passwordChoice else { return }
        passwordChoice?.selected = PasswordChooser.step(choice.selected, by: delta,
                                                        of: choice.accounts.count)
        passwordChoice?.walked = true
    }

    /// Return in the account list.
    func fillSelected() {
        guard let choice = passwordChoice,
              choice.accounts.indices.contains(choice.selected) else { return }
        fillChosen(host: choice.host, account: choice.accounts[choice.selected], port: choice.port, target: choice.target)
    }

    package func reload() {
        guard easelSession == nil, vanePage == nil else { return }
        // Waking a sleeping tab loads its page again, and keeps its Back list and scroll.
        if suspended, !needsRecovery { resume(); return }
        httpsUpgraded = []   // Reload asks for https again, even right after it was refused
        // Stopped or failed while waking: WebKit has no page to reload, and no Back list yet.
        if stillWaking { revive(); return }
        // WebKit has nothing to reload in a view that never showed a page.
        if needsRecovery || committedURL == nil, let url = currentURL { navigate(to: url) }
        else { expectNavigation(existingWeb?.reload()) }
    }
    package func hardReload() {
        if needsRecovery || suspended || committedURL == nil { reload() }
        else if easelSession == nil, vanePage == nil { expectNavigation(existingWeb?.reloadFromOrigin()) }
    }
    func stop() {
        if let lookup = instantLookup {
            lookup.cancel()
            instantLookup = nil
            // Only the lookup was loading: the page under it, if any, finished long ago.
            if existingWeb?.isLoading != true { loading = false; return }
        }
        // Loading but no longer provisional: the page committed and is on screen.
        let committedUnfinished = loading && !provisional
        if !navigationState.finished { stoppedLoad = navigationState.active }
        navigationState.invalidate(preservingDocument: true)
        readingDocumentGeneration = UUID()
        passwordContinuationFill = nil
        certificateDestinationURL = nil
        certificateNavigation = nil
        CertificateTrust.navigationStarted(in: self)
        existingWeb?.stopLoading()
        loading = false
        httpsUpgraded = []
        continuedWithoutWorker = false
        if let w = existingWeb {
            if committedUnfinished { recordStoppedVisit(in: w) }
            reconcileIdleDocument(in: w)
        }
    }

    /// ⌥⌘U. The work is VaneTools' (`ToolsHooks.viewSource`): a menu action, never per frame.
    package func viewSource(into store: TabStore) {
        ToolsHooks.viewSource(self, store)
    }

    package func back()    { expectNavigation(existingWeb?.goBack()) }
    package func forward() { expectNavigation(existingWeb?.goForward()) }

    /// `target="_blank"` and `window.open` — a tab beside this one, or a temporary window for a
    /// popup that asked to be one. See Popups.swift for which, and why.
    ///
    /// The web view handed back is built from `cfg`, WebKit's own configuration for this
    /// popup, and it is handed back *unloaded*: WebKit navigates it itself. Vane used to
    /// open a plain tab on `action.request.url` and return nil, which is three bugs in one
    /// line — no `window.opener` for the popup to postMessage a credential back over, a
    /// blank page for any popup opened empty and written into afterwards, and a
    /// `window.close()` that did nothing.
    package func webView(_ w: WKWebView, createWebViewWith cfg: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard w === existingWeb, !tornDown, !suspended,
              !AppLifecycle.shared.persistenceExitInProgress else { return nil }
        let chosen = (w as? LinkContextWebView)?.takeChosenPage() == true
        if let ask = DocumentPictureInPicture.ask(action.request.url) {
            return DocumentPictureInPicture.answer(ask, cfg, from: action.sourceFrame, gesture: hadInput(in: w) && Popup.userInitiated(action), opener: self)
        }
        if let url = action.request.url,
           !LinkInteraction.allows(url, from: action.sourceFrame.request.url) { return nil }
        // `window.open('zoommtg:…')`. Belt and braces around the same test in
        // `decidePolicyFor` — a popup opened with no url and navigated afterwards arrives
        // here first — and a new tab for a scheme no tab can load is worse than no tab.
        if let url = action.request.url, ExternalApps.isExternal(url.scheme) {
            let activated = Popup.readsGesture ? chosen || hadInput(in: w) && Popup.userInitiated(action) : nil
            ExternalApps.offer(url, from: action.sourceFrame, tab: self,
                               userInitiated: action.navigationType == .linkActivated || activated == true, activated: activated)
            return nil
        }
        // The popup blocker. A click (or a key) behind it always opens; otherwise the site's
        // Pop-ups answer decides, and Ask blocks it with a toast that can open it after all.
        // The toast's tab has no `window.opener`: WebKit's request ends with this return.
        let spot = popupSpot(windowFeatures, from: action.sourceFrame)
        // Counts only after input to this page. One that places its window waits for the displays
        // first, when WebKit has forgotten the click.
        var gesture = chosen || Popup.firstForInput(hadInput(in: w) && Popup.userInitiated(action) || spot != nil && hasRecentUserInput,
                                          input: AutoDownloads.lastInput, last: &popupInput)
        let realGesture = gesture
        if !gesture {
            guard scriptPopupAllowed(action.request.url, from: action.sourceFrame, in: w) else { return nil }
            gesture = true
        }
        // An extension tab's pop-up would be built from the extension's configuration and
        // never leave it, so past the blocker one to another site opens as an ordinary tab beside this one.
        if let context = extensionPageContext,
           let url = action.request.url, !ExtensionHost.ownsPage(url, context: context) {
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { onOpenBeside?(url, true) }
            return nil
        }
        // A site's Allow lets it open without a click, not take the keyboard: one that opens
        // while you type in the address bar or a sheet must not catch the rest of it.
        Popup.quiet = !realGesture
        Popup.linkClick = chosen || action.navigationType == .linkActivated
        let background = action.modifierFlags.contains(.command)
        Popup.spot = background ? nil : spot
        defer { Popup.quiet = false; Popup.linkClick = false; Popup.spot = nil }
        let popup = onPopup?(cfg, Popup.spot != nil ? .window
            : Popup.placement(features: windowFeatures, userInitiated: gesture, background: background), windowFeatures)
        // An opaque origin (a sandboxed frame, a blank tab) names no scheme: the page around it
        // does, or for a blank page its own opener.
        let scheme = action.sourceFrame.securityOrigin.protocol
        let page = currentURL.flatMap { $0.absoluteString == "about:blank" ? nil : $0.scheme }
        (popup as? LinkContextWebView)?.creatorScheme = scheme.isEmpty
            ? page ?? (w as? LinkContextWebView)?.creatorScheme : scheme
        return popup
    }

    /// The site's Pop-ups answer for a pop-up with no click behind it: true for Allow,
    /// false for Block, and false with the blocked toast for Ask.
    private func scriptPopupAllowed(_ url: URL?, from source: WKFrameInfo, in w: WKWebView) -> Bool {
        // The answer of the document that is running, not the one loading: `w.url` names
        // a provisional load's destination while the old page's script still runs, and
        // that page must not borrow the next site's Allow. A subframe has no top origin
        // of its own to offer, so it gets the committed history item, and either has
        // to agree with the tab's site or the popup is only ever offered back.
        let scope = source.isMainFrame
            ? SitePermissions.Scope(scheme: source.securityOrigin.protocol, host: source.securityOrigin.host,
                                    port: source.securityOrigin.port, profileID: profileID,
                                    privateTabID: isPrivate ? id : nil)
            : SitePermissions.Scope(url: w.backForwardList.currentItem?.url, profileID: profileID,
                                    privateTabID: isPrivate ? id : nil)
        let remembered = scope.flatMap { SitePermissions.effective(scope: $0, type: .popups) }
        // An outgoing document keeps its silent Block. Only Allow needs the live-site
        // match: refusing a popup cannot lend the provisional destination authority.
        let answer = remembered == false || scope == SitePermissions.scope(for: self)
            ? remembered : nil
        switch answer {
        case true?: return true
        case false?: noteBlockedPopup(url); return false
        case nil:
            noteBlockedPopup(url)
            let now = ContinuousClock.now
            if popupNoticeAt.map({ now - $0 >= .seconds(Prefs.toastSeconds) }) ?? true {
                popupNoticeAt = now
                onPopupBlocked?(url, scope)
            }
            return false
        }
    }

    /// An agent working here sees no toast: its next answer says it instead.
    private func noteBlockedPopup(_ url: URL?) {
        guard AgentControlActivity.shared.drives(id) else { return }
        AgentControlActivity.shared.note(id, "a pop-up was blocked" + (url.map { ": \($0.absoluteString)" } ?? ""))
    }

    /// `window.close()`, which a page may only call on a window a script opened — so this
    /// arrives for a popup and for nothing else. Arc dismisses it, and so does this: an
    /// OAuth popup that has handed its credential back and closed itself must not be left
    /// sitting in the sidebar for the user to tidy up.
    package func webViewDidClose(_ w: WKWebView) {
        guard w === existingWeb, !tornDown, !suspended else { return }
        guard closesAsked.isEmpty else { return }   // WebKit's answer to being asked, not the page's own close
        // A sign-in pop-up closes itself once it is done, often before the Keychain has said
        // whether the password is new. Its save offer goes to the page that opened it.
        guard passwordSubmission != nil || pendingSave != nil, let opener = extensionParent else { onClose?(); return }
        Task { [weak self] in
            for _ in 0..<40 where self?.passwordSubmission != nil { try? await Task.sleep(for: .milliseconds(25)) }
            guard let self, !tornDown else { return }
            opener.takeSaveOffer(from: self)
            onClose?()
        }
    }

    private func takeSaveOffer(from popup: Tab) {
        guard var offer = popup.pendingSave, pendingSave == nil, !tornDown, !suspended, !isPrivate,
              profileID == popup.profileID, let here = secureOrigin else { return }
        offer.page = here == offer.origin ? nil : here
        passwordSaveProblem = popup.passwordSaveProblem
        pendingSave = offer
        // It may only now move on to what was signed in to.
        followedSubmission = FollowedSubmission(request: UUID(), offer: offer.id, origin: offer.origin)
    }
}

/// One Space's tabs, kept alive while the window is showing a different one. Arc does not
/// offload a Space when you swipe off it — the pages stay loaded and swiping back shows them
/// exactly as they were — so leaving a Space moves its strip in here instead of tearing it
/// down and opening every url again on the way back. See `TabStore.switchTo(space:)`.
///
/// ponytail: one dictionary of these per window, not a second `TabStore` per Space. Ceiling:
/// every Space a window has visited holds its pages until the window closes, which is the
/// point — the ordinary idle sweep is what stops that being a memory hole, because
/// `Suspension` and `Archive` are handed `everyTab` rather than `tabs`.
///
/// Every tab in here is suspendable, pinned rows included: the pin exemption in
/// `Suspension.shouldSuspend` is about the row you can click, and a stash has no rows. So a
/// kept-alive Space unloads on the ordinary idle clock and gives everything back under
/// memory pressure, and what it holds meanwhile is the pages, not the processes. Only
/// auto-archive keeps its distance — Today tabs go past their day in here as they do
/// anywhere, pinned rows never do.
package struct Stash {
    /// The non-favourite tabs, in strip order: the Pinned rows, then Today's.
    package var tabs: [Tab]
    /// The two sections' folders, the splits, and the tab the Space was left on — everything
    /// `switchTo` would otherwise have to rebuild from disk.
    package var pins: Pins
    package var todayShape: Pins
    package var splits: [Split]
    package var current: Tab.ID?
    /// What `saveCurrentSpace` had just written for this Space, read back off the disk. It is
    /// checked again on the way in: anything that edited the Space from somewhere else — Move
    /// to Space, a Library edit, another window saving it — moves this on, and a stash that no
    /// longer describes what is on disk gives way to it, less the pages the two still share.
    /// Nil for a stash that was never on disk, which matches nothing.
    package var fingerprint: SpaceFingerprint?
    /// When its tabs' clocks were last written down. See `TabStore.saveStashesInUse`.
    var saved = Date.now

    package init(tabs: [Tab], pins: Pins, todayShape: Pins, splits: [Split], current: Tab.ID? = nil,
                 fingerprint: SpaceFingerprint? = nil) {
        self.tabs = tabs; self.pins = pins; self.todayShape = todayShape; self.splits = splits
        self.current = current; self.fingerprint = fingerprint
    }

    /// Which tabs leave the strip when a window leaves a Space: everything that is not a
    /// favourite, in the order they were drawn. The grid is the profile's and is in every
    /// Space, so it does not so much as blink on a switch.
    ///
    /// Pure, over kinds, so `selfcheck --pure` can prove that without a `Tab`.
    package nonisolated static func leaving<T>(_ strip: [(id: T, kind: TabKind)]) -> [T] {
        strip.filter { $0.kind != .favourite }.map(\.id)
    }

    /// And the strip a Space comes back as: the favourites that never left, then the tabs
    /// that did. The sections are contiguous runs in favourite–pinned–Today order (see
    /// `clampedDestination`), so putting the stash back on the end is all it takes.
    package nonisolated static func entering<T>(_ strip: [(id: T, kind: TabKind)], stashed: [T]) -> [T] {
        strip.filter { $0.kind == .favourite }.map(\.id) + stashed
    }

    /// One tab leaves while its Space is put away — the auto-archive sweep is the only thing
    /// that reaches in here. It goes out of the order, out of both folder shapes, and out of
    /// whatever split it was a pane of; a split down to one pane stops being a split, exactly
    /// as `dropPane` decides it on screen.
    /// A page opened by one of these tabs, beside it. An opener inside a folder keeps it out,
    /// at the head of Today, in the strip as in the shape.
    @MainActor mutating func insert(_ tab: Tab, beside opener: Tab.ID) {
        todayShape.sync(tabs: (tabs + [tab]).filter { $0.kind == .today }.map(\.id.uuidString))
        let loose = todayShape.entries.contains { $0.tab == opener.uuidString && $0.parent == nil }
        todayShape.insert(tab.id.uuidString, after: loose ? opener.uuidString : nil)
        let beside = loose ? tabs.firstIndex(where: { $0.id == opener }) : nil
        let head = tabs.firstIndex { $0.kind == .today } ?? tabs.count
        tabs.insert(tab, at: beside.map { $0 + 1 } ?? head)
    }

    /// A tab moved here from another Space, at the end of its section.
    @MainActor mutating func append(_ tab: Tab) {
        tabs.insert(tab, at: TabStore.clampedDestination(others: tabs.map(\.kind), moving: tab.kind, to: tabs.count))
        let rows = tabs.filter { $0.kind == tab.kind }.map(\.id.uuidString)
        if tab.kind == .pinned { pins.sync(tabs: rows) } else { todayShape.sync(tabs: rows) }
    }

    @MainActor mutating func remove(_ id: Tab.ID) -> Tab? {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: i)
        pins.remove(tab: id.uuidString)
        todayShape.remove(tab: id.uuidString)
        todayShape.removeEmptyFolders()
        if let j = splits.firstIndex(where: { $0.contains(id) }) {
            if let shrunk = splits[j].removing(id) { splits[j] = shrunk } else { splits.remove(at: j) }
        }
        if current == id { current = nil }
        return tab
    }
}

@MainActor package final class TabStore: ObservableObject {
    /// Separate observation boundary: page geometry only invalidates its floating Peek.
    let peekContent = Peek.ContentArea()
    /// Rows read whether it is set into their drag preview; a row observes only its slice.
    weak var sidebarDragPreview: SidebarDragPreview? {
        didSet { if (sidebarDragPreview == nil) != (oldValue == nil) { sidebarRowSlice.objectWillChange.send() } }
    }
    package let windowID = UUID()
    // Outlive the Find bar and profile parking, but never the owning store.
    lazy var findSession = Find()
    package let feedback = InteractionFeedback()
    /// Protection changes can revoke a captured sidebar without changing its shape.
    let sidebarPreviewInvalidated = PassthroughSubject<Void, Never>()
    /// Permission changes revoke retained native graphs. Ordinary shared-tab
    /// synchronization also invalidates previews, so it cannot supply this signal.
    let sidebarRowsProtectionRevoked = PassthroughSubject<Void, Never>()
    lazy var sidebarObservation = SidebarObservation(store: self)
    lazy var chromeObservation = ChromeObservation(store: self)
    lazy var windowContentSlice = TabStore.windowContentSlice(self)
    lazy var sidebarChromeSlice = TabStore.sidebarChromeSlice(self)
    lazy var groundSlice = TabStore.groundSlice(self)
    lazy var webCardSlice = TabStore.webCardSlice(self)
    lazy var pillSlice = TabStore.pillSlice(self)
    lazy var sidebarRowSlice = TabStore.sidebarRowSlice(self)
    /// Above zero while `current` or `selection` is being published. `ChromeObservation`
    /// skips exactly those, and `didSet` publishes as usual. A `$current`/`$selection` sink
    /// runs inside the window, so a store write it makes synchronously is hidden from chrome:
    /// defer such writes to the next turn.
    private(set) var selectionPublications = 0
    package var sharingReady = false
    var sharedUpdateQueued = false
    @Published package var tabs: [Tab] = [] { didSet { SharedTabs.schedule(from: self); outlineChanged() } }
    /// The tab whose row is a name field right now. One at a time, per window — and one
    /// between the two: arming either name field puts the other away, or two rows in the
    /// same list are both waiting to be typed into and only one of them can be.
    @Published package var renamingTab: Tab.ID? {
        didSet {
            if let id = renamingTab {
                if oldValue != id {
                    // Finish before replacing authority: an outgoing row's later
                    // disappearance must not overwrite a more recent edit.
                    tabRenameSession?.commit()
                    tabRenameSession = TabRenameSession(tabID: id)
                }
                renamingFolder = nil
            }
        }
    }
    /// A row can change its mounting container while its name is being edited.
    /// Keep the draft and completion authority outside that view's lifetime.
    var tabRenameSession: TabRenameSession?
    /// Arc's multi-select: which rows are ticked, and which section they are in. Per window,
    /// like the sidebar itself. See Selection.swift — everything done with it is there.
    @Published package var selection = Selection() {
        willSet { selectionPublications += 1 }
        didSet {
            selectionPublications -= 1
            if oldValue != selection {
                remark(oldValue.ids.union(selection.ids))
                extensions.sync()
            }
        }
    }
    /// Each row's own answer to "am I the selected tab, am I ticked", so a selection change
    /// redraws the rows it changes rather than every row the window has mounted. Rows used
    /// to observe `selection` and `current` themselves: a tab opening redrew all of them.
    /// ponytail: entries for closed tabs stay until the window goes; each is three values.
    private var rowMarksByTab: [Tab.ID: SidebarRowMarks] = [:]
    func rowMarks(for id: Tab.ID) -> SidebarRowMarks {
        if let marks = rowMarksByTab[id] { return marks }
        let marks = SidebarRowMarks()
        mark(marks, id)
        rowMarksByTab[id] = marks
        return marks
    }
    private func mark(_ marks: SidebarRowMarks, _ id: Tab.ID) {
        let ticked = selection.contains(id)
        marks.set(selected: current == id, ticked: ticked, tickCount: ticked ? selection.count : 0)
    }
    private func remark(_ ids: some Sequence<Tab.ID>) {
        for id in ids { if let marks = rowMarksByTab[id] { mark(marks, id) } }
    }
    /// Arc's Folders: the shape of the Pinned section — which tabs sit in which folder, and
    /// the order the rows are drawn in. `tabs` still holds the tabs themselves; this only
    /// says how they are arranged. See `Pins` in Folders.swift.
    @Published package var pins = Pins() { didSet { SharedTabs.schedule(from: self); outlineChanged() } }
    /// The same, for Today — which is where a tidy's folders go. A second instance of the
    /// same value rather than a section field on every row, so a tab in a folder here stays
    /// an ordinary Today tab: it keeps auto-archiving, ⌘W archives it, and Clear takes it.
    /// See `TabStore.shape(of:)`, which is what tells the shared rows which one they are on.
    @Published package var todayShape = Pins() {
        didSet {
            foldedBranches = nil
            SharedTabs.schedule(from: self)
            outlineChanged()
        }
    }
    private var foldedBranches: Bool?
    private var hasFoldedBranches: Bool {
        if let foldedBranches { return foldedBranches }
        let present = todayShape.entries.contains { $0.folded == true }
        foldedBranches = present
        return present
    }
    /// What every mounted row's accessibility value looks up on each sidebar update, a tab
    /// switch included: built once per change to the tabs or a shape, not once per row.
    struct RowLookup {
        let position: [Tab.ID: Int]
        let pinnedFolder: [String: Folder]
        let todayFolder: [String: Folder]
    }
    private var rowLookup: RowLookup?
    private var rowOutlines: [Tab.ID: SidebarRowOutline] = [:]
    private var rowOutlinesStale = false
    func rowOutline(for tab: Tab) -> SidebarRowOutline {
        if let outline = rowOutlines[tab.id] { return outline }
        let outline = SidebarRowOutline(outlinePlace(of: tab))
        rowOutlines[tab.id] = outline
        return outline
    }
    private func outlinePlace(of tab: Tab) -> SidebarRowOutline.Place {
        let lookup = rowLookups
        let folder: Folder? = switch tab.kind {
        case .favourite: nil
        case .pinned: lookup.pinnedFolder[tab.id.uuidString]
        case .today: lookup.todayFolder[tab.id.uuidString]
        }
        return SidebarRowOutline.Place(position: lookup.position[tab.id], count: tabs.count, folder: folder)
    }
    private func outlineChanged() {
        rowLookup = nil
        guard !rowOutlines.isEmpty else { return }
        rowOutlinesStale = true
        // A Space switch or a peer's sync writes the tabs and both shapes in turn; rows hear
        // only the finished outline, so one the switch leaves where it was hears nothing.
        if !sidebarObservation.isMutating { refreshRowOutlines() }
    }
    /// Only the strip's own tabs: another Space's rows keep what they said until it is back.
    func refreshRowOutlines() {
        guard rowOutlinesStale else { return }
        rowOutlinesStale = false
        for tab in tabs { rowOutlines[tab.id]?.set(outlinePlace(of: tab)) }
        // A closed tab's, or one gone to another window, goes with it; other Spaces' stay.
        if rowOutlines.count > tabs.count + stashes.values.reduce(0, { $0 + $1.tabs.count }) {
            var kept = Set(tabs.map(\.id))
            for stash in stashes.values { kept.formUnion(stash.tabs.map(\.id)) }
            rowOutlines = rowOutlines.filter { kept.contains($0.key) }
        }
    }
    var rowLookups: RowLookup {
        if let rowLookup { return rowLookup }
        var position: [Tab.ID: Int] = [:]
        for (index, tab) in tabs.enumerated() where position[tab.id] == nil {
            position[tab.id] = index
        }
        let lookup = RowLookup(position: position, pinnedFolder: pins.foldersByRow(),
                               todayFolder: todayShape.foldersByRow())
        rowLookup = lookup
        return lookup
    }
    /// The folder whose row is a name field right now, the way `renamingTab` is for a tab.
    @Published package var renamingFolder: UUID? {
        didSet { if renamingFolder != nil { renamingTab = nil } }
    }
    /// Uptime when the last fold/unfold's list spring has settled. A live-folder refresh
    /// that lands before then waits: rows removed or reordered mid-disclosure retarget the
    /// spring and the rows jump. See `LiveFolders.receive`.
    package var folderDisclosureSettles: TimeInterval = 0
    /// The live folder whose "Live Folder Created" callout is up. Per window, like the
    /// command bar: the folder was made by a click in this one, and a second window showing
    /// the same Space is not where anybody is looking. See `LiveFolderCallout`.
    @Published var announcing: UUID?
    /// Fallback token sheet requested from a foreign Space dot after its window has hopped.
    @Published var liveFolderSheet = false
    /// Whether the next "new live folder" sheet is the feed one. Set just before the sheet
    /// opens, by whichever menu item opened it; not published, it draws nothing itself.
    package var liveSheetIsFeed = false
    @Published var tidyPreview: TidyPreview?
    @Published package var organizationSheet = false
    /// The window's split views: 2–4 of the tabs above shown side by side in one page card
    /// and as one sidebar row. Ids, not tabs, so a split survives its panes moving section,
    /// being renamed or being suspended. Everything done to them is in SplitView.swift.
    @Published package var splits: [Split] = [] { didSet { SharedTabs.schedule(from: self) } }
    package var folderAuthentication = FolderAuthentication.shared
    let folderAccessIndex = FolderAccessIndex()
    let folderProtectionIndex = FolderAccessIndex()
    /// See `movingTogether`.
    var pinSaves = (held: 0, wanted: false)
    static var leavingTogether = Set<Tab.ID>()
    @Published package var lockedFolderBackdrop: NSImage?
    @Published package var folderUnlockRequest: FolderUnlockRequest?
    @Published package var current: Tab.ID? {
        willSet { selectionPublications += 1 }
        didSet {
            selectionPublications -= 1
            if oldValue != current { remark([oldValue, current].compactMap { $0 }) }
            if oldValue != current {
                Habits.selected(self, tab: current)
                Peek.followSelection(of: self)
                cancelFolderUnlock()
                // Ask on Page answers about the tab that asked; the bar follows the new one.
                if findOpen { findSession.ask.reset(); findFollowsSelection(from: oldValue) }
            }
            // All selection paths enforce the same boundary, before resume or auto PiP.
            if let id = current, isTabLocked(id) {
                return
            }
            if let current, current != oldValue, hasFoldedBranches {
                revealBranch(current)
            }
            if lockedFolderBackdrop != nil, lockedPageFolder == nil { lockedFolderBackdrop = nil }
            let selectedTab = tabs.first { $0.id == current }
            let previousTab = tabs.first { $0.id == oldValue }
            // Selecting a tab is what wakes it, and it has to happen here rather than in a
            // Task: SwiftUI reads `tab.web` on this same turn of the run loop.
            if let t = selectedTab { t.lastActive = .now; t.resume() }
            // A split being left: every pane was on screen, not only the focused one.
            let leftPanes = previousTab.map { old in
                split(containing: old.id).flatMap { $0.contains(current ?? old.id) ? nil : $0 }
                    .map { $0.tabs.compactMap { id in tabs.first { $0.id == id } } } ?? [old]
            } ?? []
            // The tab being left behind starts its idle clock now, not when it was opened.
            leftPanes.forEach { $0.lastActive = .now }
            if let old = previousTab {
                old.lastActive = .now
                // Whatever the sidebar does now: a hidden sidebar can still be peeked open.
                // `refreshPreviewSnapshot` itself stands down while previews are off.
                if oldValue != current { leftPanes.forEach { $0.refreshPreviewSnapshot() } }
                if oldValue != current {
                    old.easelSession?.liveItems.removeAll()
                    if let web = old.existingWeb { FullscreenNotice.hide(over: web, immediately: true) }
                }
                old.closeChooser(.tabSwitch)   // a list anchored to a page nobody is looking at
            }
            // Selecting a pane by any route at all — ⌘1–9, ⌃⇥, ⌥⌘↑↓, a favourite tile, the
            // command bar — is what the split means by "the active pane". Keeping it here
            // rather than in each of those callers is the only way the two cannot drift.
            if let id = current, let i = splits.firstIndex(where: { $0.contains(id) }) {
                let focused = splits[i].focusing(id)
                if splits[i] != focused { splits[i] = focused }
            }
            // Arc's auto picture-in-picture: the video in the tab you left follows you out,
            // and goes back into the page when you come back to it.
            if oldValue != current {
                // PiP's script runner demands `tab.web`. Blank rows have no media;
                // selecting or leaving one must not create an otherwise unused page.
                for old in leftPanes where old.existingWeb != nil && !isTabLocked(old.id) {
                    PictureInPicture.enterIfPlaying(old)
                }
                // Every pane arrived at, as every pane left was asked.
                let arrived = splits.first { split in
                    current.map(split.contains) == true && oldValue.map(split.contains) != true
                }.map { split in tabs.filter { split.contains($0.id) } } ?? [selectedTab].compactMap { $0 }
                for tab in arrived where tab.existingWeb != nil && !isTabLocked(tab.id) {
                    PictureInPicture.exitIfAuto(tab)
                }
            }
            extensions.sync()
            if sharingReady { SharedTabs.refreshPresentation(changingSelectionIn: self, previous: oldValue) }
        }
    }
    /// Per window: hiding the sidebar in one window must not hide it in the next.
    /// In `windowChrome`, like `libraryOpen`: a toggle re-evaluates only the views that
    /// read it, where publishing it redrew every view observing the store in the update
    /// that starts the slide.
    package var sidebarShown: Bool {
        get { windowChrome.sidebarShown }
        set {
            guard newValue != windowChrome.sidebarShown else { return }
            windowChrome.sidebarShown = newValue
            // Docked to and from hidden only: ⌘S while peeking turns the floating
            // panel into the docked one, which SwiftUI still interpolates.
            requestSidebarServerSlide(sidebarPeeking ? nil : .docked(shown: sidebarShown))
            if sidebarShown { sidebarFloatingChrome = false }
            sidebarPeeking = false
        }
    }
    /// The sidebar slide written this run-loop turn, played on the render server
    /// (`SidebarServerSlide`). Read by the window's update that publishes it.
    private(set) var sidebarServerSlide: SidebarServerSlide?
    private var sidebarServerSlideTurn = 0
    let sidebarSlideState = SidebarSlideState()

    private func requestSidebarServerSlide(_ slide: SidebarServerSlide?) {
        let allowed = slide != nil && !Motion.reduced && !Motion.isInstant && !libraryOpen
            && libraryGesture.progress == nil && profileVisible && window?.isVisible == true
            && UIAnimation.sidebar.duration(0.2) > 0
        sidebarServerSlide = allowed ? slide : nil
        // Hold a sliding-out sidebar before SwiftUI's update hides it at its destination.
        let holding = sidebarServerSlide.map { !$0.shown } ?? false
        if sidebarSlideState.holdingOut != holding { sidebarSlideState.holdingOut = holding }
        // A peek over a docked hide still playing keeps the page's cut until both land.
        let docked = if case .docked = sidebarServerSlide { true } else {
            sidebarServerSlide != nil && sidebarSlideState.dockedSliding
        }
        if sidebarSlideState.dockedSliding != docked { sidebarSlideState.dockedSliding = docked }
        let entering = sidebarServerSlide?.shown ?? false
        if sidebarSlideState.slidingIn != entering { sidebarSlideState.slidingIn = entering }
        // SwiftUI rebuilds the key-view loop on every update a focusable view moves in.
        if let slide = sidebarServerSlide {
            (window as? VaneWindow)?.noteChromeMotion(through: slide.timing.duration + 0.1)
        }
        sidebarServerSlideTurn &+= 1
        let turn = sidebarServerSlideTurn
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sidebarServerSlideTurn == turn else { return }
            self.sidebarServerSlide = nil
        }
        // The animator lets go when the slide lands; should it never start, let go anyway.
        guard holding || docked || entering, let duration = slide?.timing.duration else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.5) { [weak self] in
            guard let self, self.sidebarServerSlideTurn == turn else { return }
            self.sidebarSlideState.land()
        }
    }
    /// Library occupies the sidebar: hiding it also ends that visit, so the next
    /// toggle opens ordinary tabs rather than restoring the Library panel.
    package func toggleSidebar() {
        if (window as? VaneWindow)?.cancelSidebarResize() == true { return }
        // See `BrowserHostingView.acceptsFirstResponder`.
        (window as? VaneWindow)?.noteChromeMotion(through: 0.35)
        if libraryOpen || librarySwipeMonitor.intendsOpen(in: self) {
            sidebarShown = false
            sidebarPeeking = false
            Library.close(self)
        } else {
            if sidebarShown, (window as? VaneWindow)?.prepareSidebarClose(self) == true { return }
            sidebarShown.toggle()
        }
    }
    /// Transient hover reveal that follows the window across Spaces and profiles.
    package var sidebarPeeking: Bool {
        get { windowChrome.sidebarPeeking }
        set {
            let oldValue = windowChrome.sidebarPeeking
            if newValue != oldValue { windowChrome.sidebarPeeking = newValue }
            if sidebarPeeking && !sidebarShown { sidebarFloatingChrome = true }
            if sidebarPeeking != oldValue, !sidebarShown { requestSidebarServerSlide(.peek(shown: sidebarPeeking)) }
        }
    }
    /// Retain the last visible surface while sliding offscreen. Inferring floating
    /// chrome from !sidebarShown makes a collapsing docked sidebar acquire a dark
    /// material, shadow and inset before it has left the window.
    private(set) var sidebarFloatingChrome: Bool {
        get { windowChrome.sidebarFloatingChrome }
        set { if newValue != windowChrome.sidebarFloatingChrome { windowChrome.sidebarFloatingChrome = newValue } }
    }
    /// Cached profile hosts may process visibility changes only when reattached.
    /// A changed revision marks that update as restoration, rather than a fresh toggle.
    @Published var sidebarPresentationRevision: UInt = 0
    /// One-shot handoff from the webpage to the sidebar address pill.
    @Published var chromeFocusRequested = false {
        didSet {
            addressFocusRequest = chromeFocusRequested
                ? AddressFocusRequest(window: window ?? mountedAddressEndpoint?.window) : nil
            mountedAddressEndpoint?.scheduleRequestedFocus()
        }
    }
    var addressFocusRequest: AddressFocusRequest?
    /// The actual mounted address control; cached/profile roots never retain it here.
    let toolbarAddress = ToolbarAddressAnchor()
    weak var mountedAddressEndpoint: MountedAddressButton?
    /// Presentation only, per Space and window: hiding pins never changes their contents.
    @Published private(set) var collapsedPinnedSpaces: Set<UUID> = []
    var pinnedSectionCollapsed: Bool {
        collapsedPinnedSpaces.contains(currentSpaceID ?? profileID)
    }
    func togglePinnedSection() {
        Motion.list {
            let id = currentSpaceID ?? profileID
            if !collapsedPinnedSpaces.insert(id).inserted { collapsedPinnedSpaces.remove(id) }
            if pinnedSectionCollapsed, selection.section == .pinned { selection.clear() }
            spaceGesture.previews.removeAll()
        }
    }
    /// The command bar. Set to open it in a mode, nil to close. Per window: two windows can
    /// each have their own open. `.address` is what ⌘L, ⌘T and clicking the address pill
    /// open — the place to type a url or a search.
    /// In `windowChrome`, like `libraryOpen`: opening it re-evaluates only the views that
    /// read it, not every view observing the store.
    package var palette: PaletteMode? {
        get { windowChrome.palette }
        set {
            let oldValue = windowChrome.palette
            windowChrome.palettePublisher.send(newValue)
            if newValue != oldValue { windowChrome.palette = newValue }
            if palette != nil { librarySwipeMonitor.cancelPendingActivation() }
            if oldValue == nil, newValue != nil { NotificationCenter.default.post(name: SearchCover.opened, object: self) }
            if palette != oldValue, !Motion.reduced {
                (window as? VaneWindow)?.deferKeyViewLoop(through: Look.appearDuration + 0.15)
            }
        }
    }
    /// What `$palette` was: the current value on subscription, then every set, sent
    /// before the store changes.
    var palettePublisher: AnyPublisher<PaletteMode?, Never> { windowChrome.palettePublisher.eraseToAnyPublisher() }
    /// Little Vane with the toolbar auto-hidden: each bump brings the bar back for
    /// a moment (a shortcut acted on it), and a nonzero hold keeps it up while its Open in
    /// menu, an extension popup or a permission prompt is open. See `CompactBar`.
    @Published package var barReveal = 0
    @Published package var barHeld = 0
    /// “Open “Zoom”?” — a link in this window that leads out of the browser, waiting for
    /// an answer. Per window, like the command bar: the card is anchored to the page that
    /// asked, so a background window’s `zoommtg:` link cannot put a sheet over whatever is
    /// being read in front. See ExternalApps.swift.
    @Published var externalApp: ExternalApps.Prompt?
    /// "Cannot Add New Pane": the green top-right notice a fifth pane gets. Per window, and a
    /// fresh id per refusal so a repeat restarts its clock. See `Split.refuseFull`.
    @Published var splitFullNotice: UUID?
    @Published package var findOpen = false {
        didSet {
            if oldValue && !findOpen {
                let session = Find.session(for: self)
                session.clearHighlight(in: tabs.first { $0.id == current })
                session.asking = false
                session.ask.reset()
            }
        }
    }

    /// The find bar follows the selection: the page left behind loses its highlight and the
    /// count that went with it, and the same query runs again on the page now showing. A
    /// page that cannot be searched (an Easel, a Vane page, a locked tab) closes the bar.
    private func findFollowsSelection(from old: Tab.ID?) {
        let session = findSession
        session.clearHighlight(in: everyTab.first { $0.id == old })
        guard let tab = active, Find.searchable(tab) else { findOpen = false; return }
        guard !session.asking else { return }
        let query = session.query
        Task { [weak self, weak tab] in
            guard let self, let tab, findOpen, active === tab else { return }
            await session.run(query, in: tab, fresh: true)
        }
    }
    /// The search bar's suggestion state publishes on its own object. Every keystroke
    /// rewrites it; as `TabStore` properties each write re-ran every view observing the
    /// window — the page card, the sidebar's housekeeping row, the title sync.
    @MainActor final class SuggestionState: ObservableObject {
        @Published var suggestions: [Suggestion] = []
        @Published var suggestionsPending = false
        @Published var historyPending = false
        @Published var enginePending = false
        @Published var suggestionIndex = -1
    }
    let suggestionState = SuggestionState()

    var suggestions: [Suggestion] {
        get { suggestionState.suggestions }
        set { suggestionState.suggestions = newValue }
    }
    /// True from a query's first keystroke until both its history and engine halves are in.
    /// `suggestions` is always the current query's; the bar reads this to know whether an
    /// empty list is an answer or still on its way.
    private(set) var suggestionsPending: Bool {
        get { suggestionState.suggestionsPending }
        set { suggestionState.suggestionsPending = newValue }
    }
    /// Each half on its own: an empty history answer has arrived even while the engine is
    /// still on its way, and must not read as "history still coming".
    private(set) var historyPending: Bool {
        get { suggestionState.historyPending }
        set { suggestionState.historyPending = newValue }
    }
    private(set) var enginePending: Bool {
        get { suggestionState.enginePending }
        set { suggestionState.enginePending = newValue }
    }
    /// -1 means "no suggestion highlighted" — Enter then uses what was typed.
    var suggestionIndex: Int {
        get { suggestionState.suggestionIndex }
        set { suggestionState.suggestionIndex = newValue }
    }

    private var suggestTask: Task<Void, Never>?

    func suggest(_ query: String, scopedTo engine: Bang? = nil) {
        suggestTask?.cancel()
        if !suggestions.isEmpty { suggestions = [] }
        if suggestionIndex != -1 { suggestionIndex = -1 }
        guard !isPrivate, query.trimmingCharacters(in: .whitespaces).count >= 2 else {
            if suggestionsPending { suggestionsPending = false }
            if historyPending { historyPending = false }
            if enginePending { enginePending = false }
            return
        }
        if !suggestionsPending { suggestionsPending = true }
        if !historyPending { historyPending = true }
        if !enginePending { enginePending = true }
        let history = history
        // Each window's bar is its own "newest query"; see `SearchSuggestions.Latest`.
        let owner = ObjectIdentifier(self), profileID = profileID
        suggestTask = Task { [weak self] in
            await SearchSuggestions.stream(query, local: {
                try? await Task.sleep(for: LocalSuggestionReader.debounce)
                guard !Task.isCancelled else { return [] }
                return await history.suggestAsync(query, scopedTo: engine)
            }, remote: {
                // Scoped queries stay local; private windows never enter this task.
                guard engine == nil else { return [] }
                return await SearchSuggestions.fetch(query, owner: owner, profileID: profileID)
            }, arrived: { [weak self] local, remote in
                guard let self else { return }
                if self.historyPending == local { self.historyPending = !local }
                if self.enginePending == remote { self.enginePending = !remote }
            }, publish: { [weak self] rows in
                guard let self, self.suggestions != rows else { return }
                self.suggestions = rows
            })
            guard !Task.isCancelled else { return }
            self?.suggestionsPending = false
            self?.historyPending = false
            self?.enginePending = false
        }
    }

    func clearSuggestions() {
        suggestTask?.cancel()
        if !suggestions.isEmpty { suggestions = [] }
        if suggestionIndex != -1 { suggestionIndex = -1 }
        if suggestionsPending { suggestionsPending = false }
        if historyPending { historyPending = false }
        if enginePending { enginePending = false }
    }

    package let isPrivate: Bool
    /// A Little Arc window: one page, no sidebar, no Space. It shares the profile's cookies
    /// and history — it is the same browser, only a different window — but it owns none of
    /// the profile's furniture, so it restores no favourites and no pinned rows and is
    /// never written into the session. See LittleArc.swift.
    package let isLittle: Bool
    /// The profile this *store* belongs to. Fixed for its life: the data store, the cookie
    /// jar, the history, the favicons and the extension host are all built from it, and none
    /// of them can be re-homed under a live web view. A window can still change profile —
    /// Arc's Spaces strip runs across every one of them — by parking this store and showing
    /// another profile's in the same window. See `Windows.hop`.
    package let profileID: UUID
    /// Which space this window is showing, if any. A window shows one space at a time.
    @Published package private(set) var currentSpaceID: UUID?
    /// Presentation only: a Little Vane borrows its Open in destination's look without
    /// joining that Space, restoring its tabs, or changing the page's browsing identity.
    private var sessionDirtyMark: AnyCancellable?
    @Published var littleDestinationSpace: Space?
    package weak var window: NSWindow? {
        didSet {
            mountedAddressEndpoint?.registerOwner()
            if window !== oldValue { sidebarChromeSlice.objectWillChange.send() }   // its pointer
        }
    }
    /// Cached roots remain mounted for WebKit continuity, but only the shown profile
    /// may own presentation bindings and window-level gesture monitors.
    @Published package var profileVisible = true
    /// The window this store is parked behind while that window shows another profile.
    ///
    /// A window keeps one store per profile it has been in: the one on screen owns `window`,
    /// and the ones behind it name it here instead — still loaded, still holding their
    /// Spaces' stashes, so hopping back costs nothing. Nothing that looks for "the window's
    /// store" may find a parked one, which is why the two fields are exclusive rather than
    /// one field and a flag. See `Windows.hop`.
    package weak var parkedIn: NSWindow?
    /// True while this store is behind another profile's in the same window.
    package var isParked: Bool { parkedIn != nil }
    /// When this window arrived in the Space it shows. See `SpaceHabits`.
    var spaceArrival: (space: UUID, at: Date)?
    /// When this window selected the tab it shows. See `Habits`.
    var tabArrival: (tab: UUID, at: Date)?
    /// Every live store, oldest first — the parked ones included.
    static let storesChanged = PassthroughSubject<Void, Never>()
    package static var all: [TabStore] = [] {
        didSet {
            Suspension.updateLifecycle()
            if oldValue.contains(where: \.isPrivate) { Tab.clearPrivateHTTPSStateIfUnused() }
            storesChanged.send()
        }
    }

    package var profile: Profile {
        isPrivate ? .incognito
            : ProfileManager.shared.profiles.first { $0.id == profileID } ?? ProfileManager.shared.active
    }
    package var history: Store { Store.store(for: profileID) }
    var favicons: Favicons { Favicons.cache(for: profileID) }
    package var extensions: ExtensionHost { ExtensionHost.host(for: profileID) }

    package static var home: URL { Prefs.homepage }

    /// `parked` is url → what the session (or a space) knew about that tab: its title and
    /// its interactionState. A tab we have state for comes up suspended instead of loading.
    package init(isPrivate: Bool = false, urls: [URL] = [],
         profileID: UUID = ProfileManager.shared.active.id, space: Space? = nil,
         parked: [String: Parked] = [:], isLittle: Bool = false,
         session: [Session.Entry]? = nil, selected: UUID? = nil,
         restoringLegacySession: Bool = false, recoveringSession: Bool = false) {
        self.isPrivate = isPrivate
        self.isLittle = isLittle
        let profileID = isPrivate ? Profile.incognito.id : profileID
        let space = isPrivate ? nil : space
        self.profileID = profileID
        self.currentSpaceID = space?.id
        SharedTabs.flush()
        TabStore.all.append(self)
        // Tabs, selection, Space, pins, splits: see `Session.dirty`.
        sessionDirtyMark = objectWillChange.sink { _ in Session.dirty = true }
        defer {
            sharingReady = true
            SharedTabs.synchronize(from: self)
            SharedTabs.refreshPresentation()
        }
        if session == nil, sharesTabs,
           let shared = SharedTabs.state(for: self, space: currentSpaceID) {
            tabs = SharedTabs.favourites(for: self) + shared.tabs
            if recoveringSession {
                let unnamed = shared.pins.inLiveFolders
                for tab in tabs {
                    if let url = tab.currentURL {
                        var snapshot = tab.snapshot
                        snapshot.needsRecovery = true
                        tab.restore(url: url, home: tab.homeURL, parked: snapshot,
                                    freezesName: !unnamed.contains(tab.id.uuidString))
                    }
                }
            }
            pins = shared.pins
            todayShape = shared.todayShape
            splits = shared.splits
            current = shared.current ?? tabs.first { $0.kind == .today }?.id
            var restoredSelection: UUID?
            for url in urls {
                if restoringLegacySession {
                    // Old sessions include pinned rows and favourites in their URL list.
                    // The shared strip already has those rows; remaining URLs are saved
                    // Today pages whose parked state must survive the migration.
                    guard !tabs.contains(where: { $0.stays && $0.pinnedURL == url }) else { continue }
                    let tab = newBlankTab(focus: false)
                    tab.open(url, parked: parked[url.absoluteString])
                    restoredSelection = tab.id
                } else {
                    newTab(url)
                }
            }
            // Select only after opening/parking the rows so the current didSet wakes the
            // selected restored page, while the other saved pages remain suspended.
            if let restoredSelection { current = restoredSelection }
            if current == nil { openPalette(.newTab) }
            rememberSpace()
            return
        }
        if let session {
            restoreSession(session)
            if let layout = space?.layout { applyWorkspaceFolders(layout) }
            SharedTabs.mergeRestored(self)
            current = selected.flatMap { wanted in tabs.first { $0.id == wanted }?.id }
                ?? tabs.first { $0.kind == .today }?.id
            if tabs.isEmpty { openPalette(.newTab) }
            else if current == nil { openPalette(.newTab) }
            rememberSpace()
            return
        }
        // A space carries its own tabs, favourites and pinned rows; otherwise fall back to
        // the profile's.
        // A Space's own Today tabs, plus whatever this window was asked to open — a url
        // handed to a window that is in a Space opens *in* that Space rather than replacing
        // it, which is what "new windows open in the current space" means.
        let requestedURL = urls.first
        let urls = space.map { s in s.tabURLs + urls.filter { !s.tabURLs.contains($0) } } ?? urls
        // Favourites are the one thing every Space shares, so they come from the profile
        // whether this window is in a Space or not. `Spaces.favourites` also folds any
        // per-space grid an older spaces.json still carries into that one list.
        // A Little Arc has no sidebar to put either section in, and nothing it does may
        // move the profile's grid — so it starts with the one page it was handed.
        let favourites = isPrivate || isLittle ? [] : Spaces.favourites(for: profileID)
        // Pinned rows belong to the Space, full stop: a browser window always has one, and a
        // Little Arc or a private window has neither a Space nor rows to restore.
        let pinned = space?.pinnedTabURLs ?? []
        // A space carries its own per-tab state in a sidecar; a window restore is handed one.
        // Merged rather than swapped, the sidecar winning: on the launch that migrates a
        // profile into its first Space there is no sidecar yet, and the session's own titles
        // and scroll offsets are all there is.
        var parked = space.map {
            Suspension.SpaceState.load(space: $0.id, profileID: profileID, in: Store.directory)
                .merging(parked) { sidecar, session in
                    var merged = sidecar
                    merged.needsRecovery = sidecar.needsRecovery || session.needsRecovery
                    return merged
                }
        } ?? parked
        if recoveringSession {
            // A fallback window can obtain metadata under pinned-home keys, layout
            // identities, or shared rows, independent of the session's current-URL keys.
            for url in favourites + pinned + urls {
                var snapshot = parked[url.absoluteString] ?? Parked()
                snapshot.needsRecovery = true
                parked[url.absoluteString] = snapshot
            }
            parked = parked.mapValues { snapshot in
                var snapshot = snapshot
                snapshot.needsRecovery = true
                return snapshot
            }
        }
        restore(favourites, as: .favourite, parked: parked)
        if let space, restoreWorkspaceLayout(space, parked: parked) {
            // As below: a url that a favourite or a pinned row already stands for selects
            // that row rather than opening a second copy of it in Today.
            for url in urls where !space.tabURLs.contains(url)
                && !tabs.contains(where: { $0.stays && $0.pinnedURL == url }) {
                if recoveringSession {
                    let tab = newBlankTab(focus: false)
                    tab.open(url, parked: parked[url.absoluteString])
                } else { newTab(url) }
            }
            if let requestedURL {
                current = tabs.first { $0.currentURL == requestedURL || $0.homeURL == requestedURL }?.id ?? current
            }
            if current == nil { openPalette(.newTab) }
            rememberSpace()
            return
        }
        // The Pinned section is not a list any more but a shape — folders and the tabs in
        // them — so its tabs come up in the order the folders draw them.
        restorePins(urls: pinned, parked: parked)
        let kept = Set(favourites + pinned)
        // The Space's own tabs all come back; only an address asked for gives way to its row.
        let own = Set(space?.tabURLs ?? [])
        let rest = urls.filter { own.contains($0) || !kept.contains($0) }
        // Today is a shape too — its folders are where a tidy puts its groups — so the tabs
        // are collected on the way past and handed the shape the Space was left in.
        let restoredToday = rest.map { url in
            let t = newBlankTab(focus: false)
            t.restore(url: url, home: nil, parked: parked[url.absoluteString] ?? Parked())
            // Adopt the saved folder shape before selection can wake any restored page.
            return (url: url, tab: t)
        }
        adoptTodayShape(tabs: restoredToday)
        if let space { restoreSplits(in: space.id) }
        // Favourites and pinned rows come back parked and stay parked. An explicit URL
        // selects its matching tab; otherwise focus lands on the first Today tab.
        current = requestedURL.flatMap { requested in
            restoredToday.first { $0.url == requested }?.tab.id
                ?? tabs.first { $0.currentURL == requested || $0.homeURL == requested }?.id
        } ?? tabs.first { $0.kind == .today }?.id
        // With nothing selected the column is bare and the search bar is up. `openPalette`,
        // not `newTab(nil)`: a Little Arc would open another window, and a window opening
        // itself does not end. A requested favourite or pin still counts as a selection.
        if current == nil { openPalette(.newTab) }
        rememberSpace()
    }

    /// Which Space each profile was last showing. Arc comes back up in the Space you left it
    /// in, and opens a new window in the Space you are looking at; the session file holds
    /// tabs, not Spaces, so this is the one thing that has to be remembered separately.
    nonisolated static func lastSpaceKey(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey("lastSpace", profileID)
    }

    /// Just the id, for a caller that already has the profile's Spaces in hand —
    /// `Spaces.resolve`, which would otherwise re-read spaces.json to hand one straight back.
    package nonisolated static func lastSpaceID(for profileID: UUID,
                                        defaults: UserDefaults = .vane) -> UUID? {
        defaults.string(forKey: lastSpaceKey(profileID)).flatMap(UUID.init(uuidString:))
    }

    private func rememberSpace() {
        // A Little Arc is in no Space, and must not be read as "the user left this profile
        // outside every Space" — that would clear the Space the next window comes up in.
        guard !isPrivate, !isLittle else { return }
        let key = TabStore.lastSpaceKey(profileID)
        // Through `vaneState`: every new window and Space switch writes this, and no view reads it.
        if let id = currentSpaceID {
            UserDefaults.vaneState.set(id.uuidString, forKey: key)
        } else {
            UserDefaults.vaneState.removeObject(forKey: key)
        }
    }

    /// One section's tabs, in order, all parked. Never loaded eagerly whatever
    /// `Prefs.suspendTabs` says: a favourite tile or a pinned row is a place to go, and
    /// eight of them at launch are eight processes for pages nobody is looking at.
    /// `parked` may carry the state each one was last on.
    @discardableResult
    package func restore(_ urls: [URL], as kind: TabKind, parked: [String: Parked],
                         unnamed: Set<String> = [], reusing open: [Tab] = []) -> [Tab] {
        guard !urls.isEmpty else { return [] }
        if sharingReady { SharedTabs.flush() }
        var seen = Set<Tab.ID>()
        var live = (kind == .favourite && sharesTabs
            ? tabs.filter { $0.kind == .favourite } + SharedTabs.favourites(for: self) : open.filter { $0.kind == kind })
            .filter { seen.insert($0.id).inserted }  // peers share tile objects: each once
        // Restore off-strip, then publish the finished collection. Interactive insertion
        // rescans shapes and invalidates every browser observer once per saved row.
        let restored = urls.map { url -> Tab in
            // Each live tab answers for one entry, so two favourites on the same url stay two.
            if let i = live.firstIndex(where: { $0.pinnedURL == url }) { return live.remove(at: i) }
            let tab = makeBlankTab(as: kind)
            let saved = parked[url.absoluteString] ?? Parked()
            tab.restore(url: saved.page ?? url, home: kind == .today ? nil : url, parked: saved,
                        freezesName: !unnamed.contains(url.absoluteString))
            return tab
        }
        // A preceding window's restore may already have propagated these shared rows.
        var insertedIDs = Set(tabs.map(\.id))
        let additions = restored.filter { insertedIDs.insert($0.id).inserted }
        guard !additions.isEmpty else { return restored }
        Motion.list {
            tabs.insert(contentsOf: additions, at: TabStore.clampedDestination(
                others: tabs.map(\.kind), moving: kind, to: tabs.count))
            syncShapes()
        }
        extensions.sync()
        return restored
    }

    package var active: Tab? {
        // No selection is the usual state of a window with the command bar up; it has no
        // tab to look for, and every tab's id is a separate load.
        guard let current else { return nil }
        return tabs.first { $0.id == current && !isTabLocked($0.id) }
    }
    /// What the card is drawing: the active tab, or every pane of its split.
    package var onScreenTabs: [Tab] {
        let ids = activeSplit?.tabs ?? [current].compactMap { $0 }
        return ids.compactMap { id in tabs.first { $0.id == id && !isTabLocked(id) } }
    }

    /// A new tab with nowhere to go loads *nothing* and opens the command bar instead. Arc's
    /// bet, and the right one: the homepage is a page nobody asked for, and about:blank at
    /// least stays out of the way while the user types where they actually meant to go.
    /// There is no new-tab page. ⌘T opens the search bar over whatever is showing, and the
    /// tab only comes into being when the user searches or opens something from it — a
    /// dismissed bar leaves nothing behind.
    /// `newTab` for a url Vane itself saved (the Archive, the Library): an internal page
    /// opens rather than being refused the way a link's would be. Returns the tab it used.
    @discardableResult package func newTabFromApp(_ url: URL) -> Tab? {
        if let page = VanePage(url) {
            // A fresh row here, like any restored page — not VanePages.open's reuse of an
            // existing Settings tab, which a Library drag would then pin or merge into.
            guard !isPrivate, !isLittle else { return VanePages.open(page, profileID: profileID, from: self) }
            let tab = newBlankTab()
            return tab.routeVanePage(page) ? tab : nil
        }
        // `newTab` opens nothing while quitting: the last row then is someone else's tab.
        let before = tabs.last
        newTab(url)
        return tabs.last === before ? nil : tabs.last
    }

    package func newTab(_ url: URL?) {
        guard !AppLifecycle.shared.persistenceExitInProgress else { return }
        // One page per Little Arc: ⌘T, the palette's New Tab and everything else that asks
        // this window for a tab gets another Little Arc instead of a second page hidden
        // behind the first. With no url it comes up empty with the search bar over it,
        // which is what a new window does.
        if isLittle { LittleArc.open(url, isPrivate: isPrivate, profileID: profileID); return }
        if let url {
            palette = nil // an empty Space may have it open, over the page this is opening
            newBlankTab(loading: url)
            focusPage() // the bar that went, or an empty Space, leaves the keyboard with nobody
        } else {
            openPalette(.newTab)
        }
    }

    /// ⌘T, ⌘L and the pill: opening the bar over a bar that is already up closes it instead
    /// (Arc v0.107). `Palette.toggled` is where that decision is written down.
    package func openPalette(_ mode: PaletteMode) {
        palette = Palette.toggled(current: palette, pressed: mode)
        // ⌘L over an open bar closes it, and the page has to get the keyboard back with it.
        if palette == nil { focusPage() }
    }

    /// Shift-Return in the address bar: skip the results page. The first target replaces
    /// the current tab and the rest open beside it, with focus staying where the user was.
    /// The lookup is a network round trip. The tab keeps its answer in whichever Space or window
    /// it is by then, unless it closed, locked or went to another page. Then everything
    /// opens in new tabs instead, and the selection is whatever it was when the answer came
    /// (the first target, if nothing was selected). If the window itself closed, no new tab opens:
    /// a store taken down with its window would hold a windowless page that keeps loading.
    /// The tab shows the lookup as a load: blank for that second or more, it read as a search
    /// that went nowhere. Stop ends it.
    func goInstant(_ input: String, from tab: Tab) {
        // Where a tab is headed, else what it shows. Nil while it shows nothing.
        @MainActor func place(_ tab: Tab) -> URL? { tab.existingWeb?.url ?? tab.extensionURL }
        // Both, for a tab still loading: a load stopped here falls back to what was showing.
        let id = tab.id, page = place(tab), shown = tab.extensionURL
        let looksUp = InstantLinks.split(input).contains { InstantLinks.shouldResolve($0, isPrivate: isPrivate) }
        if tab.instantLookup != nil { tab.stop() }
        if looksUp {
            if tab.currentURL == nil { tab.title = input; tab.address = input }
            tab.progress = 0.08
            tab.loading = true
        }
        let lookup = Task { [isPrivate, profileID, weak tab] in
            var answered = false
            @MainActor func finish() {
                answered = true
                // A page that started loading meanwhile keeps its own bar.
                if looksUp, let tab, tab.existingWeb?.isLoading != true { tab.loading = false }
            }
            await InstantLinks.targets(for: input, isPrivate: isPrivate, profileID: profileID) { url in
                guard !Task.isCancelled else { return }
                let isFirst = !answered
                if isFirst { finish() }
                // A tab still showing nothing takes the answer whatever touched it meanwhile:
                // opened beside it, the page would leave this one empty for good.
                @MainActor func takesAnswer(_ tab: Tab) -> Bool {
                    let owners = TabStore.all.filter { $0.everyTab.contains { $0 === tab } }
                    guard !tab.tornDown, !owners.isEmpty, !owners.contains(where: { $0.isTabLocked(id) }) else { return false }
                    guard let now = place(tab), now.absoluteString != "about:blank" else { return true }
                    return now == page || now == shown
                }
                guard isFirst, let tab, takesAnswer(tab) else {
                    guard TabStore.all.contains(where: { $0 === self }) else { return }
                    if isFirst, current == nil, !isLittle { newTab(url) } else { openBeside(url) }
                    return
                }
                tab.editing = false
                // The search is not the page's name: pinned before its title arrives, the row would keep it.
                if looksUp, page == nil, tab.title == input { tab.title = TabStore.homeTitle(known: nil, url: url) }
                tab.go(url)
            }
            // Kept until the whole list is done, so that Stop ends what is left of it.
            guard !Task.isCancelled else { return }
            tab?.instantLookup = nil
            if !answered { finish() }
        }
        tab.instantLookup = lookup
    }
    /// Behind what is showing, and any command bar opened since. Little Vane has one page each.
    private func openBeside(_ url: URL) {
        guard !AppLifecycle.shared.persistenceExitInProgress else { return }
        if isLittle { newTab(url) } else { newBlankTab(focus: false, loading: url) }
    }

    /// `focus` and `as` are for the one caller that is not the user: a live folder filling
    /// itself. Every other caller takes the defaults and behaves exactly as before — a Today
    /// tab at the end of the strip, shown.
    ///
    /// Focus is a parameter rather than something to undo afterwards because `current`'s
    /// `didSet` is not a no-op: it dismisses the old tab's password chooser and pops a
    /// playing video out of Picture in Picture. Setting it and setting it back still does
    /// both, and a folder refreshing in the background must do neither.
    @discardableResult
    /// `loading` is the whole point of the parameter over `newBlankTab().go(url)`: the load
    /// starts here, ahead of the strip insert, the `current` didSet and `extensions.sync()`.
    /// `go` needs the tab's own web view and nothing else — not the sidebar, not `current`,
    /// not the extension host — and WebKit cannot begin fetching until it is asked, so
    /// everything below was a frame of SwiftUI the page waited on for no reason.
    /// Deliberately after `kind`: its didSet reads `currentURL` to decide a row's home, and
    /// a load in flight is exactly the thing that would change the answer.
    package func newBlankTab(focus: Bool = true, as kind: TabKind = .today,
                     id: UUID = UUID(), loading url: URL? = nil, parent: Tab? = nil,
                     extensionContext: WKWebExtensionContext? = nil) -> Tab {
        if sharingReady { SharedTabs.flush() }
        let t = makeBlankTab(as: kind, id: id)
        t.extensionPageContext = extensionContext
        if parent?.profileID == profileID, parent?.isPrivate == isPrivate { t.extensionParent = parent }
        if let url { t.go(url) }
        // Into its own section, not onto the end of the strip: the sections are contiguous
        // runs (see `clampedDestination`), and a pinned row appended past the Today tabs
        // breaks ⌘1…9, ⌃⇥ and the next drag's clamp.
        func insert() {
            tabs.insert(t, at: TabStore.clampedDestination(others: tabs.map(\.kind),
                                                           moving: kind, to: tabs.count))
            // Today is drawn from its shape, so a tab the shape has never heard of would be
            // a row nothing draws. `sync` takes it in at the end of the section — which is
            // where the strip has just put it, and outside every folder.
            syncShapes()
        }
        // Shown, the row and the selection go in one transaction: see `listSelecting`.
        if focus, Motion.listSelecting({ insert(); current = t.id; extensions.sync() }) { return t }
        Motion.list { insert() }
        if focus { current = t.id }
        extensions.sync()
        return t
    }

    /// Configure a row without publishing membership or waking a page. Bulk restores
    /// commit tabs and shapes after every saved row has been prepared.
    package func makeBlankTab(as kind: TabKind, id: UUID = UUID()) -> Tab {
        let tab = Tab(id: id, isPrivate: isPrivate, profileID: profileID)
        tab.sharedSpaceID = currentSpaceID
        wire(tab)
        tab.kind = kind
        return tab
    }

    /// Rebuild one v4 window from its own entries. This path intentionally does not merge
    /// the Space's URL lists: those describe shared Space furniture, while this snapshot
    /// describes the distinct tabs and navigation state this particular window owned.
    private func restoreSession(_ entries: [Session.Entry]) {
        // No window is mounted yet. Build the rows locally; interactive insertion would
        // rescan and publish the growing folder shapes once for every saved tab.
        var restored: [Tab] = []
        restored.reserveCapacity(entries.count)
        var today: [(url: URL, tab: Tab)] = []
        var pinned: [(url: URL, tab: Tab)] = []
        // Preserve the first live object for an identity, within this profile only.
        // Looking it up separately for each row repeatedly scanned the whole session.
        var sharedByID: [UUID: Tab] = [:]
        let savedPins = isPrivate || isLittle ? nil
            : TabStore.savedShape(space: currentSpaceID, profileID: profileID)
        let unnamed = savedPins?.inLiveFolders ?? []
        if sharesTabs {
            for peer in TabStore.all where peer !== self && peer.sharesTabs && peer.profileID == profileID {
                for tab in peer.everyTab where sharedByID[tab.id] == nil { sharedByID[tab.id] = tab }
            }
        }
        for entry in entries {
            guard let id = entry.id.flatMap(UUID.init(uuidString:)),
                  let url = URL(string: entry.url), let kind = entry.kind else { continue }
            if let shared = sharedByID[id] {
                restored.append(shared)
                if kind == .today { today.append((url, shared)) }
                if kind == .pinned { pinned.append((entry.home.flatMap(URL.init(string:)) ?? url, shared)) }
                continue
            }
            let tab = Tab(id: id, isPrivate: isPrivate, profileID: profileID)
            tab.sharedSpaceID = currentSpaceID
            wire(tab)
            tab.kind = kind
            restored.append(tab)
            let parked = Parked(title: entry.title ?? "",
                                state: entry.state.flatMap { Data(base64Encoded: $0) },
                                needsRecovery: entry.needsRecovery == true, lastUsed: entry.lastUsed)
            let home = entry.home.flatMap(URL.init(string:))
            tab.workspaceName = entry.customName.flatMap {
                TidyTitles.restoredName($0, at: kind == .today ? url : home ?? url, in: profileID, besides: tab)
            }
            tab.restore(url: url, home: home, parked: parked,
                        freezesName: kind != .pinned || !unnamed.contains((home ?? url).absoluteString))
            if kind == .today { today.append((url, tab)) }
            if kind == .pinned { pinned.append((entry.home.flatMap(URL.init(string:)) ?? url, tab)) }
        }
        // Its home is a page that can't come back, which the saved list can't hold.
        let homeless = Set(entries.filter { $0.kind == .favourite && $0.home == nil }.compactMap(\.id))
        restored = savedFavourites(over: restored, homeless: homeless)
        // Stable section grouping matches interactive end-of-section insertion without
        // rebuilding a growing kind array and shifting rows once per entry.
        tabs = TabKind.allCases.flatMap { kind in restored.filter { $0.kind == kind } }
        if !isPrivate && !isLittle {
            adopt(\.pins, saved: savedPins, tabs: pinned)
            applyOrder(.pinned)
            adoptTodayShape(tabs: today)
        } else {
            syncShapes()
        }
    }

    /// The favourites are the profile's, written on every edit; this window's own row may be
    /// older. iCloud or an import can change them while no window is open, and the old grid
    /// would be written (and synced) back over the change.
    private func savedFavourites(over restored: [Tab], homeless: Set<String>) -> [Tab] {
        guard !isPrivate, !isLittle,
              UserDefaults.vane.object(forKey: TabStore.defaultsKey(.favourite, profileID)) != nil else { return restored }
        var mine = restored.filter { $0.kind == .favourite }
        let ids = Set(mine.map(\.id))
        var peers = sharesTabs ? SharedTabs.favourites(for: self).filter { !ids.contains($0.id) } : []
        let grid = Spaces.favourites(for: profileID).map { url -> Tab in
            // One for one, so two favourites on the same url stay two.
            if let i = mine.firstIndex(where: { $0.pinnedURL == url }) { return mine.remove(at: i) }
            if let i = peers.firstIndex(where: { $0.pinnedURL == url }) { return peers.remove(at: i) }
            let tab = makeBlankTab(as: .favourite)
            tab.restore(url: url, home: url, parked: Parked())
            return tab
        }
        // The saved list never holds a page it can't reopen, so its absence says nothing.
        return grid + mine.filter { !TabAddress.restorable($0.pinnedURL) || homeless.contains($0.id.uuidString) } + restored.filter { $0.kind != .favourite }
    }

    /// A link from a page with no strip of its own: a Little Vane's, or a pop-up's that
    /// outlived the window it came from. An ordinary window of the same profile and privacy.
    private static func openOutside(_ url: URL, profileID: UUID, isPrivate: Bool, focus: Bool) {
        if let target = Windows.current(in: profileID, isPrivate: isPrivate) {
            target.openBeside(url, focus: focus)
            if focus { target.window?.makeKeyAndOrderFront(nil) }
        } else if isPrivate {
            Windows.open(isPrivate: true, urls: [url], focus: focus)
        } else if let profile = ProfileManager.shared.profiles.first(where: { $0.id == profileID }) {
            // Do not fall back to the globally selected profile if this one vanished.
            Windows.open(isPrivate: isPrivate, urls: [url], profile: profile, focus: focus)
        }
    }

    /// Everything a tab asks its window for. Split out of `newBlankTab` because one tab is
    /// not made here at all: a popup, whose web view WebKit builds and hands to the
    /// delegate. It needs exactly the same wiring, and a second copy of this list is how
    /// popups would quietly stop peeking, or stop opening beside, a release later.
    package func wire(_ t: Tab) {
        t.linkOpensInFloatingWindow = isLittle
        t.onNewTab = { [weak self] u in self?.newTab(u) }
        // A popup or a `target=_blank` link belongs next to the page that opened it, not at
        // the bottom of a list of thirty tabs — and it is what the user just asked for, so
        // it takes focus where a ⌘-click does not. Out of a Little Arc there is no list to
        // be beside, and a page that escaped into the sidebar is not what was clicked.
        t.onOpenBeside = { [weak self, weak t, isPrivate, profileID] u, focus in
            guard let self, TabStore.all.contains(where: { $0 === self }) else {
                Self.openOutside(u, profileID: profileID, isPrivate: isPrivate, focus: focus)
                return
            }
            if isLittle { LittleArc.open(u, isPrivate: isPrivate, profileID: profileID).active?.extensionParent = t } else { openBeside(u, focus: focus, for: t) }
        }
        t.onOpenLinkInBackground = { [weak self, isPrivate, profileID] url in
            guard let self, TabStore.all.contains(where: { $0 === self }) else {
                Self.openOutside(url, profileID: profileID, isPrivate: isPrivate, focus: false)
                return
            }
            if !isLittle {
                openBeside(url, focus: false)
                return
            }
            // A floating page has no tab strip. Prefer its Peek parent, otherwise an
            // ordinary window of exactly the same profile and privacy mode.
            let peekParent = Peek.live.flatMap { session -> TabStore? in
                guard session.store === self,
                      LinkContextWebView.acceptsDestination(
                        sourceProfile: profileID, sourcePrivate: isPrivate,
                        targetProfile: session.parent.profileID,
                        targetPrivate: session.parent.isPrivate,
                        targetIsLittle: session.parent.isLittle) else { return nil }
                return session.parent
            }
            if let peekParent { peekParent.openBeside(url, focus: false) }
            else { Self.openOutside(url, profileID: profileID, isPrivate: isPrivate, focus: false) }
        }
        t.onOpenContextLink = { [weak t, isPrivate, profileID] url, destination in
            guard let t else { return }
            switch destination {
            case .tab: t.onOpenLinkInBackground?(url)
            case .split: t.onOpenInSplit?(url)
            case .little: LittleArc.open(url, isPrivate: isPrivate, profileID: profileID)
            case .privateWindow: Windows.open(isPrivate: true, urls: [url])
            case .window:
                if isPrivate { Windows.open(isPrivate: true, urls: [url]) }
                else if let profile = ProfileManager.shared.profiles.first(where: { $0.id == profileID }) {
                    Windows.open(urls: [url], profile: profile)
                }
            }
        }
        // A Peek floats over a window with a sidebar in it. A Little Arc — or a Peek itself —
        // is already one floating page, so a link in it has nothing to float over and simply
        // navigates.
        if !isLittle {
            t.linkSplitIsFull = { [weak self, weak t] in
                guard let self, let t else { return false }
                return split(containing: t.id)?.isFull == true
            }
            t.onOpenInSplit = { [weak self, weak t] url in
                guard let self, let t else { return }
                openLinkInSplit(url, beside: t.id)
            }
            t.onPeek = { [weak self, weak t] u in
                guard let self, let t else { return }
                Peek.open(u, from: t, in: self)
            }
        }
        // `window.open` and `target=_blank`: WebKit's own web view, put in a window of
        // Vane's choosing. See Popups.swift.
        t.onPopup = { [weak self, weak t] cfg, placement, features in
            guard let self else { return nil }
            return popup(cfg, placement: placement, opener: t?.id, features: features)
        }
        // Safari's "Block and Notify". Open loads the url beside the page, as a link would;
        // a popup with no url has nothing to open, so it offers the site's Allow instead —
        // for the site that asked, whatever the tab has moved on to since. A page with no
        // site to remember an answer for gets the news and no button.
        t.onPopupBlocked = { [weak self, weak t] url, scope in
            // A hidden tab (playing media stays in the window) doesn't raise one over the tab on screen.
            guard let self, let t, t.existingWeb?.isOutOfSight != true else { return }
            let site = scope.flatMap { Files.pillLabel(URL(string: $0.origin)) } ?? "this page"
            var action: (title: String, run: @MainActor () -> Void)?
            if let url, ["http", "https"].contains(url.scheme?.lowercased()) {
                action = ("Open", { [weak t] in t?.onOpenBeside?(url, true) })
            } else if let scope {
                let tabID = t.id
                action = ("Allow", {
                    SitePermissions.set(scope: scope, type: .popups, answer: true, tabID: tabID)
                    SiteChanges.shared.bump()
                })
            }
            Toasts.show("Pop-up blocked", icon: .symbol("nosign"), spoken: "Blocked a pop-up from \(site)", action: action, in: self, replacingCurrent: false, raisedByPage: true)
        }
        // `window.close()`. Deferred a turn: WebKit is inside this web view's own delegate
        // call, and closing the tab drops the view — freeing it under the frame that is
        // still running is how a page that closes itself becomes a crash report.
        t.onClose = { [weak self, weak t] in
            guard let self, let t else { return }
            let id = t.id
            Task { @MainActor [weak self] in self?.closedByScript(id) }
        }
    }

    /// Close a tab — or, for a favourite, close its *page*: the tile stays, parked back at
    /// its home url, and only Unpin ever takes it out of the grid. Closing the last tab
    /// leaves an empty window, not no window: the sidebar stays and the page area shows the
    /// glass, the way Arc's does.
    /// ⌘W, and what the auto-archive sweep does: remember the page so it can be brought
    /// back from the Library, then close it. A favourite or a pinned tab is written down
    /// already and stays exactly where it is — `close` parks it — so nothing is archived
    /// for it either; that is the whole difference between the sections.
    ///
    /// `asPane` is a caller that knows this tab is a pane even when `splits` no longer says
    /// so — see `closeSplit`, which takes a whole split down one tab at a time and so asks
    /// for the last one after the split has already collapsed under it.
    /// Asks first if the page has unsaved work; see `LeavePrompt`.
    func archive(_ id: Tab.ID, asPane: Bool = false) {
        leaving(everyTab.filter { $0.id == id && closingDrops($0, asPane: asPane) }) { [weak self] in
            self?.archiveNow(id, asPane: asPane)
        }
    }

    func archiveNow(_ id: Tab.ID, asPane: Bool = false) {
        guard !isTabLocked(id) else { return }
        // Not only the strip: the auto-archive sweep reaches a Space this window is keeping
        // alive behind the one it is showing, and a day-old tab in one is a day old.
        let stashed = space(stashing: id)
        guard let tab = everyTab.first(where: { $0.id == id }) else { return }
        addToArchive(tab, space: stashed ?? currentSpaceID)
        // `close` works on the strip, and a stashed tab is not on it.
        if let stashed {
            SharedTabs.remove(id, from: self)
            stashes[stashed]?.remove(id)?.tearDown()
            writeStash(stashed)
        }
        else { close(id, asPane: asPane) }
    }

    /// The Space it was in and whether it was a Little Arc go down with it, so the Library can
    /// put it back where it came from and filter on where it came from.
    func addToArchive(_ tab: Tab, space: UUID?) {
        guard tab.kind == .today, !isPrivate, let u = tab.currentURL, TabAddress.restorable(u) else { return }
        Archive.shared(for: profileID).add(url: u, title: TidyTitles.title(for: tab), space: space, littleArc: isLittle)
    }

    /// A row in the Library's Archived Tabs list, clicked: open it again and take it out of
    /// the archive, because it is not archived any more. Arc v1.17: it goes back to the
    /// Space it was archived from, not to whichever Space this window happens to be showing.
    /// `closed` is the page as ⌘W left it, for the Undo that still has it: see `reopen`.
    @discardableResult
    func unarchive(_ entry: Archive.Entry, closed: ClosedTabs.Entry? = nil) -> Tab? {
        Archive.shared(for: profileID).remove(entry.id)
        guard let u = URL(string: entry.url) else { return nil }
        // A private window, a Little Arc, or a window that is in no Space has no Space to go
        // back to — and switching one that is in none would tear its Today tabs down without
        // anywhere to have saved them. The page simply opens here.
        guard !isPrivate, !isLittle, currentSpaceID != nil else { return reopen(u, closed: closed) }
        if let target = Library.restoreTarget(entry, spaces: spaces.map(\.id), current: currentSpaceID),
           target != currentSpaceID, let space = spaces.first(where: { $0.id == target }) {
            switchTo(space: space)
        }
        return reopen(u, closed: closed)
    }

    /// `newTabFromApp`, with the back/forward list of the tab that just closed on the page. A
    /// page of Vane's own has none, and `Entry.reopen` would show one already open instead.
    func reopen(_ url: URL, closed: ClosedTabs.Entry?) -> Tab? {
        guard let closed, VanePage(url) == nil else { return newTabFromApp(url) }
        return closed.reopen(in: self)
    }

    /// Whether a tab that is going leaves its url behind on the ⇧⌘T stack.
    ///
    /// Three kinds of close leave no trace, for three different reasons. A favourite or a
    /// pinned tab is not closed at all — it is parked in place — so there is nothing to
    /// reopen. A private tab is never written down anywhere. And a popup that called
    /// `window.close()` on itself is the last frame of an OAuth flow: offering the user
    /// Reopen Closed Tab on a sign-in window they never chose to open would hand them back
    /// a dead redirect url. Pure, so `selfcheck --pure` can prove all three.
    package nonisolated static func remembersClosed(keep: Bool, byScript: Bool, isPrivate: Bool,
                                            moving: Bool = false) -> Bool {
        !keep && !byScript && !isPrivate && !moving
    }

    /// Put a row back on the page it stands for, and say whether it moved. The page it
    /// wandered to goes, and so does that wander's back/forward list — that is what makes
    /// this a *reset* rather than an unload, and it is why the `Parked` handed over carries
    /// no state. `suspend` first, and only then park: a park with a live web view still on
    /// the old page would leave `currentURL` reading that page. `suspend` declines a tab
    /// that is already parked, which is exactly the row this is most often called for.
    ///
    /// False for every row that has nowhere to go — a Today tab, one pinned while it was
    /// still blank, one already at home — which is the "park in place" every row did before.
    ///
    /// Pinned rows and favourites are shared objects: a window still showing this one gets
    /// its home page loaded rather than a blank card.
    @discardableResult
    func sendHome(_ tab: Tab) -> Bool {
        guard let home = TabStore.goesHome(home: tab.homeURL, at: tab.currentURL) else { return false }
        tab.suspend()
        tab.park(url: home, Parked(title: TabStore.homeTitle(
            known: tab.history.title(for: home), url: home)))
        if shownInAnotherWindow(tab.id) { tab.resume() }
        return true
    }

    /// Whether another window has this tab on screen, in any pane.
    func shownInAnotherWindow(_ id: Tab.ID) -> Bool {
        TabStore.all.contains { $0 !== self && $0.onScreenTabs.contains { $0.id == id } }
    }

    /// The return arrow a wandered row wears where its favicon goes: the same trip the ×
    /// takes at its middle step, asked for on its own. A row nowhere to go back to is left
    /// alone, which is what `sendHome` answering false means.
    ///
    /// The row you are *looking at* is loaded again rather than left parked: `sendHome`
    /// parks, and the window only resumes a tab it is handed (see `current`'s didSet), so a
    /// go-home click on the tab on screen would otherwise trade the page for a blank card.
    /// Every pane of a split is on screen, not just the active one — `onScreenTabs` is what
    /// the card is actually drawing.
    /// Command-click separates the away URL into Today while keeping the original pin
    /// and its folder in place. Capture that URL before `sendHome` replaces it.
    func goHome(_ id: Tab.ID, separating: Bool = false) {
        leaving([id]) { [weak self] in self?.goHomeNow(id, separating: separating) }
    }

    private func goHomeNow(_ id: Tab.ID, separating: Bool) {
        guard let tab = tabs.first(where: { $0.id == id }),
              !separating || (tab.kind == .pinned && !isTabLocked(id)) else { return }
        let away = separating ? tab.currentURL : nil
        guard sendHome(tab) else { return }
        if let away {
            newTabBeside(id).goFromApp(away)
            axAnnounce("Separated into Today tabs.")
        } else {
            if onScreenTabs.contains(where: { $0.id == id }) { tab.resume() }
            axAnnounce("Back on the pinned page.")
        }
    }

    /// `byScript` is a popup dismissing itself — see `closedByScript`. Everything else about
    /// the close is the same; only the trace it leaves differs.
    ///
    /// `asPane` is the caller insisting this is a pane close whatever `splits` currently says
    /// — see `closeSplit` and `TabRowGlyph.isPane`.
    /// `moving`: the page is not closing but leaving for somewhere else (another Space),
    /// so there is nothing for Reopen Closed Tab to bring back.
    /// `handing`: it leaves with its page, for whoever this gives it to. See `SharedTabs.hand`.
    package func close(_ id: Tab.ID, byScript: Bool = false, asPane: Bool = false, moving: Bool = false,
                       handing: ((Tab) -> Void)? = nil) {
        Motion.animate(Look.tabClose) {
            sidebarObservation.withCompletedChanges {
                closeNow(id, byScript: byScript, asPane: asPane, moving: moving || handing != nil, handing: handing)
            }
        }
    }

    private func closeNow(_ id: Tab.ID, byScript: Bool, asPane: Bool, moving: Bool, handing: ((Tab) -> Void)?) {
        SharedTabs.flush()
        guard !isTabLocked(id), let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        // The page closed had the keyboard and is gone before the next one is up, so nothing
        // hands it on by itself.
        let shown = current == id
        defer { if shown { focusPage() } }
        let tab = tabs[i]
        // A pinned row's × — and ⌘W on it — is a two-step, and this is the one place that
        // decides which step it is: the page goes first, the pin only after that. See
        // `TabRowGlyph`, which draws exactly this decision.
        //
        // A pane is asked first and is never a two-step: closing a pane is closing a *pane*,
        // whatever section the tab behind it is in, so it falls through to `dropPane` below.
        // Without that, ⌃⇧−, the split row's ×, its "Close Pane" action and Remove Split all
        // unloaded or unpinned a pinned pane and left it on screen — a split you could not
        // get out of.
        //
        // The two pinned cases return here rather than falling through on purpose, and that
        // is also the fix for the × that felt slow on a pinned tab: the old path kept the tab
        // and then reassigned `current` to the most recently used Today tab, and `current`'s
        // didSet *resumes* whatever it lands on — so one click on a pinned row's × swapped
        // the window's web view, woke a suspended tab and reloaded its page, all on the main
        // actor before the click returned. Handing over only to a page that is already open
        // wakes nothing.
        //
        // `tab.suspended` alone, and not "or it has no url": `resume` hands the web view a
        // load and clears `parkedURL` before `WKWebView.url` has caught up with it, so for
        // the width of that gap a tab that is very much alive has no url to show — and a ×
        // pressed right after clicking a parked pinned row read that as "nothing left to
        // unload" and took the pin off in one click.
        let asPaneClose = TabRowGlyph.isPane(inSplit: split(containing: id) != nil, forced: asPane)
        // A pinned tab outlives its close, but ads allowed once do not. Moving Space is no close.
        if handing == nil, !asPaneClose, !shownInAnotherWindow(id) { tab.adsAllowedOnceHost = nil }
        switch TabRowGlyph.decide(kind: tab.kind, suspended: tab.suspended,
                                  pane: asPaneClose, atHome: tab.atHome) {
        case .close:
            // The grid follows the same rule as the Pinned rows: a favourite's × parks the
            // tile back on the page it was favourited at rather than wherever it was left.
            // Not for a pane — a pane's × closes the pane — and it still falls through, so
            // the window hands over to a Today tab and the tile stops showing, which is
            // what closing a favourite has always done.
            // One already at home has nowhere to be sent, but closing still unloads it —
            // otherwise its audio or video keeps playing behind the tab you moved to.
            // Not while another window is showing it: favourite tiles are shared objects.
            if tab.stays, !asPaneClose, !sendHome(tab), !shownInAnotherWindow(id) { tab.suspend() }
        case .unload:
            // Both parking in place and sending home close the page being shown. Hand over
            // to the most recent tab whose page is still up: nothing is woken, and the
            // column is bare only when no other page is open.
            defer {
                if current == id { current = openHandover(excluding: id) }
                dropFoldedSelection()   // its row may have gone into a closed folder
            }
            // Arc's rule: a pinned row remembers the url it was pinned at, and this press
            // puts it back there. It is the middle step of three — page → home → unpin.
            if sendHome(tab) { return }
            // At home already, and another window is reading it: this window moves on.
            if shownInAnotherWindow(id) { return }
            tab.suspend()
            // `suspend` parks a *page*, and a pinned row that has never been given one has
            // none to park — a press that did nothing at all would be worse than the second
            // step arriving early, so it takes the pin off instead. But "no page to park" is
            // also true for the width of the resume gap, where the tab has a page on its way
            // in, and unpinning *that* loses the row to a press that asked to unload. See
            // `Tab.hasEverLoaded`.
            if !tab.suspended,
               TabRowGlyph.unpinsWithNothingParked(hasEverLoaded: tab.hasEverLoaded) {
                unpin(id)
            }
            return
        case .unpin:
            unpin(id)
            return
        }
        let reachable = Set(accessibleTabs.map(\.id))
        let outcome = TabStore.closing(i, kinds: tabs.map(\.kind), lastActive: tabs.map(\.lastActive),
                                       locked: Set(tabs.indices.filter { !reachable.contains(tabs[$0].id) }))
        // A favourite or a pinned tab is the same tab, only moved into its section: closing
        // it leaves it exactly as it is, and only Unfavourite/Unpin ever takes it out.
        // Nothing is "closed", so nothing is pushed for Reopen Closed Tab either.
        if !outcome.keep {
            if isPrivate { SitePermissions.forgetPrivate(tabID: id); ExternalApps.forgetPrivate(tabID: id); DevicesHooks.forgetPrivate(id) }
            if TabStore.remembersClosed(keep: outcome.keep, byScript: byScript,
                                        isPrivate: isPrivate, moving: moving) { ClosedTabs.push(tab) }
            SharedTabs.remove(id, from: self)
            if handing == nil { tab.tearDown() }
            _ = tabs.remove(at: i)
            if handing == nil { TabAudio.forget(id) } // else the maps grow by one per tab ever opened
            // Mutating @Published values also publishes when the mutation is a
            // no-op. Closing Today must not invalidate the unchanged pinned outline.
            var remainingPins = pins
            remainingPins.remove(tab: id.uuidString) // Pinned keeps empty folders.
            if remainingPins != pins { pins = remainingPins }
            // Publish Today's completed removal and pruning together, so observers
            // never lay out an intermediate empty folder on the close input event.
            var remainingToday = todayShape
            remainingToday.remove(tab: id.uuidString)
            remainingToday.removeEmptyFolders()
            if remainingToday != todayShape { todayShape = remainingToday }
            if let handing {
                handing(tab)
            } else {
                MediaState.shared.forget(id)
                // Closing GitHub's consent page by hand is abandoning the sign-in: the next
                // "New Live Folder…" starts a fresh one rather than pointing at a tab that has
                // gone. A no-op for every other tab, which is nearly all of them — and
                // `existing`, not `shared`: a closing tab is no reason to make a live folders
                // instance for a profile that never signed in.
                LiveFoldersHooks.forgetAuthTab(profileID, id)
            }
        }
        if renamingTab == id { renamingTab = nil }
        // A selection may only ever name tabs that exist: one closed under it — by ⌘W, by a
        // bulk archive, by the auto-archive sweep — drops out of it here rather than
        // lingering as an id no row will ever be drawn for.
        var remainingSelection = selection
        remainingSelection.keep(tabs.map(\.id))
        if remainingSelection != selection { selection = remainingSelection }
        extensions.sync()
        // A split loses a pane with the tab, and a split down to one pane is a plain tab
        // again. Its remaining pane is a better answer than "the neighbouring row": the user
        // is looking at the rest of the split, not at the list.
        let pane = dropPane(id)
        if current == id { current = pane ?? unlocked(outcome.next.flatMap { staying(from: $0) }) ?? (outcome.keep ? nil : openPinHandover) }
    }

    /// What closing the tab at `i` does, as pure index math over the strip's kinds. A
    /// favourite or a pinned tab is kept — parked in place — and a Today tab goes. `next` is
    /// what to show if the closed tab was showing, as an index into the strip *after* the
    /// close: a kept tab hands over to the most recently used Today tab, a Today tab to its
    /// neighbour — unless that neighbour is one of the kept ones, because waking a favourite
    /// over something else closing is exactly the "ones on top go away" the user complained
    /// of. A tab in a locked folder cannot be shown, so it is passed over for the next one
    /// that can. nil means the column has no Today tab to go to; see `openPinHandover`.
    static func closing(_ i: Int, kinds: [TabKind], lastActive: [Date],
                        locked: Set<Int> = []) -> (keep: Bool, next: Int?) {
        let open = kinds.indices.filter { $0 != i && kinds[$0] == .today && !locked.contains($0) }
        if kinds[i] != .today { return (true, open.max { lastActive[$0] < lastActive[$1] }) }
        // The one below it, which moves up into its place, else the one above.
        if let below = open.first(where: { $0 > i }) { return (false, below - 1) }
        return (false, open.last)
    }

    /// What a window shows once its last Today tab has gone, by ⌘W, a bulk archive or
    /// another window on the Space: the most recently used pinned tab that is still open,
    /// as Arc does. Only an open one — a parked or never-loaded pin is never woken for this,
    /// and nil leaves the column bare.
    var openPinHandover: Tab.ID? {
        TabStore.recentOpenPin(kinds: tabs.map(\.kind), lastActive: tabs.map(\.lastActive),
                               open: tabs.map(hasOpenPage)).map { tabs[$0].id }
    }

    /// What a window shows once the pinned page it was showing is unloaded: the most
    /// recently used tab, of any section, whose page is still up. Never wakes one.
    func openHandover(excluding id: Tab.ID) -> Tab.ID? {
        TabStore.recentOpen(lastActive: tabs.map(\.lastActive),
                            open: tabs.map { $0.id != id && hasOpenPage($0) }).map { tabs[$0].id }
    }

    private func hasOpenPage(_ tab: Tab) -> Bool {
        !tab.suspended && !isTabLocked(tab.id)
            && (tab.existingWeb != nil || tab.easelSession != nil || tab.vanePage != nil)
    }

    nonisolated static func recentOpenPin(kinds: [TabKind], lastActive: [Date], open: [Bool]) -> Int? {
        recentOpen(lastActive: lastActive, open: kinds.indices.map { kinds[$0] == .pinned && open[$0] })
    }

    nonisolated static func recentOpen(lastActive: [Date], open: [Bool]) -> Int? {
        open.indices.filter { open[$0] }.max { lastActive[$0] < lastActive[$1] }
    }

    package func cycle(_ delta: Int) {
        let allowed = accessibleTabs
        // Nothing on screen: the first tab forwards, the last one back.
        let at = allowed.firstIndex { $0.id == current }
        guard allowed.count > (at == nil ? 0 : 1) else { return }
        let i = at ?? (delta > 0 ? -1 : 0)
        let previousPage = activePageResponder
        current = allowed[(i + delta + allowed.count) % allowed.count].id
        focusPage(from: previousPage)
    }

    // MARK: Reorder + sections

    /// The one ordering invariant: the strip is sorted by section — every favourite ahead of
    /// every pinned tab, every pinned tab ahead of every Today tab — so each section is a
    /// contiguous run. A drag that would break it is clamped to the nearest position that
    /// doesn't. `others` is the strip's kinds with the moved tab *already removed*, and the
    /// result is an index into `others` to insert at.
    /// `nonisolated` for the same reason `pinOrder` is: it is index arithmetic over value
    /// types, and a live folder's rows landing in the wrong section is worth proving offline.
    package nonisolated static func clampedDestination(others: [TabKind], moving: TabKind, to: Int) -> Int {
        let low = others.firstIndex { $0 >= moving } ?? others.count
        let high = others.lastIndex { $0 <= moving }.map { $0 + 1 } ?? 0
        return min(max(to, low), max(low, high))
    }

    /// The strip put back in section order, as a permutation of its indices: every favourite
    /// ahead of every pinned tab, every pinned tab ahead of every Today tab, and nothing
    /// moved *within* a section. `clampedDestination` keeps that invariant one move at a
    /// time; this is what restores it after a batch that was not each clamped — Tidy's undo
    /// puts a whole strip's order back at once, and a tab the user pinned by hand while the
    /// tidy was thinking is in it with a section the saved order knows nothing about.
    ///
    /// `nonisolated`, and over kinds rather than tabs, for the same reason
    /// `clampedDestination` is: it is arithmetic, and the invariant is worth proving offline.
    nonisolated static func sectionOrder(_ kinds: [TabKind]) -> [Int] {
        // Stable by hand: `sorted(by:)` is not, and a section whose rows shuffle whenever
        // this runs would be a worse bug than the one it fixes.
        kinds.indices.sorted { kinds[$0] == kinds[$1] ? $0 < $1 : kinds[$0] < kinds[$1] }
    }

    /// The same, applied. Cheap and a no-op on a strip that is already sorted, which is
    /// every strip every other route leaves behind.
    package func normaliseSections() {
        let order = TabStore.sectionOrder(tabs.map(\.kind))
        guard order != Array(order.indices) else { return }
        tabs = order.map { tabs[$0] }
    }

    /// Move a tab into a section. It lands at the end of Favourites or Pinned — where Arc
    /// drops one — and at the head of Today, so an unpinned tab appears right under the
    /// New Tab row rather than at the bottom of a long list.
    ///
    /// It used to take a `batched` flag, for a caller moving a run of tabs at once and doing
    /// the write and the retitling itself at the end. The one caller was Tidy, which does not
    /// move tabs between sections any more — its folders are Today's — so the flag went with
    /// it rather than sitting here explaining a run that no longer happens.
    package func move(_ id: Tab.ID, to kind: TabKind) {
        // A private window keeps nothing, so it has no Favourites to put a tab in.
        guard !isTabLocked(id), !(isPrivate && kind == .favourite) else { return }
        if sharingReady { SharedTabs.flush() }
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].kind != kind else { return }
        Motion.list {
            let tab = tabs.remove(at: i)
            setKind(tab, kind)
            let dest = TabStore.clampedDestination(others: tabs.map(\.kind), moving: kind,
                                                   to: kind == .today ? 0 : tabs.count)
            tabs.insert(tab, at: dest)
        }
        syncShapes()          // a tab leaving a section leaves its folder with it
        // The strip put it at the head of Today; `sync` takes a row it has not seen at the
        // *end*, so the shape is told the same thing — at the top, and in no folder, which
        // is where an un-pinned tab and one moved in from another Space both belong.
        if kind == .today { todayShape.put(id.uuidString, at: Pins.Spot(parent: nil, index: 0)) }
        savePins()
        if kind != .today { feedback.arrived(id) }
    }

    /// ⌘D / the Favourite Tab menu item: into the grid, or back down to Today.
    package func toggleFavourite(_ id: Tab.ID) {
        guard let t = tabs.first(where: { $0.id == id }) else { return }
        move(id, to: t.kind == .favourite ? .today : .favourite)
    }

    /// ⌘⇧D / the Pin Tab menu item: into the Pinned list, or back down to Today.
    package func togglePinned(_ id: Tab.ID) {
        guard let t = tabs.first(where: { $0.id == id }) else { return }
        move(id, to: t.kind == .pinned ? .today : .pinned)
    }

    /// The second half of a pinned row's ×: the pin comes off and the tab drops into Today.
    ///
    /// It says so, with an Undo, because it is one click and it is the *common* click — a
    /// pinned tab comes up from disk parked (see `park`), so the state the × meets most
    /// mornings is the one that unpins rather than the one that unloads. Losing the row you
    /// arranged, its folder and its place in it to a stray press on a glyph that looks like
    /// every other × in the app is not something to find out about afterwards.
    func unpin(_ id: Tab.ID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        // Both halves of "where it was": this row's own place in the section — which folder
        // it sat in and how far down it — and the strip's order, because different parts of
        // the sidebar read each.
        //
        // One row's place, not a copy of the whole section: a snapshot of `pins` put back
        // wholesale would also take back the folder the user made, the row they dragged and
        // the folder they renamed while the toast was still up — and then write all of it to
        // disk. An undo undoes the thing it is offered for and nothing else.
        let spot = pins.spot(of: id.uuidString)
        togglePinned(id)
        Toasts.show("Unpinned", icon: .symbol("pin.slash"), action: ("Undo", { [weak self] in
            self?.repin(id, spot: spot)
        }), in: self)
    }

    /// Undo, for the toast `unpin` puts up. A no-op if the tab has gone in the meantime, and
    /// every other tab keeps its place.
    ///
    /// It does not undo the *name*: `move` re-homes the row to the page it is on now and
    /// freezes whatever it is called there, so a row that had wandered before it was unpinned
    /// comes back pinned to the wander rather than to where it started. The undo of a pin is
    /// a pin, which is exactly what the strip shows.
    private func repin(_ id: Tab.ID, spot: Pins.Spot?) {
        // Still in Today, where the unpin left it: one favourited or pinned again since the
        // toast went up is somewhere the user put it, and the undo must not take it back out.
        guard tabs.first(where: { $0.id == id })?.kind == .today else { return }
        move(id, to: .pinned)          // which also `syncShapes`, so the row exists to place
        // Back in its folder at the index it had, and nothing else in the section touched.
        // A folder that has gone in the meantime takes the row to the end of the section
        // rather than dragging a deleted folder back with it — see `Pins.put`.
        if let spot { pins.put(id.uuidString, at: spot) }
        Motion.list { applyOrder(.pinned) }
        savePins()
        axAnnounce("Pinned again.")
    }

    /// A tab has changed section, and the row it draws is asked for a name again — a page
    /// with no title of its own reads differently as a chip than as a full row.
    private func setKind(_ tab: Tab, _ kind: TabKind) {
        guard tab.kind != kind else { return }
        tab.kind = kind
        TidyHooks.refreshTitle(tab)
        extensions.setNeedsSync()   // `pinned` changed
    }

    /// One drop for the whole sidebar: `id` lands before or after `target` and takes on the
    /// target's section — onto a tile favourites it, onto a pinned row pins it, onto a Today
    /// row sends it back down — so the grid and the two lists read as one strip the user
    /// drags across.
    func drop(_ id: Tab.ID, onto target: Tab.ID, after: Bool) {
        guard !isTabLocked(id), !isTabLocked(target) else { return }
        if sharingReady { SharedTabs.flush() }
        guard id != target,
              let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == target }) else { return }
        let want = tabs[to].kind
        Motion.list {
            var ordered = tabs
            let tab = ordered.remove(at: from)
            setKind(tab, want)
            let dest = TabStore.clampedDestination(
                others: ordered.map(\.kind), moving: want,
                to: TabStore.insertionIndex(from: from, target: to, after: after))
            ordered.insert(tab, at: min(dest, ordered.count))
            tabs = ordered
            // The shape owns the visible order, so its update belongs to the same list
            // animation rather than a second, unanimated reorder after it.
            placeInShape(id, onto: target, after: after)
        }
        // Always. This used to skip the write for a drop that stayed inside Today, on the
        // grounds that nothing written down had changed; Today's order and its folders are
        // in the shape now, so a reorder there is exactly what has to be saved.
        savePins()
    }

    /// Where a tab dragged from `from` goes to sit before (or after) `target`, once its own
    /// removal has shifted everything past it up by one.
    static func insertionIndex(from: Int, target: Int, after: Bool) -> Int {
        let t = target > from ? target - 1 : target
        return after ? t + 1 : t
    }

    /// How many across the favourites grid runs, the way Arc lays it out: tiles grow to fill
    /// a row until there are enough for a square, then the rows fill up instead. 0 is the
    /// single full-width placeholder.
    static func favouriteColumns(_ count: Int) -> Int {
        switch count {
        case 0, 1: 1
        case 2, 3: count
        case 4: 2
        case 5, 6: 3
        default: 4
        }
    }

    /// Where the Favourites grid is written: UserDefaults, deliberately not session.json —
    /// the session is per-window and is rewritten by whichever window closed last, while
    /// the grid has to outlive all of them. Ceiling: one grid per profile, so favouriting
    /// in two windows at once means last writer wins.
    ///
    /// The default profile keeps the un-suffixed `pinnedTabs` key for its *favourites*: that
    /// key predates the split between Favourites and Pinned, and pointing it anywhere else
    /// would drop every existing user's grid on the floor for the sake of a tidier name.
    ///
    /// `.pinned` names the old `pinnedRows` key, which nothing writes any more: Pinned rows
    /// belong to a Space, and every browser window is in one. `ProfileManager.ensureSpaces`
    /// is the last reader — it migrates that key into the profile's first Space and deletes
    /// it. ponytail: the key name stays here rather than moving, so there is one place that
    /// says what a profile's defaults are called.
    package nonisolated static func defaultsKey(_ kind: TabKind, _ profileID: UUID) -> String {
        ProfileManager.defaultsKey(kind == .favourite ? "pinnedTabs" : "pinnedRows", profileID)
    }

    /// Web pages and profile-local Easels can return as saved tabs. Blank and file
    /// tabs remain transient.
    static func pinURL(_ current: URL?) -> String? {
        guard let current, TabAddress.restorable(current) else { return nil }
        return current.absoluteString
    }

    /// The home a row takes on when it changes section: the page it is on as it enters
    /// Favourites or Pinned — that is the url it is being pinned *at* — and none at all
    /// when it leaves for Today, where a row stands for nothing but itself. A tab pinned
    /// while it is still blank gets nil and behaves exactly as every row did before.
    package nonisolated static func home(entering kind: TabKind, at: URL?) -> URL? {
        kind == .today ? nil : at
    }

    /// Is some other row still standing for this page? The frozen names are the profile's,
    /// not the window's: the same page can be pinned in two Spaces, or in two windows, so an
    /// unpin over here must not take the name off a row over there. A stashed Space's rows
    /// count — they are every bit as pinned, they are only not on screen — and a private
    /// row never does, because it never wrote a name down in the first place.
    ///
    /// `besides` is the row doing the unpinning: its `kind` has already changed by the time
    /// this is asked, but it is still in the strip.
    static func stands(for home: URL, in profileID: UUID, besides tab: Tab) -> Bool {
        all.contains { store in
            store.profileID == profileID && store.everyTab.contains {
                $0 !== tab && $0.stays && !$0.isPrivate && $0.homeURL == home
            }
        }
    }

    /// What a favourite or a pinned row is written down as — see `Tab.pinnedURL`, and the
    /// two callers that must agree, `savePins` and `saveCurrentSpace`.
    nonisolated static func pinned(home: URL?, at: URL?) -> URL? { home ?? at }

    /// How one tab is filed in the per-space sidecar: the key, and the state to put under
    /// it. Keyed by `pinned(home:at:)` — the url the Space's lists, the favourites grid,
    /// `restorePins` and both `move`s all name a row by, and so the only url a rebuild has
    /// to look one up under. A row that has wandered off its home is filed under that home
    /// carrying the page its state actually came from; one on its home says nothing about
    /// where it is, because the key is the page.
    ///
    /// nil for a row there is nothing to file: one with no page at all, and one on a page
    /// that is not restorable — a dropped `file://` PDF remains transient.
    ///
    /// Pure, so `selfcheck --pure` can drive it with no tab in the room: it is the write
    /// half of the round trip `restore(_:as:parked:)` reads, and the two drifting apart is
    /// a rebuilt Space full of rows named after their host.
    package nonisolated static func sidecarEntry(page: URL?, home: URL?,
                                         snapshot: Parked) -> (key: String, parked: Parked)? {
        guard let page, TabAddress.restorable(page),
              let key = pinned(home: home, at: page),
              TabAddress.restorable(key) else { return nil }
        return (key.absoluteString, key == page ? snapshot : snapshot.on(page))
    }

    /// Where a favourite or a pinned row's × leaves it: the page it was pinned at, or nil
    /// for "park in place", which is what every row did before and what a row with no home
    /// still does. A row whose whereabouts are unknown — the gap between `resume` handing
    /// the view a load and `WKWebView.url` catching up, where `currentURL` is nil — has not
    /// wandered anywhere as far as anyone can tell, and is left exactly where it is.
    ///
    /// Pure, so `selfcheck --pure` can drive it with no tab: it is the same rule the glyph
    /// (`Tab.atHome` → `TabRowGlyph.decide`) and `close` both read, and those two drifting
    /// apart is a row whose × does not do what it says.
    nonisolated static func goesHome(home: URL?, at: URL?) -> URL? {
        guard let home, let at, home != at else { return nil }
        return home
    }

    /// What a row says once it has been sent home. The page it wandered to has gone, so its
    /// title has too — leaving "Some Article" on a row that is now google.com is a row
    /// lying about where it goes. History's last title for the page is the honest answer,
    /// and its host is the fallback for a page this profile has never been to.
    package nonisolated static func homeTitle(known: String?, url: URL) -> String {
        if let known, !known.isEmpty { return known }
        return url.host ?? url.absoluteString
    }

    /// What a row that comes up parked is called. The saved title first, then what history
    /// calls the page, then the host — but a placeholder is never a title: the old rebuild
    /// named rows after their host, that name was saved back as if it were real, and every
    /// launch since restored it faithfully. A host label or "New Tab" in either source is
    /// read as "nothing known", so the row falls through to the next source and, failing
    /// that, is a host label the page replaces the moment it loads — rather than one that
    /// is written down again.
    package nonisolated static func parkedTitle(saved: String, remembered: String?, url: URL) -> String {
        if TidyTitles.realTitle(saved, at: url) { return saved }
        if let remembered, TidyTitles.realTitle(remembered, at: url) { return remembered }
        return homeTitle(known: nil, url: url)
    }

    /// A favourite or a pinned tab that navigated is still itself, now pointing where it
    /// went.
    ///
    /// ponytail: `tabs`, not `everyTab`, and finding nothing is the right answer. `savePins`
    /// writes the Pinned rows of the Space the window is *showing*; a pinned page navigating
    /// inside a Space kept alive behind it would have its new url written into the wrong
    /// Space's list. Its rows were written on the way out and the live tab comes back on the
    /// page it actually reached, so the only cost is a stale url on disk until that Space is
    /// on screen again.
    static func savePins(owning tab: Tab) {
        all.first { $0.tabs.contains { $0 === tab } }?.savePins()
    }

    /// Makes the page a pinned row is on now the page it stands for, so the row goes back to
    /// this page instead of the old one. Titles follow the same rule as pinning does.
    func replacePinnedURL(_ id: Tab.ID) {
        guard let tab = tabs.first(where: { $0.id == id }), tab.kind == .pinned,
              let current = tab.currentURL, TabAddress.restorable(current), tab.homeURL != current else { return }
        let old = tab.homeURL
        if let old, !isPrivate, !TabStore.stands(for: old, in: profileID, besides: tab) {
            TidyTitles.recordPinnedName(nil, for: old, in: profileID)
        }
        tab.replaceHome(with: current)
        if !isPrivate, !tab.displayingNavigationError, TidyTitles.realTitle(tab.title, at: current) {
            TidyTitles.recordPinnedName(tab.title, for: current, in: profileID)
        }
        savePins()
    }

    package func savePins() {
        // A Little Arc holds no favourites and no pinned rows; writing its empty lists down
        // would erase the profile's.
        guard !isPrivate, !isLittle else { return }
        guard pinSaves.held == 0 else { pinSaves.wanted = true; return }
        saveShape()          // the folders around the urls; see Folders.swift
        // `pinnedURL`, not `currentURL`: what is written down is the page the row stands
        // for. A pinned row browsed away from its page used to write the page it wandered
        // to into the Space, so the next launch came up on it — see `Tab.homeURL`.
        // `saveShape` (Folders.swift) names the folder shape's rows by the same expression,
        // which is what lets `pinOrder` put a wandered row back in its folder.
        func urls(_ kind: TabKind) -> [String] {
            tabs.filter { $0.kind == kind }.compactMap { TabStore.pinURL($0.pinnedURL) }
        }
        let favourites = urls(.favourite), pinned = urls(.pinned)
        // Arc: the only thing Spaces share is Favourites. The grid belongs to the profile and
        // is written there from every window; the Pinned rows belong to the Space this window
        // is showing — and it is always showing one, so there is no profile-level fallback.
        UserDefaults.vaneState.set(favourites, forKey: TabStore.defaultsKey(.favourite, profileID))
        guard let id = currentSpaceID, var space = spaces.first(where: { $0.id == id })
        else { return }
        space.pinnedURLs = []          // migrated out; see Spaces.favourites
        space.pinnedTabURLs = pinned.compactMap(URL.init(string:))
        if space.layout != nil {
            space.layout = workspaceLayout()
            space.tabURLs = space.layout!.tabs.filter { $0.kind == .today }.map(\.savedURL)
        }
        // Folder disclosure is already saved in the shape above. Publishing an identical
        // Space here invalidates the entire browser while its new rows are animating in.
        // Layout-backed Spaces still persist their changed folder state through this path.
        if ProfileManager.shared.spaces(for: profileID).first(where: { $0.id == id }) != space {
            ProfileManager.shared.updateSpace(space)
        }
    }

    // MARK: Spaces

    /// Every space in this store's profile. A space belongs to exactly one profile, so this
    /// is the complete list *this store* can ever show — what a Space is saved into, what its
    /// stash is checked against, and what "its last Space" means are all about this profile.
    package var spaces: [Space] {
        isPrivate ? [] : fold(preview: ProfileManager.shared.spaces(for: profileID))
    }

    /// Every space of every profile, in one list: Arc's sidebar strip, which runs across
    /// profiles rather than stopping at this window's own. See `Spaces.strip`.
    ///
    /// The strip is what the user can *walk to* — the swipe, ⌥⌘←/→, ⌃1…9, the footer dots,
    /// the Spaces menu and the command bar's Space rows all read this — and it is not
    /// interchangeable with `spaces` above: arriving at a Space another profile owns moves
    /// the window to that profile in place rather than showing its tabs here. See
    /// `switchTo(space:)` and `Windows.hop`.
    package var strip: [Space] {
        guard !isPrivate else { return [] }
        return fold(preview: ProfileManager.shared.allSpaces)
    }

    /// A list off the disk with the theme editor's unsaved frame put back over it, so a drag
    /// repaints without writing `spaces.json` sixty times a second. See `previewSpace`.
    private func fold(preview list: [Space]) -> [Space] {
        guard let live = previewSpace, let i = list.firstIndex(where: { $0.id == live.id })
        else { return list }
        var all = list
        all[i] = live
        return all
    }

    /// The space this window is showing. Answers from `previewSpace` without touching the
    /// disk at all when that is the one being asked for, which is what lets the theme
    /// editor repaint the window on every frame of a drag for free.
    package var currentSpace: Space? {
        if let live = previewSpace, live.id == currentSpaceID { return live }
        return spaces.first { $0.id == currentSpaceID }
    }

    package var chromeSpace: Space? { isLittle ? littleDestinationSpace : currentSpace }

    /// A space being edited right now and not yet written down. The theme editor puts every
    /// frame of a drag here so the window's ground follows the fingers, and writes the space
    /// once when they leave: spaces.json is not a place to put sixty frames a second, and
    /// the slider this replaced wrote it on every tick.
    ///
    /// ponytail: an override, not a cache — `spaces` still reads the file, so a space another
    /// window changed still shows up on the next redraw. Ceiling: while a drag is live, a
    /// redraw of the footer dots decodes the file once, which is what it always did.
    @Published package var previewSpace: Space?

    /// Bumped whenever a space's name, icon or theme changes. `spaces` reads the file every
    /// time, so without a published counter nothing in the sidebar would know to redraw.
    @Published package private(set) var spaceRevision = 0

    /// The space whose inline editor is open in the sidebar's footer, if any. Arc's `+`
    /// makes the Space first and lets you name it in place; this is what says so.
    @Published var editingSpace: UUID?

    @Published var workspaceSheet: WorkspaceSheetRequest?

    /// The space whose name is a text field in the header row right now. Double-clicking the
    /// name and "Rename Space…" both set it; Arc renames in place rather than in a dialog.
    @Published package var renamingSpace: UUID?

    /// Which way the strip should slide on the next switch: +1 for a later Space (contents
    /// come in from the right), -1 for an earlier one. Arc slides in the direction of travel.
    @Published private(set) var spaceDirection = 1

    /// How far sideways the Space-owned sidebar sections are being held right now, in points;
    /// 0 when nothing is happening. A two-finger swipe writes the fingers' travel here and the
    /// sidebar reads it, which is what makes the strip follow the fingers instead of waiting
    /// for them to finish. See `Spaces.Swipe`.
    package let spaceGesture = SpaceGesture()
    /// The Space whose footer icon contains `point`, in window coordinates.
    func spaceFooterTarget(at point: CGPoint) -> Space? {
        guard let window, let id = SpaceFooterTargets.space(at: point, in: window) else { return nil }
        return swipeStrip.first { $0.id == id }
    }
    package var spaceDrag: CGFloat {
        get { spaceGesture.nativeDrag ?? spaceGesture.drag }
        set {
            spaceGesture.nativeDrag = nil
            // A zero target starts the return spring; retain the grid's motion mode
            // until that animation completes.
            if newValue != 0 {
                let neighbour = swipeNeighbour(for: newValue)
                spaceGesture.neighbour = neighbour
                spaceGesture.previewDirection = newValue < 0 ? 1 : -1
                let moves = neighbour.map { $0.profileID != profileID } ?? false
                if moves != spaceGesture.travelsFavorites { spaceGesture.travelsFavorites = moves }
            }
            if newValue != spaceGesture.drag { spaceGesture.drag = newValue }
        }
    }

    /// True from the moment a Space swipe claims the strip until its spring has settled.
    ///
    /// Remains true across the landing's Space change, so the sidebar cannot play a second
    /// transition after the preview has already slid into place.
    package var spaceSwiping: Bool {
        get { spaceGesture.swiping }
        set {
            guard newValue != spaceGesture.swiping else { return }
            if newValue {
                spaceGesture.strip = strip
                if let origin = swipeSpace { spaceGesture.outgoing = swipePreview(in: origin) }
            }
            spaceGesture.swiping = newValue
            if !newValue {
                spaceGesture.nativeDrag = nil
                spaceGesture.strip = nil
                spaceGesture.neighbour = nil
                spaceGesture.previewDirection = 0
                spaceGesture.previews.removeAll()
                spaceGesture.outgoing = nil
                if spaceGesture.travelsFavorites { spaceGesture.travelsFavorites = false }
            }
        }
    }

    /// Presentation uses one consistent strip throughout a swipe, without disk reads
    /// on each frame. Switching still revalidates the destination against disk.
    package var swipeStrip: [Space] { spaceGesture.strip ?? strip }
    package var swipeSpace: Space? {
        if let live = previewSpace, live.id == currentSpaceID { return live }
        return swipeStrip.first { $0.id == currentSpaceID }
    }
    /// Pull-to-create progress, 0…2: the ring fills first, then its centre.
    /// Releasing a full, sustained pull opens the Create a Space form.
    package var spacePull: CGFloat {
        get { spaceGesture.pull }
        set { if newValue != spaceGesture.pull { spaceGesture.pull = newValue } }
    }
    /// The Create a Space form is standing in for the sidebar's sections.
    @Published package var creatingSpace = false

    /// The footer menu and a completed pull past the last Space enter the same form.
    /// Opening it does not create a Space or leave the current one.
    func beginCreatingSpace() {
        guard !isPrivate, !isLittle else { return }
        palette = nil
        editingSpace = nil
        Motion.space(Look.spaceSlide) {
            // Native row hosts may synchronously flush the window while the row
            // observer publishes. Let them see the assigned form state, rather
            // than retaining the old sidebar during @Published's will-set.
            sidebarObservation.withCompletedChanges {
                creatingSpace = true
                // Keep the pulled strip until the form owns its replacement.
                // Resetting first exposes the resting sidebar before insertion.
                spaceGesture.monitor.prepareForCreation(in: self)
            }
        }
    }

    /// The form's Cancel, and ⎋: the sections come back.
    package func cancelCreatingSpace() {
        sidebarObservation.withCompletedChanges {
            creatingSpace = false        // the sidebar animates the swap itself
        }
    }

    /// The form's Create button. The Space is switched into here whichever profile it was
    /// made in: the strip runs across profiles, so one made in another is simply somewhere
    /// else along it and this window walks there in place. `switchTo` is what hops — see
    /// `Windows.hop` — so no second window opens for that profile any more.
    package func createSpace(named name: String, in profile: Profile, colorHex: String?) {
        guard !isPrivate, !isLittle else { return }
        creatingSpace = false
        var space = ProfileManager.shared.createSpace(name: name, in: profile.id)
        if let colorHex {
            Spaces.setThemeColors([colorHex], on: &space)
            _ = ProfileManager.shared.updateSpace(space)
        }
        switchTo(space: space)             // saves the outgoing Space itself
        rememberSpace()
        // After the switch, and not always in `self`: a hop parks this store and the toast
        // belongs in the sidebar the user is now looking at.
        Toasts.show("Space created", icon: .symbol("plus.square"), in: Windows.current ?? self)
    }

    /// Same thing a `spaceRevision` bump does, for the code outside `update(space:)` that
    /// edits `spaces.json` directly — a move, a reorder, a delete.
    package func spacesChanged() { spaceRevision += 1 }

    /// Sign of the move from the current Space to `space` along the sidebar's strip — which
    /// runs across every profile, so a step into the next profile's first Space still slides
    /// forwards rather than reading as a jump back.
    private func direction(to space: Space) -> Int {
        Spaces.direction(from: currentSpaceID, to: space.id, in: strip.map(\.id))
    }

    /// Drag the footer dots or a Manage Spaces card: one Space moves along the global strip,
    /// so it can pass one from another profile. Only the order changes. Which profile a
    /// Space belongs to is never touched here; that is still "Set Profile".
    func reorderSpaces(from: Int, to: Int) {
        ProfileManager.shared.reorderSpace(from: from, to: to)
        spacesChanged()
    }

    /// The one way the chrome edits a space: save it, tell the views, and re-apply the look.
    package func update(space: Space) {
        // Whatever a drag was previewing has just been written down, or superseded.
        if previewSpace?.id == space.id { previewSpace = nil }
        // Every caller edits the look or the name off a copy taken when its editor opened.
        // The tabs are the stored record's: tabs opened, closed or synced since then stay.
        // A Space deleted or moved to another profile meanwhile is not written back.
        guard let stored = ProfileManager.shared.spaces(for: space.profileID).first(where: { $0.id == space.id })
        else { spaceRevision += 1; applySpaceAppearance(); return }
        var space = space
        space.tabURLs = stored.tabURLs
        space.pinnedURLs = stored.pinnedURLs
        space.pinnedTabURLs = stored.pinnedTabURLs
        space.layout = stored.layout
        ProfileManager.shared.updateSpace(space)
        spaceRevision += 1
        applySpaceAppearance()
        // Another window in this Space repaints on the save, but light or dark is set on it.
        for other in TabStore.all where other !== self && other.currentSpaceID == space.id {
            other.applySpaceAppearance()
        }
    }

    /// A space can pin its window to light or dark; nil inherits the browser
    /// appearance, which follows the system by default.
    /// `arriving` is a Space the window is about to show.
    package func applySpaceAppearance(of arriving: Space? = nil) {
        window?.appearance = pinnedAppearance(of: arriving ?? chromeSpace)
    }

    func pinnedAppearance(of space: Space?) -> NSAppearance? {
        switch isPrivate ? "dark" : space?.appearance {
        case "light": NSAppearance(named: .aqua)
        case "dark":  NSAppearance(named: .darkAqua)
        default:      nil
        }
    }

    /// Write the open tabs back into whichever space this window is showing. No-op when the
    /// window is not in a space, and never for a private window — nothing private is written.
    /// A Little Arc is neither in a Space nor holding the profile's favourites, and writing
    /// its one tab down as both would empty the grid and the Space it was opened from.
    @discardableResult
    package func saveCurrentSpace() -> Bool {
        SharedTabs.flush()
        // What is on screen is in use now, not when it was selected, and this writes that
        // clock down. Every way out of a Space comes through here: a switch, a profile hop,
        // a closed window, a quit. Not `lastActive`: an autosave is not a visit, and ⌃⇥ goes
        // by those.
        if !isParked { onScreenTabs.forEach { $0.lastQuiet = max($0.lastQuiet, Tab.usedNow) } }
        guard !isPrivate, !isLittle,
              let id = currentSpaceID, var space = spaces.first(where: { $0.id == id })
        else { return true }
        // `pinnedURL` — the same expression `savePins` writes, and it has to be: these two
        // write the same two lists, the Space fingerprint is taken off what they leave on
        // disk, and a fingerprint that moves on its own tears the Space down on the way
        // back in. A Today tab has no home, so for those it is `currentURL` exactly as
        // before. See `Tab.homeURL`.
        func urls(_ keep: (Tab) -> Bool) -> [URL] {
            tabs.filter(keep).compactMap(\.pinnedURL).filter { TabAddress.restorable($0) }
        }
        space.tabURLs = urls { $0.kind == .today }
        space.pinnedURLs = []              // Favourites are the profile's; see `savePins`
        space.pinnedTabURLs = urls { $0.kind == .pinned }
        saveShape()                        // and the folders those urls are arranged in
        if space.layout != nil { space.layout = workspaceLayout() }
        let savedSpace = ProfileManager.shared.updateSpace(space)
        UserDefaults.vaneState.set(urls { $0.kind == .favourite }.map(\.absoluteString),
                                   forKey: TabStore.defaultsKey(.favourite, profileID))
        // Scroll position and back/forward list, in a sidecar — `Space` is another file's
        // Codable struct and is not mine to widen. One entry per tab, keyed by `pinnedURL`
        // exactly as the two lists above are: that is the url the rebuild hands `restore`,
        // the url the favourites grid and `restorePins` look a row up by, and the url both
        // `move`s file one under. Nobody looks a row up by the page it has wandered to, so
        // nothing is filed there. See `TabStore.sidecarEntry` for the rule itself.
        //
        // A wandered row is filed under its home carrying the page it was actually on, and
        // `restore` parks it there. Deliberate: the × is what sends a wandered row home (see
        // `Tab.homeURL`), and a Space switch is not a ×. The stash path hands the same tab
        // back on the page it was reading, and the rebuild is meant to be indistinguishable
        // from it. Before the page travelled with the state there was nothing under the home
        // at all, so `park` fell back to `homeTitle` — the page's host when history has never
        // had a title for it: the "github.com" a pinned row turned into. And the rebuild is
        // not a rare path — a Space this window has not shown yet has no stash to come back
        // from, so *every* first switch into one runs it, as does a launch with no session
        // file.
        //
        // Two rows genuinely sharing a url — the same page open twice — are indistinguishable
        // in a file keyed by url, and the last one written wins, with the later of the two
        // clocks (see `file`). That was as true before this
        // field existed; re-keying by row identity instead would mean a migration and a new
        // id on disk, for a file whose one job is url → state.
        var parked: [String: Parked] = [:]
        for t in tabs {
            guard let e = TabStore.sidecarEntry(page: t.currentURL, home: t.homeURL,
                                                snapshot: t.snapshot) else { continue }
            parked.file(e)
        }
        let savedState = Suspension.SpaceState.enqueueSave(parked, space: id, profileID: profileID, in: Store.directory)
        // And which tab the Space is being left on, so switching back lands on it rather
        // than on whatever is first. Written here rather than in `switchTo` so the swipe
        // commit, the Spaces menu, ⌥⌘←/→ and ⌃1–9 all get it — every one of them saves
        // first. Only a restorable tab is worth coming back to (see `Spaces.rememberTab`), and
        // never a favourite: the grid is the profile's, so every Space would remember the
        // same tile and land on it. See `Spaces.landing`.
        // `pinnedURL`, and the same in `landing(in:)`: a Space rebuilt from disk brings a
        // wandered row up on its wander, still standing for its home, and the home is what
        // every list — this one included — names it by.
        let leftOn = active.flatMap { $0.kind == .favourite ? nil : $0.pinnedURL }
        Spaces.rememberTab(leftOn.flatMap {
            TabAddress.restorable($0) ? $0.absoluteString : nil
        }, in: id)
        if savedSpace { SharedTabs.didSave(space: id, from: self) }
        return savedSpace && savedState
    }

    /// The Spaces this window has been in and is keeping alive behind the one it is showing,
    /// by Space id. See `Stash`.
    package var stashes: [UUID: Stash] = [:]

    /// Every tab this window is holding: the strip, plus the Spaces kept alive behind it.
    ///
    /// The idle-suspension and auto-archive sweeps run over this rather than over `tabs` — a
    /// stashed page is still one of the user's pages, and a stash no sweep could see would be
    /// the one place in the app where a tab is never unloaded and never archived. The media
    /// tray reads it too, because a page you swiped away from carries on playing.
    ///
    /// Everything else stays on `tabs` and is meant to: the tab switcher, ⌘1–9, the command
    /// bar, the extension host and `saveCurrentSpace` are all about the strip in front of the
    /// user, and a Space that is not being shown has no rows in it.
    package var everyTab: [Tab] { tabs + stashes.values.flatMap(\.tabs) }

    /// A Space can keep loading and navigating after it leaves the visible strip. Before a
    /// cross-profile move releases that stash, write its live tabs and folder shapes to the
    /// old profile, where the transfer reads them. A stash whose fingerprint changed under
    /// another window is already superseded by disk and must not overwrite that edit.
    /// `background`: queued like an autosave, for a caller that does not read it back off disk.
    package func saveStashedSpace(_ id: UUID, background: Bool = false) -> Bool {
        guard let stash = stashes[id] else { return true }
        guard stash.fingerprint == fingerprint(of: id) else { return true }
        guard var space = spaces.first(where: { $0.id == id }) else { return false }
        func urls(_ kind: TabKind) -> [URL] {
            stash.tabs.filter { $0.kind == kind }.compactMap(\.pinnedURL)
                .filter { TabAddress.restorable($0) }
        }
        space.tabURLs = urls(.today)
        space.pinnedTabURLs = urls(.pinned)
        if space.layout != nil {
            space.layout = Self.workspaceLayout(tabs: stash.tabs, pins: stash.pins, today: stash.todayShape,
                splits: stash.splits, selected: stash.current, profile: profileID)
        }
        var parked: [String: Parked] = [:]
        for tab in stash.tabs {
            guard let entry = TabStore.sidecarEntry(page: tab.currentURL, home: tab.homeURL,
                                                    snapshot: tab.snapshot) else { continue }
            parked.file(entry)
        }
        let saved = background
            ? Suspension.SpaceState.enqueueSave(parked, space: id, profileID: profileID, in: Store.directory)
            : Suspension.SpaceState.save(parked, space: id, profileID: profileID, in: Store.directory)
        guard saved, ProfileManager.shared.updateSpace(space) else { return false }
        TabStore.saveShape(stash.pins, from: stash.tabs, kind: .pinned,
                           space: id, profileID: profileID, ownsSection: true)
        TabStore.saveShape(stash.todayShape, from: stash.tabs, kind: .today,
                           space: id, profileID: profileID, ownsSection: true)
        TabStore.saveSplits(stash.splits, of: stash.tabs, space: id, profileID: profileID)
        let selected = stash.tabs.first { $0.id == stash.current }?.pinnedURL
        Spaces.rememberTab(selected.flatMap {
            TabAddress.restorable($0) ? $0.absoluteString : nil
        }, in: id)
        restamp(id, from: stash.fingerprint)
        return true
    }

    /// The record was written from these stashes: each that matched it still does, and its
    /// live pages are kept when the window comes back to it.
    private func restamp(_ id: UUID, from before: SpaceFingerprint?) {
        let after = fingerprint(of: id)
        for store in TabStore.all where store.profileID == profileID && store.stashes[id]?.fingerprint == before {
            store.stashes[id]?.fingerprint = after
        }
    }

    /// After tabs left a Space this window keeps behind the one it shows: its record on disk
    /// goes with them, or they would be back at the next launch.
    func writeStash(_ id: UUID) { _ = saveStashedSpace(id, background: true) }

    /// A tab can go on playing in a Space behind this one, whose record still has the clock it
    /// was left with. Written again with the session, or a relaunch would archive the tab for
    /// the hours it was heard.
    func saveStashesInUse() {
        for (id, stash) in stashes where stash.tabs.contains(where: { $0.lastUsed > stash.saved }) {
            stashes[id]?.saved = .now
            writeStash(id)
        }
    }

    package func saveStashedSpaceAsync(_ id: UUID) async -> Bool {
        guard let stash = stashes[id] else { return true }
        guard stash.fingerprint == fingerprint(of: id) else { return true }
        guard let original = ProfileManager.shared.spaces(for: profileID).first(where: { $0.id == id }) else { return false }
        // A stash holds live Tab objects. Capture values, not their references, so a
        // hidden navigation/reload or changed opaque state during IO cannot be released
        // after transferring the older address and document snapshot.
        struct PageCapture: Equatable {
            let id: UUID
            package let kind: TabKind
            let page: URL?
            package let home: URL?
            let saved: URL?
            let document: UUID
            package let snapshot: Parked
        }
        @MainActor func capture(_ tabs: [Tab]) -> [PageCapture] {
            tabs.map { PageCapture(id: $0.id, kind: $0.kind, page: $0.currentURL,
                home: $0.homeURL, saved: $0.pinnedURL, document: $0.readingDocumentGeneration,
                snapshot: $0.snapshot) }
        }
        let capturedPages = capture(stash.tabs)
        var space = original
        func urls(_ kind: TabKind) -> [URL] {
            capturedPages.filter { $0.kind == kind }.compactMap(\.saved)
                .filter { TabAddress.restorable($0) }
        }
        space.tabURLs = urls(.today)
        space.pinnedTabURLs = urls(.pinned)
        if space.layout != nil {
            space.layout = Self.workspaceLayout(tabs: stash.tabs, pins: stash.pins, today: stash.todayShape,
                splits: stash.splits, selected: stash.current, profile: profileID)
        }
        var parked: [String: Parked] = [:]
        for tab in capturedPages {
            guard let entry = TabStore.sidecarEntry(page: tab.page, home: tab.home,
                                                    snapshot: tab.snapshot) else { continue }
            parked.file(entry)
        }
        let staged = await Suspension.SpaceState.stageSave(parked, space: id, profileID: profileID, in: Store.directory)
        guard staged.succeeded,
              let current = stashes[id], current.fingerprint == stash.fingerprint,
              capture(current.tabs) == capturedPages, current.pins == stash.pins,
              current.todayShape == stash.todayShape, current.splits == stash.splits, current.current == stash.current,
              fingerprint(of: id) == stash.fingerprint,
              var latest = ProfileManager.shared.spaces(for: profileID).first(where: { $0.id == id }),
              latest.layout == original.layout else {
            if let change = staged.change { _ = await Suspension.SpaceState.repair(change) }
            return false
        }
        // Tabs and layout belong to this captured stash. Rebase only those fields onto
        // the latest Space so a rename or appearance edit made during IO survives.
        latest.tabURLs = space.tabURLs
        latest.pinnedTabURLs = space.pinnedTabURLs
        latest.layout = space.layout
        guard ProfileManager.shared.updateSpace(latest) else {
            if let change = staged.change { _ = await Suspension.SpaceState.repair(change) }
            return false
        }
        TabStore.saveShape(stash.pins, from: stash.tabs, kind: .pinned,
                           space: id, profileID: profileID, ownsSection: true)
        TabStore.saveShape(stash.todayShape, from: stash.tabs, kind: .today,
                           space: id, profileID: profileID, ownsSection: true)
        TabStore.saveSplits(stash.splits, of: stash.tabs, space: id, profileID: profileID)
        let selected = stash.tabs.first { $0.id == stash.current }?.pinnedURL
        Spaces.rememberTab(selected.flatMap {
            TabAddress.restorable($0) ? $0.absoluteString : nil
        }, in: id)
        restamp(id, from: stash.fingerprint)
        return true
    }

    /// Which Space this window is keeping `id` alive for, if it is not on the strip.
    package func space(stashing id: Tab.ID) -> UUID? {
        stashes.first { $0.value.tabs.contains { $0.id == id } }?.key
    }

    /// Show a tab: select it, and go to its Space first if it is one this window is keeping
    /// alive behind the one on screen. The media tray is the only thing that can name a tab
    /// the window is not showing — the page still playing in the Space you swiped off.
    func reveal(_ id: Tab.ID) {
        if let held = space(stashing: id), let space = spaces.first(where: { $0.id == held }) {
            switchTo(space: space)
        }
        // The stash does not always survive the switch: a Space something else edited while
        // it was away is rebuilt from disk and this tab was torn down on the way. Naming a
        // tab the strip does not have leaves a window drawing nothing, so it lands where the
        // switch itself would have.
        current = TabStore.revealed(id, strip: tabs.map(\.id),
                                    landing: currentSpaceID.flatMap(landing(in:)))
    }

    /// Which row `reveal` ends on. Pure, so `selfcheck --pure` can prove the fallback without
    /// a Space to edit out from under a stash.
    package nonisolated static func revealed<T: Equatable>(_ id: T, strip: [T], landing: T?) -> T? {
        strip.contains(id) ? id : landing
    }

    /// Let a Space's kept-alive tabs go: the pages down, the stash gone. Never touches the
    /// strip — this is only ever about a Space the window is not showing.
    func drop(stash id: UUID) {
        if let removed = stashes.removeValue(forKey: id) {
            SharedTabs.release(removed.tabs, excluding: self)
        }
    }

    /// Every one of them, because the window itself is going. See `windowWillClose`.
    func dropStashes() {
        let removed = stashes.values.flatMap(\.tabs)
        stashes.removeAll()
        SharedTabs.release(removed, excluding: self)
    }

    /// A Space has been deleted, so no window may keep its pages alive behind a strip that
    /// can never show them again. See `Spaces.delete`, the one place a Space goes.
    package static func forgetStashes(space: UUID, profileID: UUID) {
        for store in TabStore.all where store.profileID == profileID { store.drop(stash: space) }
    }

    /// What is on disk for `space` this moment, as one string: both url lists and both folder
    /// shapes, bytes and all. Any edit at all moves it on, which is exactly the question a
    /// stash has to answer on the way back in.
    ///
    /// Pure, so `selfcheck --pure` can prove the rule with no Space to write.
    /// The values themselves, not a string built from them: taking one copies nothing, and
    /// only a comparison reads the bytes. A Space switch takes two before its slide starts.
    package nonisolated static func fingerprint(tabURLs: [URL], pinnedTabURLs: [URL],
                                        shapes: [Data?]) -> SpaceFingerprint {
        SpaceFingerprint(tabURLs: tabURLs, pinnedTabURLs: pinnedTabURLs, shapes: shapes)
    }

    /// The same, read off this profile's disk. A Space that is not there at all — deleted, or
    /// another profile's — fingerprints as an empty one, which no stash with anything in it
    /// can match.
    package func fingerprint(of id: UUID) -> SpaceFingerprint {
        let space = spaces.first { $0.id == id }
        return TabStore.fingerprint(tabURLs: space?.tabURLs ?? [],
                                    pinnedTabURLs: space?.pinnedTabURLs ?? [],
                                    shapes: TabStore.shapeData(space: id, profileID: profileID))
    }

    /// The tab showing a Space lands on: the one it was left on, else the ladder down through
    /// the first Today tab and the first pinned row in `Spaces.landing`.
    private func landing(in space: UUID) -> Tab.ID? {
        Spaces.landing(on: tabs.map { ($0.pinnedURL?.absoluteString, $0.kind) },
                       last: Spaces.lastTab(in: space)).map { tabs[$0].id }
    }

    /// Save the outgoing space, then show the incoming one. A window shows one space at a
    /// time, and keeps the ones behind it alive: leaving parks the strip in a `Stash` and
    /// coming back puts the same loaded tabs straight back, so a Space no longer reloads
    /// every page the first time you click one.
    ///
    /// The rebuild from disk is still here and is what runs whenever the stash cannot be
    /// trusted — nothing kept for this Space, or something edited the Space from elsewhere
    /// while it was away. Then each tab's interactionState comes back out of the sidecar, so
    /// even a rebuild lands on the same page, scroll offset and back/forward list, and only
    /// the tab that becomes current actually loads.
    package func switchTo(space requested: Space) {
        // Native row hosts can flush synchronously during restoration. Publish
        // their rendering bridge only after the destination's entire outline and
        // selection are assigned; snapshot/protection revocation stays immediate.
        let leaving = currentSpaceID
        let watched = onScreenTabs
        PerformanceLog.measure(.spaceSwitch, if: { currentSpaceID != leaving }) {
            sidebarObservation.withCompletedChanges {
                switchSpace(to: requested)
            }
        }
        if currentSpaceID != leaving { Habits.switched(self, to: currentSpaceID) }
        // A video being watched pops out here too. `current`'s didSet looks for the tab it is
        // leaving in the strip, and a Space's tabs are out of it before the selection moves.
        if currentSpaceID != leaving {
            for tab in watched where tab.existingWeb != nil && !tabs.contains(where: { $0 === tab }) {
                PictureInPicture.enterIfPlaying(tab)
            }
        }
        // Today tabs that came back from disk had no `Tab` for the sweep to find until now.
        // Due ones go as the Space opens, not up to a minute into using it.
        if currentSpaceID != leaving { Archive.sweep([self]) }
    }

    private func switchSpace(to requested: Space) {
        // Gestures and menus may hold an older Space value while another window edits it.
        guard let space = ProfileManager.shared.spaces(for: requested.profileID)
            .first(where: { $0.id == requested.id }) else { return }
        // A Little Arc is in no Space and has no strip to rebuild — switching one would throw
        // the page away and leave an empty window claiming to be in a Space. Every route into
        // here is shared with the browser window (the palette's Space rows, ⌃1–9, ⌥⌘←/→, the
        // Spaces menu, the swipe), so the refusal belongs here rather than at each of them.
        // A private window is spaceless the way Arc's incognito is: letting one switch would
        // put a Space's tabs in a window that writes nothing back, and claim in the footer
        // to be showing a Space it can never save.
        guard !isLittle, !isPrivate, space.id != currentSpaceID else { return }
        // A rename ends with the Space on screen, or its field is back, holding the keyboard,
        // the next time this Space is.
        renamingSpace = nil
        // A Space's profileID is the only link to its profile, and a store still never shows
        // another profile's tabs — everything it is built out of is that profile's. But the
        // strip runs across profiles, so a Space over the boundary is somewhere this *window*
        // can go: the hop parks this store and brings that profile's forward in the same
        // window, and that store does the switch with its own stash. See `Windows.hop`.
        guard space.profileID == profileID else {
            Peek.leaves(self) { [weak self] in if let self { Windows.hop(self, to: space) } }
            return
        }
        saveCurrentSpace()
        // Tabs opened while a profile has no Spaces join the first Space it enters.
        // Keep their objects, folders and selection through the ordinary incoming rebuild.
        let loose = currentSpaceID == nil
            ? Stash(tabs: tabs.filter { $0.kind != .favourite }, pins: pins,
                    todayShape: todayShape, splits: splits, current: current, fingerprint: nil)
            : nil
        sharingReady = false
        defer {
            sharingReady = true
            SharedTabs.synchronize(from: self)
            SharedTabs.refreshPresentation()
        }
        // Which way the strip slides. Set before the switch so the sidebar's transition and
        // the tint cross-fade are already pointing the right way when the list changes.
        spaceDirection = direction(to: space)
        // Not close(): that pushes onto the reopen stack and closes the window on the last tab.
        // Favourites are the profile's, not the Space's, so their tabs stay exactly as they
        // are — Arc's grid does not so much as blink when you swipe between Spaces.
        let leaving = Stash.leaving(tabs.map { (id: $0, kind: $0.kind) })
        // The `current` didSet stamps the tab you leave behind *within* a Space; leaving the
        // Space itself goes around it. Without this the page you were reading, and every pane
        // beside it, would be stashed carrying an idle clock that started when it was first
        // selected, and the next sweep could unload it minutes after you swiped away.
        let onScreen = Set([current].compactMap { $0 } + (activeSplit?.tabs ?? []))
        for tab in leaving where onScreen.contains(tab.id) { tab.lastActive = .now }
        if let id = currentSpaceID, spaces.contains(where: { $0.id == id }) {
            // A split of the Space's own tabs travels whole — nothing is leaving it, the
            // whole thing is being put away. One with a favourite in it is not the Space's
            // to keep: the tile stays behind in the grid, so that pane leaves its split the
            // way a closing tab does. Otherwise `splits` would keep ids of tabs the strip no
            // longer has, and a split holding a favourite would draw one pane and a divider
            // into nothing.
            let mine = Set(leaving.map(\.id))
            let travelling = splits.filter { $0.tabs.allSatisfy(mine.contains) }
            for tab in leaving where !travelling.contains(where: { $0.contains(tab.id) }) {
                dropPane(tab.id)
            }
            splits.removeAll { travelling.contains($0) }
            drop(stash: id)             // an older stash for the same Space, superseded
            stashes[id] = Stash(tabs: leaving, pins: pins, todayShape: todayShape,
                                splits: travelling,
                                // Never a favourite: the grid is the profile's, so every
                                // Space would come back on the same tile. See `landing`.
                                current: tabs.first { $0.id == current && $0.kind != .favourite }?.id,
                                fingerprint: fingerprint(of: id))
        } else {
            // A Space that is not on disk any more — deleted from another window, or the
            // stale one `resolveStaleSpace` is walking out of — has nothing to come back
            // from and nothing to check a stash against, so its pages simply go.
            if loose == nil {
                for tab in leaving { dropPane(tab.id) }
                SharedTabs.release(leaving, excluding: self)
            } else {
                splits = []
            }
        }
        tabs.removeAll { $0.kind != .favourite }
        // The one place tabs leave the strip without `close` — and so without
        // `selection.keep`. A selection left pointing at the Space we just walked out of
        // names rows that are not there: ⌘W finds none of them and quietly does nothing,
        // and the bulk menu counts tabs the window no longer has.
        selection.clear()
        currentSpaceID = space.id
        applySpaceAppearance()          // the new space may be pinned to light or dark
        if let shared = SharedTabs.state(for: self, space: space.id) {
            let remembered = stashes[space.id]
            drop(stash: space.id)
            tabs = tabs.filter { $0.kind == .favourite } + shared.tabs
            pins = shared.pins
            todayShape = shared.todayShape
            splits += shared.splits.map { split in
                let focus = remembered?.splits.first { Set($0.tabs) == Set(split.tabs) }?.activeTab
                return focus.map { split.focusing($0) } ?? split
            }
            current = remembered?.current.flatMap { id in shared.tabs.contains { $0.id == id } ? id : nil }
                ?? shared.current ?? landing(in: space.id)
        } else if let kept = stashes[space.id], kept.fingerprint == fingerprint(of: space.id) {
            // Nothing has edited this Space since we walked out of it, so the tabs we walked
            // out with are still what it is: the same objects, still loaded, in the same
            // order, with their folders, their splits and the row they were left on.
            stashes.removeValue(forKey: space.id)
            tabs = Stash.entering(tabs.map { (id: $0, kind: $0.kind) }, stashed: kept.tabs)
            pins = kept.pins
            todayShape = kept.todayShape
            splits += kept.splits
            current = kept.current ?? landing(in: space.id)
        } else {
            // Somebody else edited the Space: a Library edit, a pin made on another Mac. Start
            // again from disk, around the pages still open in it.
            let left = stashes.removeValue(forKey: space.id), open = left?.tabs ?? []
            defer { SharedTabs.release(open) }  // the ones the edit took out
            let parked = Suspension.SpaceState.load(space: space.id, profileID: profileID, in: Store.directory)
            if !restoreWorkspaceLayout(space, parked: parked, reusing: open) {
                restorePins(urls: space.pinnedTabURLs ?? [], parked: parked, reusing: open)
                let restored = restore(space.tabURLs, as: .today, parked: parked, reusing: open)
                let ids = Set(tabs.map(\.id))
                if let left { splits += left.splits.filter { $0.tabs.allSatisfy(ids.contains) } }
                else { restoreSplits(in: space.id) }
                adoptTodayShape(tabs: zip(space.tabURLs, restored).map { (url: $0, tab: $1) })
                // Arc lands on the tab this Space was left on; `Spaces.landing` is the ladder down
                // to the first Today tab, the first pinned row, and finally an empty pill.
                current = landing(in: space.id)
            }
        }
        if let loose {
            let existing = Set(tabs.map(\.id))
            tabs += loose.tabs.filter { !existing.contains($0.id) }
            let pinEntries = Set(pins.entries.map(\.id))
            pins.entries += loose.pins.entries.filter { !pinEntries.contains($0.id) }
            let todayEntries = Set(todayShape.entries.map(\.id))
            todayShape.entries += loose.todayShape.entries.filter { !todayEntries.contains($0.id) }
            let incomingSplits = splits
            splits += loose.splits.filter { split in !incomingSplits.contains { $0.tabs == split.tabs } }
            if let selected = loose.current, tabs.contains(where: { $0.id == selected }) { current = selected }
            normaliseSections()
            syncShapes()
            if !saveCurrentSpace() { Toasts.show("Couldn’t save Space", kind: .error, in: self) }
        }
        // Only when the landing found nothing at all. A Space of pinned rows and no Today
        // tabs lands on a row, and the command bar over the page it just opened would be a
        // bar nobody asked for.
        // Keep an existing bar open when a sidebar swipe lands in an empty Space.
        if current == nil, palette == nil { openPalette(.newTab) }
        rememberSpace()
        extensions.sync()
    }

    /// A Space deleted from another window, from Settings or from the Library leaves this
    /// window pointing at one that is not on disk. Switch to a survivor, or clear the
    /// deleted Space's tabs and let the profile remain without any Spaces.
    package func resolveStaleSpace() {
        guard !isPrivate, !isLittle,
              !spaces.contains(where: { $0.id == currentSpaceID }) else { return }
        previewSpace = nil
        if let first = spaces.first { switchTo(space: first); return }
        guard currentSpaceID != nil else { return }
        sharingReady = false
        defer {
            sharingReady = true
            SharedTabs.synchronize(from: self)
            SharedTabs.refreshPresentation()
        }
        let leaving = tabs.filter { $0.kind != .favourite }
        for tab in leaving { dropPane(tab.id) }
        tabs.removeAll { $0.kind != .favourite }
        SharedTabs.release(leaving, excluding: self)
        selection.clear()
        current = nil
        currentSpaceID = nil
        editingSpace = nil
        renamingSpace = nil
        pins = Pins()
        todayShape = Pins()
        applySpaceAppearance()
        rememberSpace()
        openPalette(.newTab)
        extensions.sync()
    }

    /// ⌥⌘→ / ⌥⌘←: the next or previous space along the strip, wrapping round. The strip runs
    /// across profiles, so the step past this profile's last Space is the next profile's
    /// first, and taking it moves the window there. One Space in the whole app (or none) has
    /// nowhere to go, and does nothing.
    package func cycleSpace(_ delta: Int) {
        let list = strip
        guard list.count > 1, let i = list.firstIndex(where: { $0.id == currentSpaceID })
        else { return }
        selectSpace(list[(i + delta + list.count) % list.count])
    }

    /// Keyboard, menu and palette switches take the footer's native slide when it is
    /// exactly equivalent to `switchTo`: the SwiftUI fallback transition re-lays out both
    /// sidebars every frame, a 600 ms main-thread stall with 40 tabs a Space, against about
    /// 100 ms for the captured-pixel slide. Within a profile, with the sidebar on screen
    /// and nothing travelling, `select` commits before it returns, as `switchTo` does.
    /// Anything else keeps `switchTo`: a profile hop stays synchronous, and a hidden
    /// sidebar or an open Library has nothing to slide. A slide or swipe still under way is retired
    /// first, so a press during one commits at once and can itself take the slide.
    package func selectSpace(_ space: Space) {
        if space.id != currentSpaceID { spaceGesture.monitor.yieldToCommandSwitch(in: self) }
        if space.id != currentSpaceID, !Motion.spaceReduced {
            (window as? VaneWindow)?.deferKeyViewLoop(through: Motion.keyViewLoopDeferral + 0.15)
        }
        let host = window?.contentView as? BrowserWindowHost
        guard space.profileID == profileID, space.id != currentSpaceID, host != nil,
              host?.spaceSlide == nil, !spaceSwiping, spaceGesture.sectionsView != nil,
              sidebarShown || sidebarPeeking, !libraryOpen, !creatingSpace, palette == nil,
              !Motion.spaceReduced
        else { switchTo(space: space); return }
        spaceGesture.monitor.select(space, in: self)
    }

    /// ⌃1…⌃9. Literally space N *of the strip*, unlike ⌘9 which means "the last tab": Arc
    /// numbers spaces and there is no ninth space to be the last one. Numbered across
    /// profiles, because the strip is what the numbers are drawn on.
    package func switchTo(spaceNumber n: Int) {
        let list = strip
        guard list.indices.contains(n - 1) else { return }
        selectSpace(list[n - 1])
    }

    /// The Library panel in this window, opened from the footer, ⇧⌘L, or an edge swipe.
    /// Kept in `windowChrome` rather than `@Published`: a toggle redraws only the views
    /// that read it instead of every view observing the store.
    package var libraryOpen: Bool {
        get { windowChrome.libraryOpen }
        set {
            let oldValue = windowChrome.libraryOpen
            windowChrome.libraryOpenPublisher.send(newValue)
            windowChrome.libraryOpen = newValue
            librarySwipeMonitor.cancelPendingActivation(toward: libraryOpen)
            if libraryOpen != oldValue { librarySidebarCover.follow(self) }
        }
    }
    /// What `$libraryOpen` was: the current value on subscription, then every set, sent
    /// before the store changes.
    var libraryOpenPublisher: AnyPublisher<Bool, Never> { windowChrome.libraryOpenPublisher.eraseToAnyPublisher() }
    let windowChrome = WindowChrome()
    /// The sidebar's disabled state, which follows `libraryOpen` once an animated slide has landed.
    let librarySidebarCover = LibrarySidebarCover()
    /// Only the navigation layout observes per-sample gesture updates.
    let libraryGesture = LibraryGesture()
    var librarySwipeProgress: CGFloat? {
        get { libraryGesture.progress }
        set {
            if libraryGesture.progress != newValue { libraryGesture.progress = newValue }
        }
    }
    /// Shared by the window and sidebar event monitors so Library gets first refusal
    /// on its gestures regardless of AppKit's local-monitor ordering.
    package let librarySwipeMonitor = LibrarySwipeMonitor()

    /// Create a space in this window's profile and move this window into it, leaving the
    /// tabs that are already open behind in the Space they belong to — Arc's new Space is
    /// empty. Returns nil for a private window, which has no profile storage to write to.
    /// `name` defaults to Arc's placeholder because Arc's `+` does not ask: the Space appears
    /// straight away and the name field is already focused inside it. See `NewSpaceButton`.
    @discardableResult
    package func newSpace(named name: String = "New Space") -> Space? {
        // Nor a Little Arc: it would make the Space and then move itself into it, taking the
        // page with it and leaving the browser window none the wiser.
        guard !isPrivate, !isLittle else { return nil }
        saveCurrentSpace()
        let space = ProfileManager.shared.createSpace(name: name, in: profileID)
        spaceDirection = 1                 // a new Space is always the last one
        // Switching into it is what empties the strip; moving `currentSpaceID` by hand would
        // have written this window's open tabs into the new Space as well as leaving them in
        // the old one, so they showed up in both. There is no second branch for a window
        // outside every Space any more — an ordinary window is always in one.
        switchTo(space: space)
        palette = nil                      // the editor is the thing to look at, not the bar
        rememberSpace()
        editingSpace = space.id            // opens the inline name/icon/colour editor
        Toasts.show("Space created", icon: .symbol("plus.square"), in: self)
        return spaces.first { $0.id == space.id } ?? space
    }
}

/// Window state observed per property. `TabStore` publishes to every view that observes
/// it, so a Library toggle used to re-evaluate the whole window; views read this through
/// the store's forwarding properties and SwiftUI tracks just those reads.
@MainActor @Observable final class WindowChrome {
    var libraryOpen = false
    var sidebarShown = true
    var sidebarPeeking = false
    var sidebarFloatingChrome = false
    var palette: PaletteMode?
    @ObservationIgnored let libraryOpenPublisher = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored let palettePublisher = CurrentValueSubject<PaletteMode?, Never>(nil)
}

/// A tab's high-frequency page state, observed only by the views that draw it.
@MainActor @Observable final class TabPageActivity {
    var progress = 0.0
    var hoveredLink: StatusBar.Hover?
}

/// What is on disk for a Space; see `TabStore.fingerprint(tabURLs:pinnedTabURLs:shapes:)`.
package struct SpaceFingerprint: Equatable, Sendable {
    let tabURLs: [URL]
    let pinnedTabURLs: [URL]
    let shapes: [Data?]
    var isEmpty: Bool { tabURLs.isEmpty && pinnedTabURLs.isEmpty && shapes.allSatisfy { $0 == nil } }
    /// By value (URL strings and shape bytes), as strictly as the joined string it replaced.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.shapes == rhs.shapes
            && lhs.tabURLs.map(\.absoluteString) == rhs.tabURLs.map(\.absoluteString)
            && lhs.pinnedTabURLs.map(\.absoluteString) == rhs.pinnedTabURLs.map(\.absoluteString)
    }
}
