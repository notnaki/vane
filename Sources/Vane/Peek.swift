import AppKit
import SwiftUI
import WebKit

/// Arc's Peek: a link clicked in a Favourite or a Pinned tab that leads somewhere *else*
/// opens in a floating page over the window instead of navigating the tab.
///
/// The reason is what those two sections are for. A favourite or a pinned tab is a place —
/// Gmail, Linear, the team's Notion — and it is supposed to still be on that place when you
/// come back to it tomorrow. Following a link out of one and letting it navigate turns the
/// place into a page: the tile that said "Gmail" now says "some article somebody linked",
/// and the only way back is the back button. So the link is shown *over* the window, the
/// tab stays where it was, and the user chooses: read it and press Escape, or ⌘O and keep
/// it as a real tab. A link to the same site is not that — clicking a message inside Gmail
/// is using Gmail — so same-site links navigate the way they always did.
///
/// The one thing that never happens is the tile leaving the site it is kept on. With the
/// preference off the link still does not navigate it; it opens as an ordinary Today tab,
/// and ⇧-click asks for that tab deliberately. ⇧-click in a Today tab means the opposite —
/// peek this, I am reading something — so the modifier reads as "the other one" in both
/// places rather than as "peek", and it works with the preference off either way.
///
/// ponytail: one Peek at a time, a child window rather than a sheet or an in-window overlay.
/// A child window gets a real WKWebView with its own first responder, moves with the parent
/// for free (`addChildWindow`), and is the same shape as `LittleArc` — which is why the two
/// share this file's neighbour rather than each growing their own hand-off. Ceiling: two
/// Peeks cannot be open at once; opening a second replaces the first, and the first is what
/// Reopen Last Peek brings back.
@MainActor package enum Peek {

    package struct Identity: Equatable {
        package let origin: String
        let fullURL: String
        let glyph: String
        let connection: String
    }

    /// Derived from the document on screen, never a page title or an editable address.
    static func identity(url: URL?, secureContent: Bool, trusted: Bool, failed: Bool) -> Identity {
        var site = SiteControlModel()
        site.host = url?.host(percentEncoded: true) ?? ""
        site.scheme = url?.scheme
        site.secureContent = secureContent
        site.certificateTrusted = trusted
        site.navigationFailed = failed
        var origin = URLComponents()
        origin.scheme = url?.scheme
        origin.host = url?.host(percentEncoded: true)
        origin.port = url?.port
        let label = site.host.isEmpty ? (url?.scheme.map { $0 + ":" } ?? "No page loaded")
            : (origin.url?.absoluteString ?? "No page loaded")
        return Identity(origin: label,
                        fullURL: url?.absoluteString ?? "No page loaded",
                        glyph: site.glyph, connection: site.connection)
    }

    /// Where the Settings › Links toggle is written. `Prefs.peekLinks` reads it; the pane's
    /// `@AppStorage` writes it. One spelling, so the two cannot drift.
    package static let prefKey = "peekLinks"

    // MARK: - Routing

    /// Where a clicked link opens.
    enum Open: Equatable, Sendable {
        /// The tab goes there, the way every link always has.
        case navigate
        /// It opens over the window instead, and the tab stays where it is.
        case peek
        /// It opens as an ordinary tab in the sidebar. From a favourite or a pinned tab that
        /// is a Today tab at the head of the section — see `insertionIndexBeside`.
        ///
        /// `focus` is whether to go there, and it is the reason ⌘ is in this table rather
        /// than merely absent from it: ⌘-click's tab is a background one and ⇧⌘'s is not,
        /// which is `LinkInteraction`'s rule, and a `.newTab` that always focused would
        /// have quietly changed it if this ever ran first.
        case newTab(focus: Bool)
    }

    /// The whole rule, as a pure function of the click, stated in the terms the *click* has
    /// rather than in urls, so there is one place to read the table off.
    ///
    /// The order below is the order of the guards, and each line is why it comes first:
    ///
    /// - **⌘ beats everything.** ⌘-click has meant "a tab, in the background" in every
    ///   browser since tabs existed, and a feature five months old does not get to take it.
    ///   `LinkInteraction` has already made that tab by the time this is asked in anger,
    ///   so the row is unreachable in practice — it is here because a table with a hole in
    ///   it is where the next change goes wrong, and because it has to carry ⌘'s *focus*
    ///   rule (⌘ behind, ⇧⌘ in front) rather than inventing a third one.
    /// - **⇧ is the override, and it overrides in both directions.** From a place you keep,
    ///   ⇧-click is "no, I do want this as a tab" — so it is the one gesture that gets a
    ///   cross-site link out of a pinned tab without a Peek. From a Today tab, which never
    ///   peeks on its own, it is the opposite: "show me this without leaving the page." A
    ///   modifier the user held down beats a preference they set once, so both work with the
    ///   setting off.
    /// - **The setting only governs the automatic case.** Off, a cross-site link out of a
    ///   favourite or a pinned tab still does not navigate that tab — it opens as a Today
    ///   tab. That is what the sections are *for*: the tile is supposed to still be on
    ///   Gmail tomorrow, and the toggle is about where the link goes, not about whether the
    ///   place you keep survives a click.
    /// - **A Today tab is a page you are reading, not a place you keep.** Its links
    ///   navigate, cross-site or not.
    nonisolated static func decision(kind: TabKind, sameSite: Bool, shift: Bool,
                                     command: Bool, setting: Bool) -> Open {
        if command { return .newTab(focus: shift) }
        let kept = kind != .today
        // The two tabs this feature makes are both ones the user just asked to see — ⇧ out
        // of a place you keep, or the preference off — where ⌘'s is deliberately behind
        // what you are reading. A Peek shows you the page; what replaces a Peek does too.
        if shift { return kept ? .newTab(focus: true) : .peek }
        guard kept, !sameSite else { return .navigate }
        return setting ? .peek : .newTab(focus: true)
    }

    /// The same question asked of a real click, which arrives as two urls and a modifier
    /// set. Only http(s) is ever taken out of the page: a `mailto:` or a custom scheme is
    /// the system's to open, and both of the other answers here would put it in a browser
    /// window and show an error page.
    nonisolated static func route(sourceKind: TabKind, from: URL, to: URL,
                                  modifiers: NSEvent.ModifierFlags, enabled: Bool) -> Open {
        guard let scheme = to.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return .navigate }
        return decision(kind: sourceKind, sameSite: sameSite(from, to) && !leavesSite(to),
                        shift: modifiers.contains(.shift),
                        command: modifiers.contains(.command), setting: enabled)
    }

    /// Whether two urls are the same site — the question `WKWebsiteDataRecord` answers, and
    /// the one that decides whether a link is still "inside" the place a tab is kept on.
    /// It is a comparison of hosts, not of origins: the scheme and the port are deliberately
    /// ignored, so http→https and `:8000`→`:8001` are the same site and stay in the tab.
    /// A url with no host is nobody's site, itself included.
    package nonisolated static func sameSite(_ a: URL, _ b: URL) -> Bool {
        guard let x = registrable(a), let y = registrable(b) else { return false }
        return x == y
    }

    /// A link that is on the site only in name: the address belongs to the site, but all it
    /// does is send you somewhere else. Google News is the case that matters — every headline
    /// is `news.google.com/read/…`, which forwards to the publisher — so reading the href alone
    /// called each headline a same-site link, and a pinned Google News opened them as tabs
    /// instead of in Peek. These are judged by where they are going, which is off the site.
    ///
    /// ponytail: a short list of well-known outbound paths, not a watch on redirects. A
    /// redirect is only seen after the tab has started loading, and these are the ones a
    /// kept tab actually meets. Upgrade path: peek a kept tab's same-site navigation whose
    /// first committed page is on another site.
    nonisolated static func leavesSite(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        let path = url.path(percentEncoded: true)
        switch host {
        case "news.google.com":
            return ["/read/", "/articles/", "/rss/articles/"].contains { path.hasPrefix($0) }
        case "google.com", "www.google.com":
            return path == "/url"
        default:
            return false
        }
    }

    /// The registrable domain of a url's host: `mail.example.com` → `example.com`.
    ///
    /// ponytail: the last two labels, with no public suffix list. That reads `a.co.uk` and
    /// `b.co.uk` as one site, so a link between them navigates instead of peeking — the
    /// direction that does nothing surprising, since navigating is what every browser did
    /// before this existed. Upgrade path: ship the PSL and key this on it, the way
    /// `SiteControl.covers` would also then be spelled.
    ///
    /// An address literal has no labels to trim: `127.0.0.1` is a host, not a subdomain of
    /// `0.1`, and trimming it made every port on the loopback a different site from every
    /// other. Testing for all-numeric labels catches IPv4; IPv6 arrives bracketed, with no
    /// dots to split on, and falls out of the label count.
    nonisolated static func registrable(_ url: URL) -> String? {
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        let labels = host.split(separator: ".")
        guard labels.count > 2, !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return host }
        return labels.suffix(2).joined(separator: ".")
    }

    // MARK: - The live Peek

    /// One at a time. Held here rather than on the window so ⌘O, Escape and the scrim all
    /// act on the same thing without walking AppKit's window list.
    private(set) static var live: Session?

    /// True for a store whose window is a Peek. `LittleArc.stores` asks, because a Peek is
    /// built on the same one-page store and must not be answered for by ⌘O's "hand this to
    /// a Space" or by Window ▸ Hide All Little Arc Windows.
    ///
    /// Asked of the window rather than of `live`, which is already nil through the 150ms a
    /// Peek spends springing out — long enough for the store it belongs to to look, briefly,
    /// like a Little Arc.
    static func owns(_ store: TabStore) -> Bool { store.window is PeekWindow }

    /// Everything a Peek needs to put its page back where it came from.
    @MainActor final class Session {
        /// The one-page store, exactly as a Little Arc's.
        let store: TabStore
        /// The window it floats over, and the tab the link was clicked in — ⌘O puts the
        /// page beside that tab, not at the bottom of the list.
        let parent: TabStore
        let source: Tab.ID
        let window: PeekWindow
        /// Drives the spring: false for the first frame and again on the way out.
        let shown = Shown()
        var watchers: [NSObjectProtocol] = []
        init(store: TabStore, parent: TabStore, source: Tab.ID, window: PeekWindow) {
            self.store = store; self.parent = parent; self.source = source; self.window = window
        }
    }

    /// The one bit of state SwiftUI has to see. A class so `Peek` can set it from outside the
    /// view tree — which is what makes the close animation run before the window goes.
    /// Arc's badge: the peeked page's favicon on the corner of the tab it came out of, for
    /// as long as the Peek is up. ponytail: one shared object, because there is one Peek.
    @MainActor final class Mark: ObservableObject {
        static let shared = Mark()
        @Published private(set) var source: Tab.ID?
        @Published private(set) var page: Tab?
        func set(_ source: Tab.ID?, _ page: Tab?) {
            Motion.animate(Look.peekAppear) { self.source = source; self.page = page }
        }
    }

    @MainActor final class Shown: ObservableObject {
        @Published var on = false
        /// ⌘O: the card grows to fill the page area, the way Arc's does, before the window goes.
        @Published var expanded = false
        /// Where the click was, in the window's flipped coordinates: Arc grows the card out
        /// of the link and shrinks it back there. Nil (keyboard, Reopen) scales from centre.
        var origin: CGPoint?
        /// The colour of the page the link is on, worn by the card until its own page paints,
        /// so it does not grow out of a dark site as a grey slab.
        var blank: NSColor?
    }

    /// Bounds measured from the page card, in the full-window SwiftUI coordinate space.
    @MainActor final class ContentArea: ObservableObject {
        @Published var bounds: CGRect = .zero
    }

    nonisolated static func cardFrame(in content: CGRect) -> CGRect {
        // Reserve the same clearance on both sides so the page stays centered while
        // the external controls remain inside the content area at narrow widths.
        let inset = max(content.width * (1 - Look.peekFraction) / 2,
                        Look.peekButtonSize + Look.peekButtonGap + Look.inset)
        return CGRect(x: content.minX + min(inset, content.width / 2),
                      y: content.minY + min(Look.peekVerticalInset, content.height / 2),
                      width: max(0, content.width - 2 * inset),
                      height: max(0, content.height - 2 * Look.peekVerticalInset))
    }

    // MARK: - Opening

    /// Put `url` over the window `source` lives in. `parked` is set only when a closed Peek
    /// is being brought back, so it returns on the page it was left on rather than reloading.
    static func open(_ url: URL, from source: Tab, in parent: TabStore, parked: Parked? = nil) {
        guard let host = parent.window else { return }
        if let live {                               // one at a time
            return live.store.leaving(live.store.tabs) {
                close(animated: false)
                open(url, from: source, in: parent, parked: parked)
            }
        }

        // A Peek is a page of the window it floats over, so it is private exactly when that
        // window is: nothing peeked out of a Private Window reaches history or the disk.
        let store = LittleArc.floatingStore(parked == nil ? url : nil,
                                            profileID: parent.profileID,
                                            isPrivate: parent.isPrivate)
        // A store made with no url comes up empty with the new-tab bar over it, which is
        // right for ⌘T and wrong here: the page is not new, it is the one being put back.
        if let parked {
            let tab = store.newBlankTab()
            tab.park(url: url, parked)
            tab.resume()
            store.palette = nil
        }

        let window = PeekWindow(contentRect: host.frame, styleMask: [.borderless, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false         // see LittleArc.open: ARC over-releases it
        window.isOpaque = false
        window.backgroundColor = .clear
        // The card draws its own shadow, inset from the window's edges; the window's would
        // be a rectangle around the scrim.
        window.hasShadow = false
        window.animationBehavior = .none            // the spring below is the animation

        let session = Session(store: store, parent: parent, source: source.id, window: window)
        store.window = window
        store.applySpaceAppearance()                // before the colour is judged against it
        session.shown.blank = source.existingWeb.flatMap {
            WebHost.pageColour(of: $0, in: window.effectiveAppearance)
        }
        // ponytail: the pointer stands in for the link's rect — the click that routed here
        // just happened, so it is on the link. Set before the first frame is drawn, or the
        // spring starts from the centre. The Peek window covers `host.frame` exactly, so
        // host-relative and flipped is the SwiftUI space. A keyboard open with the pointer
        // elsewhere falls back to the centre scale.
        let mouse = NSEvent.mouseLocation
        if parked == nil, host.frame.contains(mouse) {
            session.shown.origin = CGPoint(x: mouse.x - host.frame.minX, y: host.frame.maxY - mouse.y)
        }
        window.contentView = NSHostingView(rootView: PeekView(shown: session.shown,
                                                           contentArea: parent.peekContent)
            .font(Look.text)
            .spaceChrome(parent)
            .vaneMotionPolicy()
            .environmentObject(store)
            .environmentObject(ProfileManager.shared))
        // The window tears its own page down when it closes, whoever closed it — so a Peek
        // taken away by AppKit (the parent going, the app quitting) leaves no WebContent
        // process and no stray store behind.
        window.delegate = window
        live = session

        // `.above` and a child of the browser window: it travels with it across Spaces and
        // desktops, and stays over it without a level that would also put it over every
        // other app.
        host.addChildWindow(window, ordered: .above)
        window.setFrame(host.frame, display: true)
        window.makeKeyAndOrderFront(nil)

        // The window covers the parent exactly, so a resize has to be followed; a *move* is
        // AppKit's job once the window is a child. The parent closing takes the Peek with it.
        //
        // `queue: nil`, not `.main`: a queued block runs on some later turn of the run loop,
        // by which time the window that posted `willClose` is gone and there is nothing left
        // to take the Peek off. Synchronous delivery on the poster's thread — which is the
        // main thread, since these are AppKit notifications — is the whole point here.
        let centre = NotificationCenter.default
        session.watchers = [
            centre.addObserver(forName: NSWindow.didResizeNotification, object: host, queue: nil) { _ in
                MainActor.assumeIsolated { live?.window.setFrame(host.frame, display: true) }
            },
            centre.addObserver(forName: NSWindow.willCloseNotification, object: host, queue: nil) { _ in
                MainActor.assumeIsolated {
                    close(animated: false)
                    // …and there is no longer a window to put one back into.
                    lastClosed = nil
                }
            },
        ]

        withAnimation(Motion.reduced ? nil : Look.peekAppear) { session.shown.on = true }
        Mark.shared.set(source.id, store.active)
        axAnnounce("Peeking \(url.host() ?? url.absoluteString). Press Escape to close, "
                   + "\u{2318}O to open it as a tab.")
    }

    /// Where the Peek came from and what was in it, kept so it can be put back.
    ///
    /// The parent is held **weakly**. A strong one outlived every window it named: a closed
    /// Peek pinned the whole browser window's store — its tabs, their WebContent processes,
    /// its history handle — for as long as the app ran, because nothing ever cleared this.
    /// Weak plus the three places that nil it (the parent going, ⌘O handing the page over,
    /// and the grace running out) means the last Peek costs a url and a snapshot.
    private struct Closed {
        let url: URL
        let page: Parked
        let source: Tab.ID
        weak var parent: TabStore?
        let at: Date
    }
    private static var lastClosed: Closed?
    /// The last private window has gone: its Peek is not put back, so its page is not kept.
    static func forgetPrivate() { if lastClosed?.parent?.isPrivate != false { lastClosed = nil } }

    // MARK: - Closing

    /// Closed by the user, who is asked first if the page has unsaved work; see `LeavePrompt`.
    static func dismiss() {
        guard let session = live else { return }
        session.store.leaving(session.store.tabs) { if live === session { close() } }
    }

    /// `parent` shows another tab or Space: a link from Mail, ⌃⇥, ⌃2, a tab picked in the Peek's
    /// own command bar. A Peek belongs to the page its link was on, and would hide that one.
    ///
    /// On the next turn: a Space switch, or a pane leaving its split, sets `current` on the way.
    static func followSelection(of parent: TabStore) {
        guard let session = live, session.parent === parent else { return }
        Task {
            guard live === session, LeavePrompt.asking == 0, !parent.onScreenTabs.contains(where: { $0.id == session.source }) else { return }
            dismiss()
        }
    }

    /// Runs `go`, which closes any Peek over `parent`, once that Peek's page may go.
    static func leaves(_ parent: TabStore, _ go: @escaping @MainActor () -> Void) {
        guard let live, live.parent === parent else { return go() }
        live.store.leaving(live.store.tabs, go)
    }

    /// The same for bringing forward `held`, the store of a profile parked behind a window.
    package static func leaves(for held: TabStore?, _ go: @escaping @MainActor () -> Void) {
        guard let live, let window = held?.parkedIn, live.parent.window === window else { return go() }
        leaves(live.parent, go)
    }

    /// Springs out, then really goes. `animated: false` is for the paths where there is
    /// nothing left to animate over: the parent window closing, or a second Peek replacing
    /// this one.
    static func close(animated: Bool = true) {
        guard let session = live else { return }
        live = nil
        Mark.shared.set(nil, nil)
        session.watchers.forEach(NotificationCenter.default.removeObserver)
        if let tab = session.store.active, let url = tab.currentURL {
            lastClosed = Closed(url: url, page: tab.snapshot, source: session.source,
                                parent: session.parent, at: .now)
        }
        guard animated, !Motion.reduced else { return dismantle(session) }
        let duration = Look.appearDuration
        withAnimation(.easeOut(duration: duration)) { session.shown.on = false }
        Task {
            try? await Task.sleep(for: .seconds(duration))
            dismantle(session)
        }
    }

    /// Let go of the window. The page is taken down by `tearDown`, which the window's own
    /// `windowWillClose` calls — so it happens on this path and on every path AppKit takes
    /// without asking us first.
    private static func dismantle(_ session: Session) {
        session.window.parent?.removeChildWindow(session.window)
        session.window.close()
    }

    /// Everything `LittleArc.Delegate` does when its window closes, minus the traffic lights
    /// a borderless window does not have. Idempotent: the second call finds no store.
    static func tearDown(_ window: PeekWindow) {
        if live?.window === window {
            live?.watchers.forEach(NotificationCenter.default.removeObserver)
            live = nil
            Mark.shared.set(nil, nil)
        }
        guard let store = TabStore.all.first(where: { $0.window === window }) else { return }
        store.tabs.forEach { $0.tearDown() }
        Library.shared.forgetPrivateQuery(in: store)
        TabStore.all.removeAll { $0 === store }
    }

    /// A Peek whose navigation was cancelled before anything committed — the link turned out
    /// to be a download, or WebKit refused it — has an empty card and no way to fill it.
    /// Called from `Tab`'s download and failure delegates.
    static func dismissIfBlank(_ tab: Tab) {
        guard let live, live.store.tabs.contains(where: { $0 === tab }), tab.web.url == nil
        else { return }
        close(animated: false)
        lastClosed = nil          // never a page; reopening would only bring the blank back
    }

    // MARK: - ⌘O

    /// Arc's "Open as tab": the page becomes a real tab beside the one the link was clicked
    /// in, on the same page with the same back/forward list.
    static func openAsTab(inSplit: Bool = false) {
        guard let session = live, LittleArc.page(of: session.store) != nil else { return }
        let target = session.parent
        if inSplit {
            guard !target.isLittle, target.tabs.contains(where: { $0.id == session.source }) else { return }
            guard target.split(containing: session.source)?.isFull != true else {
                // The Peek stays up and covers the parent's card, so say it on the Peek.
                Split.refuseFull(in: session.store)
                return
            }
        }
        // The card grows with the page still on it while the tab loads that page again. Where
        // that would lose something, unsaved work, a private page's sign-ins or its Picture in
        // Picture window, or there is nothing to grow, the page itself becomes the tab (`LittleArc.give`).
        guard !inSplit, !Motion.reduced, !session.store.isPrivate, let tab = session.store.active,
              !DocumentPictureInPicture.isOpen(from: tab) else {
            return handOver(session, inSplit: inSplit, itself: true)
        }
        if tab.canLeave({ objects in
            // A page too busy to say goes over as it is, too.
            if live === session { handOver(session, inSplit: false, itself: objects || !tab.leaveHeard) }
        }) { handOver(session, inSplit: false, itself: false) }
    }

    private static func handOver(_ session: Session, inSplit: Bool, itself: Bool) {
        guard let page = LittleArc.page(of: session.store) else { return }
        let target = session.parent
        live = nil                                  // the hand-off closes it; don't re-arm reopen
        Mark.shared.set(nil, nil)
        session.watchers.forEach(NotificationCenter.default.removeObserver)
        // The page is not gone, it is a tab — so there is nothing to bring back, and
        // nothing here to keep the parent's store alive after the tab already does.
        lastClosed = nil
        // Arc: the row grows into the sidebar while the card grows to fill the page area.
        // The Peek's own page stays on top while the tab resumes underneath it, so the
        // swap lands on a loaded page rather than a blank one.
        Motion.list {
            let saying = "Opened as a tab."
            let moved = itself ? LittleArc.give(from: session.store, to: target, beside: session.source, saying: saying) : nil
            let tab = moved ?? target.newTabBeside(session.source)
            if moved == nil { LittleArc.hand(page, into: tab, of: target, from: session.store, saying: saying) }
            if inSplit { target.addPane(tab.id, beside: session.source) }
        }
        guard !itself else { return dismantle(session) }
        // The tab has the page now: the card on top is only a picture of it. Clicks go
        // through to the tab, and the Peek's copy stops playing so nothing sounds twice.
        session.window.ignoresMouseEvents = true
        session.store.active?.existingWeb?.pauseAllMediaPlayback(completionHandler: nil)
        withAnimation(Look.peekExpand) { session.shown.expanded = true }
        Task {
            try? await Task.sleep(for: .seconds(Look.peekExpandHold))
            dismantle(session)
        }
    }

    // MARK: - Reopen

    /// Whether Archive ▸ Reopen Last Peek has anything to do: one was closed a moment
    /// ago, none is up now, and the window and tab it belongs to are both still there.
    package static var canReopen: Bool { recoverable != nil }

    /// The record, if it is still good for anything — and dropped where it is not, so a
    /// stale one never sits there holding on to a window it can no longer use.
    private static var recoverable: (Closed, TabStore, Tab)? {
        guard let last = lastClosed, live == nil else { return nil }
        // A parent parked behind another profile has no window to put the Peek over.
        guard let parent = last.parent, parent.window != nil, Date.now.timeIntervalSince(last.at) < Look.peekReopen,
              let source = parent.tabs.first(where: { $0.id == last.source })
        else { lastClosed = nil; return nil }
        return (last, parent, source)
    }

    /// Bring the last Peek back. Arc's undo is exactly this narrow: it is for the Escape you
    /// did not mean, not a history of everything you have ever peeked.
    ///
    /// ponytail: a menu item with no key equivalent, where Arc has ⌘Z and ⇧⌘T. ⇧⌘T is
    /// Reopen Closed Tab and is not ours to take. ⌘Z inside a browser window is almost
    /// always the page's: a WKWebView owns the responder chain the whole time a page is on
    /// screen, so "only when nothing is being typed into" cannot be answered synchronously
    /// from a key event, and the honest version of that guard swallowed the undo of every
    /// draft anyone was writing. Ceiling: it stays a menu item until something tracks the
    /// page's own editing focus; Settings ▸ Shortcuts can bind a key to it meanwhile.
    @discardableResult
    package static func reopen() -> Bool {
        guard let (last, parent, source) = recoverable else { return false }
        lastClosed = nil
        open(last.url, from: source, in: parent, parked: last.page)
        return true
    }

    // MARK: - Keys

    /// Escape and ⌘O, and only inside a Peek that is the key window. Taken before the
    /// keybinding registry, the way `LittleArc.handleKey` is, because both mean something
    /// else in a window with a sidebar. ⌘W is not here: `TabStore.closeOrArchive` already
    /// calls `performClose`, which `PeekWindow` overrides.
    ///
    /// Nothing here fires while no Peek is up, so this costs one comparison on the app's
    /// key path and can never take a key away from anything else. Reopening is a menu item
    /// rather than a shortcut — see `reopen`.
    package static func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let session = live, session.window.isKeyWindow
        else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // The browser window's own order, kept: Escape stops a page that is still coming
        // in, and only closes the thing it is in once there is nothing left to stop.
        if event.keyCode == 53, mods.isEmpty {
            if Keybindings.composing(in: session.window) { return false }
            // What floats over the page goes first: the saved logins, then the command bar
            // and Find, whose own fields take Escape while they hold the keyboard.
            if PasswordChooser.dismiss(in: session.window) { return true }
            if session.store.palette != nil { return false }
            let onPage = session.store.keyboardOnPage
            let offer = session.store.active?.pendingSave?.refused == false
            if session.store.findOpen {
                // The save offer's fields do not answer Escape, so only Find's own may have it.
                guard onPage || offer else { return false }
                session.store.findOpen = false
                session.store.focusPage()
                return true
            }
            // The save offer goes before the page under it does.
            if offer {
                session.store.active?.pendingSave = nil
                session.store.focusPage()
                return true
            }
            if !TabActions.stopLoading(in: session.window) { dismiss() }
            return true
        }
        if mods == [.command], event.chordCharacters?.lowercased() == "o" {
            openAsTab()
            return true
        }
        return false
    }
}

