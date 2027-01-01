import AppKit
import Combine
import WebKit
import SwiftUI

/// A website-owned dialog. It owns its page, never a sidebar, Space or saved session.
/// Retain the controller until native or scripted close tears down only this web view.
@MainActor package final class WebsitePopupWindow: NSWindowController, NSWindowDelegate {
    package private(set) static var live: [WebsitePopupWindow] = []
    package let tab: Tab
    package private(set) weak var origin: TabStore?
    private let opener: Tab.ID?
    /// The page whose own `DocumentPictureInPicture` window this is.
    private(set) weak var page: Tab?
    package var isPictureInPicture: Bool { window is CallPopoutWindow }
    private var observation: AnyCancellable?
    private let location = NSTextField(labelWithString: "about:blank")

    /// Not a page's Picture in Picture: browser commands work past that one, as past a call window.
    static func owns(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return tab(in: window) != nil && !(window is CallPopoutWindow)
    }

    package static func tab(in window: NSWindow?) -> Tab? {
        guard let window else { return nil }
        return live.first { $0.window === window }?.tab
    }
    static func tab(showing page: WKWebView) -> Tab? { live.first { $0.tab.existingWeb === page }?.tab }

    /// The window of tabs, Little Vane or Peek a pop-up came from, while it is up.
    static func opener(of window: NSWindow?) -> NSWindow? {
        guard let window else { return nil }
        return live.first { $0.window === window }?.origin?.window
    }

    /// Pop-ups a now-locked tab opened (and theirs, which carry the same opener) go with it:
    /// they show its site and sit outside the folder.
    static func close(openedBy locked: Set<Tab.ID>) {
        for controller in live where controller.opener.map(locked.contains) == true { controller.window?.close() }
    }

    static func forget(profileID: UUID) {
        for controller in live.filter({ $0.tab.profileID == profileID }) {
            controller.window?.close()
        }
    }

    @discardableResult
    static func open(_ tab: Tab, origin: TabStore?, opener: Tab.ID?,
                     features: WKWindowFeatures? = nil, focus: Bool = true) -> WebsitePopupWindow {
        let controller = WebsitePopupWindow(tab: tab, origin: origin, opener: opener, features: features)
        live.append(controller)
        if focus { controller.window?.makeKeyAndOrderFront(nil) }
        else { controller.window?.orderBack(nil) }
        return controller
    }

    private init(tab: Tab, origin: TabStore?, opener: Tab.ID?, features: WKWindowFeatures?) {
        self.tab = tab
        self.origin = origin
        self.opener = opener
        // The opener's display: a sign-in pop-up belongs with the window that asked for it.
        let spot = Popup.spot
        let screen = spot.flatMap { spot in NSScreen.screens.first { $0.frame.contains(NSPoint(x: spot.x, y: spot.y - 1)) } }
            ?? (origin?.window ?? NSApp.keyWindow)?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame.size ?? NSSize(width: 1000, height: 800)
        let size = Self.contentSize(width: features?.width?.doubleValue,
                                    height: features?.height?.doubleValue, available: visible, margin: spot == nil ? 80 : 0)
        let window = WebsiteDialogWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = "Website Popup"
        super.init(window: window)
        window.delegate = self
        window.contentMinSize = NSSize(width: min(320, size.width), height: min(240, size.height))

        let content = NSView()
        window.contentView = content
        location.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        location.textColor = .secondaryLabelColor
        // Origin only, so the end that must stay in view is the registrable domain:
        // `a.example.com.b.example` loses its front, not "b.example".
        location.lineBreakMode = .byTruncatingHead
        location.isSelectable = true
        location.setAccessibilityLabel("Website address")
        let page = NSHostingView(rootView: WebsitePopupPage(tab: tab).font(Look.text))
        for view in [location, page] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            location.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            location.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            location.topAnchor.constraint(equalTo: content.topAnchor, constant: 7),
            location.heightAnchor.constraint(equalToConstant: 18),
            page.topAnchor.constraint(equalTo: location.bottomAnchor, constant: 7),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        // The tab's committed address, never WebKit's provisional url: a popup that sends
        // itself somewhere slow must not wear that site's name over its own page.
        observation = tab.$address.receive(on: RunLoop.main).sink { [weak self] address in
            self?.showLocation(URL(string: address))
        }
        if let spot, let screen { window.setFrame(Popup.frame(size: window.frame.size, at: spot, in: screen.visibleFrame), display: false) }
        else { window.center(on: screen) }
        content.layoutSubtreeIfNeeded()
        wire()
    }

    init(pictureInPicture tab: Tab, of page: Tab, in panel: CallPopoutWindow) {
        self.tab = tab
        self.page = page
        let popup = Self.live.first { $0.tab === page }   // the page may be in a website pop-up itself
        origin = popup?.origin ?? TabStore.all.first { $0.everyTab.contains { $0 === page } }
        opener = popup?.opener ?? page.id
        super.init(window: panel)
        panel.delegate = self
        let content = NSHostingView(rootView: WebsitePopupPage(tab: tab).font(Look.text))
        content.sizingOptions = []
        content.safeAreaRegions = []
        panel.mount(content)
        content.layoutSubtreeIfNeeded()
        wire()
        Self.live.append(self)
    }

    private func wire() {
        // Keep profile-scoped link actions, but replace the tab-store close/popup owners.
        origin?.wire(tab)
        // It is in no strip, so there is nothing to split with, and a Peek would open over
        // the window behind it.
        tab.onOpenInSplit = nil; tab.linkSplitIsFull = nil; tab.onPeek = nil
        tab.onPopup = { [weak self] configuration, placement, features in
            guard let self else { return nil }
            if case .tab = placement, let origin = self.origin {
                return origin.popup(configuration, placement: placement, opener: self.opener, parent: self.tab, features: features)
            }
            let child = Tab(popup: configuration, isPrivate: self.tab.isPrivate, profileID: self.tab.profileID)
            child.extensionParent = self.tab
            let controller = Self.open(child, origin: self.origin, opener: self.opener,
                                       features: features, focus: Popup.takesFocus(placement) && !Popup.quiet)
            if Popup.quiet, Popup.takesFocus(placement) { controller.window?.orderFront(nil) }
            return child.web
        }
        tab.onClose = { [weak self] in
            // Never free the page while WebKit is still in webViewDidClose.
            Task { @MainActor [weak self] in
                guard let self else { return }
                ExternalApps.dismiss(for: self.tab)   // a window with a sheet up refuses to close
                self.window?.close()   // the page's own doing: nothing to ask it about
            }
        }
    }

    package required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The page's origin; for one the site made itself, `blob:` and who made it, or `data:`.
    nonisolated static func shownAddress(_ url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased(), scheme != "about" else { return "about:blank" }
        if scheme == "blob" { return "blob:" + (URL(string: String(url.absoluteString.dropFirst(5))).flatMap(SiteBoosts.origin) ?? "") }
        return SiteBoosts.origin(url) ?? scheme + ":"
    }

    private func showLocation(_ url: URL?) {
        let address = Self.shownAddress(url)
        location.stringValue = address
        // Private: the title reaches the Window menu, Dock and Mission Control (see WindowTitle).
        window?.title = tab.isPrivate ? "Website Popup — Incognito" : address == "about:blank" ? "Website Popup" : address
    }

    /// Honor requested dimensions while keeping native close controls reachable.
    nonisolated static func contentSize(width: Double?, height: Double?, available: NSSize, margin: Double = 80) -> NSSize {
        func dimension(_ requested: Double?, fallback: Double, maximum: Double) -> Double {
            let value = requested.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? fallback
            return min(max(240, value), max(240, maximum - margin))
        }
        return NSSize(width: dimension(width, fallback: 500, maximum: available.width),
                      height: dimension(height, fallback: 600, maximum: available.height))
    }

    package func windowShouldClose(_ sender: NSWindow) -> Bool {
        LeavePrompt.clear([tab]) { [weak sender] leave in if leave { sender?.close() } }
    }

    package func windowWillClose(_ notification: Notification) {
        SitePermissionPrompt.uncoveredAt = .now
        if let frame = window?.frame { page?.pictureInPicturePlacement?.frame = frame }
        page?.lastQuiet = .now   // in use until now, as a tab that played
        observation = nil
        tab.onPopup = nil
        tab.onClose = nil
        tab.tearDown()
        window?.contentView = nil
        // NSWindow's delegate is weak; keep self alive through this callback as well.
        Task { @MainActor in Self.live.removeAll { $0 === self } }
    }
}