// MARK: - The window

/// Borderless, so there are no traffic lights and no title bar over the card — and key, so
/// the page inside can be typed into. A borderless NSWindow refuses key by default.
///
/// Its own delegate: the only thing a Peek's window has to hear is its own close, and one
/// object is cheaper than a kept-delegates array for something there is at most one of.
final class PeekWindow: NSWindow, NSWindowDelegate {
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        MainActor.assumeIsolated { AutoDownloads.note(event); PasswordChooser.handlePointer(event) }
        super.sendEvent(event)
    }
    /// ⌘W arrives here through `TabStore.closeOrArchive`, which a Peek's store answers as a
    /// Little Arc's does. AppKit's own `performClose` beeps on a window with no close button.
    override func performClose(_ sender: Any?) { MainActor.assumeIsolated { Peek.dismiss() } }
    /// However this window came to be closing — our own close, the app quitting, AppKit
    /// taking it with its parent — the page goes down and the store stops being one of
    /// `TabStore.all`.
    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { Peek.tearDown(self) }
    }
}

// MARK: - The view

struct PeekContentBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

/// Resolve the page's anchor at the window root, before the child Peek is opened.
struct PeekContentTracking: ViewModifier {
    let area: Peek.ContentArea
    func body(content: Content) -> some View {
        content.overlayPreferenceValue(PeekContentBounds.self) { anchor in
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: anchor.map { geometry[$0] } ?? .zero, initial: true) { _, bounds in
                        area.bounds = bounds
                    }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// The scrim still covers the window; the page centers within its measured content area.
private struct PeekView: View {
    @ObservedObject var shown: Peek.Shown
    @ObservedObject var contentArea: Peek.ContentArea
    @EnvironmentObject var store: TabStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let content = contentArea.bounds.isEmpty
                ? CGRect(origin: .zero, size: geo.size) : contentArea.bounds
            let frame = shown.expanded ? content : Peek.cardFrame(in: content)
            // Closed, the card sits shrunk at the link it came out of (Arc's zoom).
            let at = shown.on || shown.origin == nil ? CGPoint(x: frame.midX, y: frame.midY) : shown.origin!
            ZStack {
                // Dims the window behind, and is the click target that closes: everywhere
                // outside the card is "I'm done with this". A real Button, not a tap
                // gesture on a shape — a gesture is invisible to VoiceOver and to Full
                // Keyboard Access, so the trait said "button" for something nothing but a
                // mouse could press.
                Button { Peek.dismiss() } label: {
                    Look.peekScrim.opacity(shown.on && !shown.expanded ? 1 : 0).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Peek")
                .accessibilityHint("Closes the page floating over the window.")
                card
                    .frame(width: frame.width, height: frame.height)
                    .scaleEffect(shown.on ? 1 : shown.origin == nil ? Look.appearScale : Look.peekOriginScale)
                    .opacity(shown.on ? 1 : 0)
                    .position(at)
                if let mode = store.palette {
                    PaletteView(mode: mode) { store.palette = nil; store.focusPage() }
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
        }
        .animation(reduceMotion ? nil : Look.appear, value: store.palette == nil)
        .ignoresSafeArea()
        // …and so does one out of a Peek.
        .externalAppPrompt(store)
        // A Peek window can be key, so Translate Page from the menu or Site Controls asks
        // this store's session.
        .modifier(PageTranslationHost(store: store))
        .onAppear { store.applySpaceAppearance() }
    }

    private var card: some View {
        Group {
            // Arc's Peek is the page and nothing else: no strip above it. Where it is
            // stays one hover away on the Close button, and in Site Controls once ⌘O'd.
            if let tab = store.active {
                PeekPage(tab: tab, blank: shown.blank).id(tab.id)
                    .overlay(alignment: .topLeading) { PasswordChooser(tab: tab) }
                    .overlay(alignment: .topTrailing) {
                        VStack(alignment: .trailing, spacing: 8) {
                            if store.findOpen { FindBar(tab: tab).transition(.opacity) }
                            PasswordOffer(tab: tab)
                        }
                        .padding(.horizontal, 14).padding(.top, 10)
                    }
                    .modifier(OnePageToasts())
                    .animation(Motion.reduced ? nil : Look.quick, value: store.findOpen)
            } else {
                Color.clear
            }
        }
        // A floating surface over the whole window, like the command bar — so it takes the
        // command bar's corner and its shadow rather than inventing a second pair. Expanded,
        // it takes the page card's corner so the hand-off to the tab is seamless.
        .clipShape(.rect(cornerRadius: shown.expanded ? Look.pageRadius : Look.barRadius))
        .shadow(color: Look.barShadow, radius: Look.barShadowRadius, y: Look.barShadowY)
        .overlay(alignment: .topTrailing) {
            if let id = store.splitFullNotice {
                NoticePill(text: "Cannot Add New Pane").shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                    .id(id).transition(.opacity).padding(.horizontal, 14).padding(.top, 10)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: store.splitFullNotice)
        // A vertical rail beside the page, clear of both its content and its rounded edge.
        .overlay(alignment: .topTrailing) {
            PeekBar(origin: store.active.map {
                Peek.identity(url: $0.currentURL, secureContent: $0.secureContent,
                              trusted: $0.certificateTrusted, failed: $0.displayingNavigationError)
            })
            .fixedSize()
            .offset(x: Look.peekButtonSize + Look.peekButtonGap)
            .opacity(shown.expanded ? 0 : 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Peek")
        // The window behind is dimmed and one click from being uncovered: to a screen
        // reader that is a sheet, and reading the page under it as if it were still in play
        // would be a lie about what a click does. The command bar over it is one too, and is
        // not inside this card: while it is up, it is the one in play.
        .accessibilityAddTraits(store.palette == nil ? .isModal : [])
    }
}

/// Close, expand into a tab, and add to Split View, in visual and keyboard order.
private struct PeekBar: View {
    let origin: Peek.Identity?
    var body: some View {
        VStack(spacing: Look.peekButtonGap) {
            PeekButton("xmark", "Close Peek (Esc)"
                       + (origin.map { "\n" + $0.origin + " — " + $0.connection } ?? "")) { Peek.dismiss() }
            PeekButton("arrow.up.left.and.arrow.down.right", "Open as Tab (\u{2318}O)") { Peek.openAsTab() }
            PeekButton("rectangle.split.2x1", "Add to Split") {
                Peek.openAsTab(inSplit: true)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// High-contrast circular controls retain their appearance over any page or Space theme.
private struct PeekButton: View {
    let symbol: String
    let label: String
    let act: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    init(_ symbol: String, _ label: String, _ act: @escaping () -> Void) {
        self.symbol = symbol; self.label = label; self.act = act
    }

    var body: some View {
        Button(action: act) {
            Image(systemName: symbol)
                .font(Look.peekButtonGlyph)
                .foregroundStyle(.white)
                .frame(width: Look.peekButtonSize, height: Look.peekButtonSize)
                .background {
                    Circle().fill(hovering ? Color(white: 0.16) : .black)
                        .animation(reduced ? nil : Look.quick, value: hovering)
                        .id(reduced)
                }
                .contentShape(.circle)
        }
        .buttonStyle(TactileButtonStyle())
        .contentShape(.circle)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .vaneMotionPolicy()
    }
}

/// The corner badge on a favourite while a Peek out of it is up: a dark rounded square with
/// the page's favicon, springing in from small the way Arc's does.
struct PeekBadge: View {
    let source: Tab.ID
    @ObservedObject private var mark = Peek.Mark.shared

    var body: some View {
        ZStack {
            if mark.source == source, let page = mark.page {
                PeekBadgeIcon(page: page)
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PeekBadgeIcon: View {
    @ObservedObject var page: Tab
    var body: some View {
        RoundedRectangle(cornerRadius: Look.peekBadgeRadius)
            .fill(Color.black)
            .frame(width: Look.peekBadgeSize, height: Look.peekBadgeSize)
            .overlay {
                if let icon = page.favicon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                        .frame(width: Look.peekBadgeIcon, height: Look.peekBadgeIcon)
                        .transition(.opacity)
                }
            }
            .animation(Motion.reduced ? nil : Look.quick, value: page.favicon)
    }
}

/// The peeked page, or the way back when its process died.
private struct PeekPage: View {
    @ObservedObject var tab: Tab
    let blank: NSColor?

    var body: some View {
        if tab.needsRecovery { ToolsHooks.pageRecovery(tab) }
        // A closing Peek must not make its page a new web view.
        else if !tab.tornDown { WebView(web: tab.web, blank: blank) }
    }
}

package extension Tab {
    /// Whether a link or a script of `page`'s made this tab: beside it, in a pop-up or in a Peek.
    func wasOpened(by page: Tab) -> Bool {
        extensionParent === page
            || Peek.live.map { live in live.source == page.id && live.store.tabs.contains { $0 === self } } == true
    }
}