/// Keep authentication UI on the popup's own page without introducing a tab store.
private struct WebsitePopupPage: View {
    @ObservedObject var tab: Tab

    var body: some View {
        Group {
            if let web = tab.existingWeb {
                WebView(web: web)
                    .overlay(alignment: .top) { LoadingBar(tab: tab, onPage: true, accessible: true).padding(.top, Look.loadingInset) }
                    .overlay(alignment: .topLeading) { PasswordChooser(tab: tab) }
                    .overlay(alignment: .topTrailing) { PasswordOffer(tab: tab).padding(12) }
            } else if tab.needsRecovery {
                ToolsHooks.pageRecovery(tab)
            }
        }
    }
}

private final class WebsiteDialogWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        MainActor.assumeIsolated { AutoDownloads.note(event); PasswordChooser.handlePointer(event) }
        if event.type == .keyDown, event.keyCode == 53,
           MainActor.assumeIsolated({ PasswordChooser.dismiss(in: self) }) { return }
        super.sendEvent(event)
    }
}

extension NSWindow {
    /// `center()`, on a display of the caller's choice: a window made at the origin otherwise
    /// opens on the primary one. As AppKit does, a quarter of the free height goes above it.
    func center(on screen: NSScreen?) {
        guard let area = screen?.visibleFrame else { return center() }
        let free = area.height - frame.height
        setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.minY + (free > 0 ? free * 0.75 : free)))
    }
}
