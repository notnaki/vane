import SwiftUI
import WebKit

/// One open page. The web view is made on first show, so restored tabs cost nothing until opened.
@MainActor @Observable final class Tab: Identifiable {
    struct Saved: Codable { var id: UUID; var spaceID: UUID; var url: URL; var title: String; var home: URL?; var active: Date?; var folder: URL? }
    let id: UUID
    var spaceID: UUID
    /// The favourite or pinned link this tab was opened from, so tapping it again returns here.
    var home: URL?
    /// For a window a page opened: the pin that page was opened from.
    var folder: URL?
    var url: URL
    var title: String
    /// Last time it was on screen: picks the previous tab, and archives it once it's been idle long enough.
    var active: Date
    var progress = 0.0
    var canGoBack = false
    var canGoForward = false
    /// The bar shrinks while the page scrolls down, and returns when it scrolls back up.
    var collapsed = false {
        // The page's foot changes as the page resizes under the bar; read it again once it settles.
        didSet { if oldValue != collapsed { sampleSoon() } }
    }
    /// How the page last looked, for its card in the Space. Memory only.
    var snapshot: UIImage?
    /// Reader is on: the article shown in place of the page.
    var reading: Article? {
        // Reader scrolls on its own, so a bar left shrunk by the page would never come back.
        didSet { if (reading == nil) != (oldValue == nil) { collapsed = false } }
    }
    /// Translate Page is on: the job whose translation the page shows (`PageTranslator`).
    var translation: UUID?
    /// Pulling down past the top of the page, Chrome-style: how far (0…1, armed at 1) and which
    /// action the finger is over: new tab on the left, reload in the middle, close on the right.
    struct Pull: Equatable { var progress: CGFloat; var choice: PullChoice; var dx: CGFloat; var depth: CGFloat = 100 }
    enum PullChoice: Int { case newTab = -1, reload = 0, close = 1 }
    var pull: Pull?
    var onPull: (PullChoice) -> Void = { _ in }
    private var pullTracker: PullTracker?
    private let pageDelegate = PageDelegate()
    /// Incognito's text size and desktop mode: this tab only, never written to disk.
    var zoom: CGFloat?
    var desktop: Bool?
    /// Incognito's not-secure (http) sites allowed in this tab: never written to disk.
    var insecureHosts: Set<String> = []
    /// What the address bar last sent here, until it commits or fails: Vane started it, so its
    /// questions ask even after a Cancel. `guessed` when Vane put the https:// in front itself.
    var typed: URL?
    var guessed = false
    /// A page load has started and not committed or failed yet (PageDelegate).
    @ObservationIgnored var provisional = false
    /// The tab was opened straight onto a file that downloaded instead: nothing is left to show.
    var onDownloadOnly: () -> Void = {}
    /// Set when a drag starts at the top of the page: travel down counts from 0 and the page's
    /// sideways scroll, held while choosing an action.
    private var pullStart: (down: CGFloat, x: CGFloat)?
    /// Where the finger was when the pull began, which sideways choice counts from; set while a pull is showing.
    private var pullAnchor: (finger: CGFloat, travel: CGFloat)?
    /// How far the tab slides down before letting go does something.
    static let pullArm: CGFloat = 80
    /// The colours actually drawn along the page's top and bottom edges, so the pull strip and
    /// the strip under the bar continue the page exactly.
    /// Also paints the overscroll and the status-bar area, so the top reads as one surface with the page's top element.
    var pageColor: UIColor? { didSet { if let pageColor { view?.underPageBackgroundColor = pageColor } } }
    private var lastOffset: CGFloat = 0
    private var view: WKWebView?
    var isLoading: Bool { view?.isLoading == true }
    /// WebKit's configuration for a window a page's script opened, which ties the two pages
    /// together (`window.opener`); used once, for its web view.
    @ObservationIgnored var popup: WKWebViewConfiguration?
    /// The tab whose page opened this one, shown again when this one closes.
    @ObservationIgnored var opener: UUID?
    private var observations: [NSKeyValueObservation] = []
    var onChange: () -> Void = {}
    /// This tab's latest row in the device's history: a title that arrives late updates it.
    @ObservationIgnored var recorded: Visit?
    /// The page last committed here, so a reload keeps its title and another page doesn't inherit it.
    @ObservationIgnored private var committed: URL

    /// Incognito tabs keep nothing: no history, not saved or synced, and their cookies and
    /// website data live in memory until the last one closes.
    var isPrivate: Bool { spaceID == SpaceRow.incognito.id }

    init(_ saved: Saved) { id = saved.id; spaceID = saved.spaceID; url = saved.url; committed = saved.url; title = saved.title; home = saved.home; folder = saved.folder
        // Seen while the clock was ahead: it would be the last tab you were on, and never archive, until that day came.
        active = min(saved.active ?? .now, .now) }
    var saved: Saved { Saved(id: id, spaceID: spaceID, url: url, title: title, home: home, active: active, folder: folder) }

    var webView: WKWebView {
        if let view { return view }
        let popup = popup
        self.popup = nil
        let configuration = popup ?? WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        // As in Safari: muted videos may start themselves (a site's looping demo); ones with sound wait for a tap.
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        // iPhone only: an iPad's recommended mode is often the Mac one, where WebKit would append
        // this phone suffix to the Mac user agent.
        if UIDevice.current.userInterfaceIdiom == .phone { configuration.applicationNameForUserAgent = Tab.userAgentSuffix }
        // As in Safari, on iPad only: without it a site's own player (YouTube's) says it can't fill the screen.
        else { configuration.preferences.isElementFullscreenEnabled = true }
        // A script's window keeps the store of the page that opened it, which WebKit requires.
        if popup == nil { configuration.websiteDataStore = isPrivate ? Browser.privateStore : ProfileStores.store(for: ProfileStores.profile(spaceID)) }
        Blocker.apply(to: configuration.userContentController)
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.allowsBackForwardNavigationGestures = true
        web.isFindInteractionEnabled = true
        web.allowsLinkPreview = true
        web.uiDelegate = PopupOpener.shared
        pageDelegate.tab = self
        web.navigationDelegate = pageDelegate
        // Opaque from the start: the Space's colours never show through a loading page.
        web.backgroundColor = .systemBackground
        web.underPageBackgroundColor = .systemBackground
        // Pull down at the top of a page for new tab / reload / close, as in Chrome.
        web.scrollView.alwaysBounceVertical = true
        let tracker = PullTracker { [weak self] pan in self?.pulled(pan) }
        web.scrollView.panGestureRecognizer.addTarget(tracker, action: #selector(PullTracker.fire(_:)))
        web.addGestureRecognizer(tracker.finger)
        pullTracker = tracker
        observations = [
            web.observe(\.title) { [weak self] web, _ in MainActor.assumeIsolated { if let t = web.title, !t.isEmpty { self?.title = t; self?.onChange() } } },
            web.observe(\.url) { [weak self] web, _ in MainActor.assumeIsolated {
                // WebKit's url names a pending load's destination while the old page is still
                // on screen and running, so another site only shows once it commits (see
                // PageDelegate didCommit) — otherwise a page could wear any address it stalls on, and
                // one that never opened would be a visit.
                guard let self else { return }
                if !web.isLoading { if let u = web.url { self.show(u) }; return }
                // WebKit changes the address just before it says a load started (`provisional`), so
                // while loading it is judged right after.
                Task { @MainActor [weak self, weak web] in
                    guard let self, let web, self.view === web, let u = web.url,
                          !Tab.pending(u, loading: web.isLoading, provisional: self.provisional, current: web.backForwardList.currentItem?.url) else { return }
                    self.show(u)
                }
            } },
            web.observe(\.estimatedProgress) { [weak self] web, _ in MainActor.assumeIsolated {
                guard let self else { return }
                // A failed load reports its last progress after isLoading has gone false; only a load in flight shows the bar.
                self.progress = web.isLoading ? web.estimatedProgress : 0
                // Half loaded, the page has usually drawn its top: the status bar takes its colour now, not at the end.
                // Once per load, not on every progress step after.
                if web.estimatedProgress < 0.5 { self.sampledHalf = false }
                else if !self.sampledHalf { self.sampledHalf = true; self.sampleEdges() }
            } },
            web.observe(\.canGoBack) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoBack = web.canGoBack } },
            web.observe(\.canGoForward) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoForward = web.canGoForward } },
            web.scrollView.observe(\.contentOffset) { [weak self] scroll, _ in MainActor.assumeIsolated { self?.scrolled(scroll) } },
            web.observe(\.isLoading) { [weak self] web, _ in MainActor.assumeIsolated { if !web.isLoading { if let u = web.url, u != self?.url { self?.show(u) }; self?.progress = 0; self?.sampleEdges(); self?.sampleSoon(after: 1.2) } } },
        ]
        // Back where it was, with its back and forward list: a reopened tab, one put away under
        // memory pressure, or one from before a relaunch. Otherwise its address, fresh.
        // A script's window is loaded by WebKit, or by the script.
        if let state = restoreState ?? Self.savedState(id) { returning = true; web.interactionState = state }
        // Also when that list has no page in it, as an earlier version saved for one that never opened.
        if popup == nil, web.backForwardList.currentItem == nil { web.load(URLRequest(url: url)) }
        restoreState = nil
        view = web
        return web
    }

    /// WebKit's own record of the page and its back and forward list (`interactionState`).
    @ObservationIgnored var restoreState: Any?
    /// Nil when nothing has committed: restoring a state without pages would show a blank tab instead of loading its address.
    var interactionState: Any? {
        guard let view else { return restoreState }
        return view.backForwardList.currentItem == nil ? nil : view.interactionState
    }
    /// Whether the page is in memory: only then can it be playing.
    var isLoaded: Bool { view != nil }
    /// Whether the page is playing something now.
    func playing() async -> Bool {
        guard let view else { return false }
        return await view.requestMediaPlaybackState() == .playing
    }
    /// Lets the web view go, keeping its picture and history so it comes back as it was when next shown.
    func unload() {
        guard let view else { return }
        restoreState = interactionState
        observations = []
        view.removeFromSuperview()
        self.view = nil
        provisional = false
        progress = 0
        // The page comes back untranslated.
        translation = nil
    }
    /// How often the page changed profile, so the view on screen takes the new web view.
    private(set) var profileChanges = 0
    /// Its Space is in another profile now: the page loads again with that profile's website data.
    func followProfile() {
        guard let view, !isPrivate,
              view.configuration.websiteDataStore.identifier != ProfileStores.identifier(for: ProfileStores.profile(spaceID)) else { return }
        unload()
        profileChanges += 1
    }
    nonisolated static let statesFolder = Store.directory.appending(path: "states")
    nonisolated static func stateFile(_ id: UUID) -> URL { statesFolder.appending(path: id.uuidString) }
    /// The history kept from before a relaunch, read once.
    static func savedState(_ id: UUID) -> Any? {
        guard let data = try? Data(contentsOf: stateFile(id)) else { return nil }
        try? FileManager.default.removeItem(at: stateFile(id))
        return data
    }

    private func pulled(_ pan: UIPanGestureRecognizer) {
        guard let scroll = pan.view as? UIScrollView else { return }
        let top = -scroll.adjustedContentInset.top
        switch pan.state {
        case .began, .changed:
            let atTop = scroll.contentOffset.y - top < 1
            // As in Chrome, only a drag that starts at the top pulls: a long scroll up that reaches
            // the top and keeps going doesn't. One finger only, so a pinch never pulls.
            if pan.state == .began { sampleEdges(); pullStart = atTop ? (0, scroll.contentOffset.x) : nil }
            // Not while the page fills the screen: a swipe down there is WebKit's, to leave it.
            guard let start = pullStart, atTop || pullAnchor != nil, pan.numberOfTouches <= 1, !scroll.isZooming, reading == nil, !isFullscreen else {
                retract(); return
            }
            // A finger moves the touch point; a trackpad or mouse wheel (the Simulator, iPad)
            // moves only the pan's travel. Count whichever went further sideways.
            // The scroll view's own pan reports no sideways movement once it has locked to vertical,
            // so the finger's position comes from a tracker that only watches the touches.
            let travel = pan.translation(in: nil), finger = pullTracker?.finger.x ?? pan.location(in: nil).x
            // Counted from the finger, not the page's bounce: pages that switch the bounce off
            // (overscroll-behavior: none, as Wikipedia does) pull the same as any other.
            // ponytail: a web app scrolling an inner element (document pinned at the top) also counts;
            // if that misfires, count travel only when the page's own scroll has nowhere to go.
            let depth = (travel.y - start.down) * 0.6
            guard depth > 0 else { retract(); return }
            // A pull starts only from a drag going more down than sideways, so a swipe across a
            // carousel or a zoomed page at the top stays a swipe.
            if pullAnchor == nil, abs(travel.x) >= travel.y - start.down { return }
            // Sideways choice counts from where the pull began, at any point in it.
            if pullAnchor == nil { pullAnchor = (finger, travel.x) }
            let a = pullAnchor ?? (finger, travel.x)
            let moved = (finger - a.finger, travel.x - a.travel)
            let dx = abs(moved.0) >= abs(moved.1) ? moved.0 : moved.1
            // Once armed it stays armed until pulled well back up, so moving sideways can't drop it.
            // (A folded strip still waiting on a reload doesn't count as armed.)
            let armed = depth >= Self.pullArm || (pull.map { $0.progress == 1 && $0.depth > 0 } == true && depth >= Self.pullArm * 0.6)
            // An upside-down T: down to arm (the stem), then sideways to choose (the bar). Once armed,
            // further travel down barely moves the tab, so the bar stays put under the finger.
            let shown = armed ? Self.pullArm + max(0, depth - Self.pullArm) * 0.15 : depth
            // Halfway to the next icon (they're 96 apart) moves the choice there.
            // The page itself holds at its top; the whole tab slides down under the strip instead
            // (in Views), since WebKit snaps a pulled offset back on pages that switch the bounce off.
            scroll.contentOffset = CGPoint(x: start.x, y: top)
            let next = Pull(progress: armed ? 1 : min(depth / Self.pullArm, 0.99),
                            choice: dx < -48 ? .newTab : dx > 48 ? .close : .reload, dx: dx, depth: shown)
            if armed, pull.map({ $0.progress < 1 || $0.choice != next.choice }) ?? true {
                UISelectionFeedbackGenerator().selectionChanged()
            }
            pull = next
        default:
            pullStart = nil
            if pan.state == .ended, let pull, pull.progress >= 1, pullAnchor != nil {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                onPull(pull.choice)
            }
            retract()
        }
    }

    /// Lets go: the tab slides back up and the strip folds away with it, so the Space never shows between them.
    private func retract() {
        pullAnchor = nil
        // Already folding (or folded and waiting on a load): its own Task clears it.
        guard let pull, pull.depth > 0 else { return }
        retracts += 1
        let mine = retracts
        withAnimation(.smooth(duration: 0.25)) { self.pull?.depth = 0 }
        // Gone once folded, unless a new pull has started meanwhile. A reloading page leaves the
        // strip under the status bar see-through for a few frames, so the folded strip (which
        // still paints that strip in the page's colour) stays until the load is done.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.3))
            for _ in 0..<50 where self?.view?.isLoading == true { try? await Task.sleep(for: .seconds(0.1)) }
            // Only the latest fold clears it: an earlier one mustn't cut a later pull's fold short.
            if self?.retracts == mine, self?.pull?.depth == 0 { self?.pull = nil }
        }
    }
    private var retracts = 0

    /// Reads the edges again shortly, once whatever's moving has settled; repeated calls coalesce.
    /// Each call only moves the deadline, so scrolling doesn't make a task per frame.
    private var sampleTask: Task<Void, Never>?
    @ObservationIgnored private var sampleAt = ContinuousClock.now
    @ObservationIgnored private var sampledHalf = false
    func sampleSoon(after delay: Double = 0.4) {
        sampleAt = .now + .seconds(delay)
        guard sampleTask == nil else { return }
        sampleTask = Task { [weak self] in
            while let at = self?.sampleAt, at > .now { try? await Task.sleep(until: at, clock: .continuous) }
            self?.sampleTask = nil
            self?.sampleEdges()
        }
    }

    /// Reload, for the page on screen; a tab whose first load failed has none, so it loads its address again.
    /// One whose process died, or that couldn't load after a relaunch, has no address left but keeps its
    /// place in the list: going there brings its scroll position back, and doesn't list it twice.
    func reload(keepingReader: Bool = false) {
        // The article is the old copy's.
        if !keepingReader { reading = nil }
        // Asked for here, so its questions ask even after a Cancel.
        typed = webView.url ?? url; guessed = false
        if webView.url != nil { webView.reload() }
        else if let page = webView.backForwardList.currentItem { returning = true; webView.go(to: page) }
        else { webView.load(URLRequest(url: url)) }
    }

    /// Find on Page searches the page itself, so Reader steps aside.
    func find() {
        reading = nil
        webView.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    /// Counts changes to the site's size: the settings that keep it can't be observed.
    private var textSizeChanges = 0
    /// The page's text size: the site's, or this tab's own in Incognito.
    var textSize: CGFloat { _ = textSizeChanges; return zoom ?? SitePrefs.zoom(url) }
    /// Safari's aA: a step smaller or larger, or nil for 100%. Reader has its own size, for every article.
    func stepTextSize(_ step: Int?) {
        if reading != nil {
            let current = CGFloat(UserDefaults.standard.object(forKey: "readerSize") as? Double ?? 1)
            let next = Double(SitePrefs.zoom(from: current, step: step))
            return withAnimation(.smooth(duration: 0.2)) { UserDefaults.standard.set(next, forKey: "readerSize") }
        }
        let next = SitePrefs.zoom(from: textSize, step: step)
        SitePrefs.applyZoom(next, to: webView)
        if isPrivate { zoom = next } else { SitePrefs.setZoom(next, for: url) }
        textSizeChanges += 1
    }

    /// The page fills the screen (a video, a game): WebKit has it in a window of its own, over everything of Vane's.
    var isFullscreen: Bool { view.map { $0.fullscreenState != .notInFullscreen } ?? false }
    func leaveFullscreen() { if isFullscreen { view?.closeAllMediaPresentations {} } }

    /// The page is loading again because iOS ended it or put it away, not because you asked.
    @ObservationIgnored var returning = false
    /// Set when the web content process died while the tab was out of view.
    @ObservationIgnored var recoverWhenShown = false
    @ObservationIgnored private var lastRecovery = Date.distantPast
    /// Brings a page back after its web content process died. A page that kills its process
    /// again within 10 s stays as it is, so a page that always crashes can't reload forever.
    /// One left waiting out of view always gets its turn: that is once each time it is shown.
    func recover() {
        let waited = recoverWhenShown
        recoverWhenShown = false
        guard view != nil, waited || Date.now.timeIntervalSince(lastRecovery) > 10 else { return }
        lastRecovery = .now
        reload(keepingReader: true)
    }

    private func scrolled(_ scroll: UIScrollView) {
        let y = scroll.contentOffset.y + scroll.adjustedContentInset.top
        defer { lastOffset = y }
        // Pages change colour as they scroll (headers, banners): keep the strips matching.
        sampleSoon(after: 0.25)
        guard scroll.isTracking || scroll.isDecelerating else { return }
        let atEnd = y + scroll.bounds.height >= scroll.contentSize.height + scroll.adjustedContentInset.bottom - 4
        let next = y < 40 || atEnd ? false : y - lastOffset > 6 ? true : y - lastOffset < -6 ? false : collapsed
        if next != collapsed { withAnimation(.smooth(duration: 0.3)) { collapsed = next } }
    }

    /// What follows WebKit's "(KHTML, like Gecko)" in the user agent, as in Safari:
    /// `Version/27.0 Mobile/15E148 Safari/604.1`. WebKit's default stops at `Mobile/15E148`,
    /// and sites that look for "Safari" to pick their phone layout then serve the desktop one.
    nonisolated static let userAgentSuffix = userAgentSuffix(ProcessInfo.processInfo.operatingSystemVersion)
    nonisolated static func userAgentSuffix(_ os: OperatingSystemVersion) -> String {
        "Version/\(os.majorVersion).\(os.minorVersion) Mobile/15E148 Safari/604.1"
    }
    /// The iPad's own, for "Request Mobile Site"; Safari's OS token has stayed at 18_7 since iOS 26.
    nonisolated static let padUserAgent = "Mozilla/5.0 (iPad; CPU OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) " + userAgentSuffix
    /// Safari's "Request Desktop Website" user agent: the Mac one, whose OS token Apple keeps at 10_15_7.
    nonisolated static let desktopUserAgent = desktopUserAgent(ProcessInfo.processInfo.operatingSystemVersion)
    nonisolated static func desktopUserAgent(_ os: OperatingSystemVersion) -> String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(os.majorVersion).\(os.minorVersion) Safari/605.1.15"
    }

    /// A load still on its way: not on screen yet, so not shown yet. An address the page took
    /// on itself while loading (`pushState`) is already the current one in WebKit's list. So is
    /// where history.back() leads, before that page is there: `provisional` tells them apart.
    nonisolated static func pending(_ url: URL, loading: Bool, provisional: Bool, current: URL?) -> Bool { loading && (provisional || url != current) }

    /// A page committed. A different one has its own title, or its host until (or unless, as with a PDF) it has one.
    func commit(_ u: URL, title: String?) {
        // A fresh page, or the same one reloaded: in its own language either way.
        translation = nil
        if u != committed { self.title = title.flatMap { $0.isEmpty ? nil : $0 } ?? u.host() ?? u.absoluteString }
        committed = u
        show(u)
    }

    /// The page on screen changed address: committed, or moved within its own site.
    func show(_ u: URL) {
        // Going to another page leaves Reader and Translate Page; a same-document one gets its own
        // text back. A place further down this page (a footnote, a table of contents) is not another.
        if u != url {
            // The history saved at the last trip to the background ends on the page before this one.
            try? FileManager.default.removeItem(at: Self.stateFile(id))
            reading = nil
            if translation != nil, u.absoluteString.prefix(while: { $0 != "#" }) != url.absoluteString.prefix(while: { $0 != "#" }) {
                translation = nil
                view?.evaluateJavaScript(PageTranslator.restoreJS, in: nil, in: PageTranslator.world) { _ in }
            }
        }
        url = u; onChange()
    }

    func sampleEdges() {
        guard let view, view.bounds.height > 4 else { return }
        let config = WKSnapshotConfiguration()
        // A 2-point strip a little inside the edge, at full size (a scaled-down strip this thin comes back empty).
        config.rect = CGRect(x: 0, y: view.safeAreaInsets.top + 2, width: view.bounds.width, height: 2)
        view.takeSnapshot(with: config) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let color = image.flatMap(Self.average) else { return }
                self?.pageColor = color
            }
        }
    }

    /// The page's background along a strip: the commonest colour across it, so text and
    /// pictures in the row don't tint the result (an average would turn white-with-text grey).
    nonisolated static func average(_ image: UIImage) -> UIColor? {
        guard let cg = image.cgImage else { return nil }
        let width = 24
        var pixels = [UInt8](repeating: 0, count: width * 4)
        guard let context = CGContext(data: &pixels, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: 1))
        var counts: [UInt32: Int] = [:]
        for x in 0..<width {
            let key = UInt32(pixels[x * 4]) << 16 | UInt32(pixels[x * 4 + 1]) << 8 | UInt32(pixels[x * 4 + 2])
            counts[key, default: 0] += 1
        }
        guard let key = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        return UIColor(red: CGFloat(key >> 16 & 0xFF) / 255, green: CGFloat(key >> 8 & 0xFF) / 255, blue: CGFloat(key & 0xFF) / 255, alpha: 1)
    }

    /// Keeps a picture of the page for its card; called as the tab goes out of view.
    func takeSnapshot() {
        guard let view, let window = view.window else { return }
        let config = WKSnapshotConfiguration()
        // About 600 pixels wide whatever the screen's scale (the width is in points): enough for a
        // card at most 300 points wide, a third of the memory of a full-scale one on a 3x screen.
        config.snapshotWidth = NSNumber(value: 600 / window.screen.scale)
        view.takeSnapshot(with: config) { [weak self] image, _ in
            MainActor.assumeIsolated { if let image { self?.snapshot = image } }
        }
    }

    func article() async -> Article? {
        guard let view else { return nil }
        let result = try? await view.callAsyncJavaScript(Article.script, contentWorld: .world(name: "vane-reader"))
        guard let object = result as? [String: Any], let title = object["title"] as? String,
              let raw = object["blocks"] as? [[String: Any]] else { return nil }
        let blocks = raw.prefix(5000).compactMap { block -> Article.Block? in
            guard let text = block["text"] as? String, !text.isEmpty else { return nil }
            return Article.Block(heading: block["heading"] as? Bool == true, text: String(text.prefix(20000)))
        }
        // ponytail: "enough text" is a 600-character floor; tune if short articles are refused.
        guard blocks.filter({ !$0.heading }).reduce(0, { $0 + $1.text.count }) >= 600 else { return nil }
        return Article(title: title, site: url.host() ?? "", blocks: blocks, rtl: object["rtl"] as? Bool == true)
    }
}

struct Article: Hashable, Identifiable {
    var id: Self { self }
    struct Block: Hashable { var heading: Bool; var text: String }
    var title: String, site: String, blocks: [Block]
    /// Arabic, Hebrew, Persian: set from the right, as the page is.
    var rtl = false
    /// ponytail: 230 words a minute, an adult's usual pace. Counted as each language has them: Chinese,
    /// Japanese and Thai put no spaces between theirs.
    var minutes: Int {
        var words = 0
        for text in blocks.map(\.text) {
            text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in words += 1 }
        }
        return max(1, words / 230)
    }
    /// Picks the element whose paragraphs hold the most text, then reads its headings and
    /// paragraphs in order. ponytail: a cut-down Readability; port the Mac's Reader scoring
    /// if real articles come out wrong.
    static let script = """
    const candidates = new Map();
    // Folded away, as Wikipedia's sections are on a phone, is still there to read; hidden is not.
    const shown = p => p.checkVisibility() || !!p.closest('details,[hidden="until-found" i],[class*="collapsible" i]');
    for (const p of document.querySelectorAll('p')) {
      const parent = p.parentElement; if (!parent || !shown(p)) continue;
      candidates.set(parent, (candidates.get(parent) || 0) + p.innerText.trim().length);
    }
    let best = null, score = 0;
    for (const [node, length] of candidates) if (length > score) { best = node; score = length; }
    if (!best) return null;
    // Pictures, adverts and section boxes cut many articles into pieces, each the parent of its own
    // paragraphs: then the smallest box with nearly all of them, in <article> or, without one, <main>.
    // Not on a front page, a list of other articles.
    const articles = document.querySelectorAll('article'), within = best.closest('article');
    const scope = within || (articles.length > 1 ? null : document.querySelector('main,[role=main]') || articles[0]);
    if (scope && location.pathname !== '/') {
      const inside = [...scope.querySelectorAll('p')].filter(p => {
        const beside = p.closest('a,nav,aside,footer,form,[role=navigation],#comments,.comments');
        return (!beside || beside.contains(scope)) && shown(p);
      }).map(p => [p, p.innerText.trim().length]);
      const text = box => inside.reduce((sum, [p, length]) => sum + (box.contains(p) ? length : 0), 0);
      const all = text(scope);
      if (text(best) < all * (within ? 0.8 : 0.7)) {
        for (let box = scope; box; box = [...box.children].find(child => text(child) >= all * 0.9)) best = box;
      }
    }
    const blocks = [];
    let whole = null;  // the last text taken: a quote's or a list item's paragraphs are in it already
    for (const node of best.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre')) {
      // Only inside the article: a page wrapper with a generic class like sidebar must not hide it all.
      const skip = node.closest('nav,aside,footer,form,figure figcaption,#toc,.toc,.vector-toc,[role=navigation],.navbox,.reflist,.mw-editsection,.infobox,.hatnote,.sidebar,.metadata');
      if (skip && best.contains(skip)) continue;
      if (whole?.contains(node) || (node.tagName !== 'LI' && !shown(node))) continue;
      // An item with a list of its own: its words here, that list's items after it.
      const lists = node.tagName === 'LI' ? [...node.querySelectorAll('ul,ol')].filter(l => l.parentElement.closest('li') === node) : [];
      if (lists.length && [...node.querySelectorAll('p')].some(p => p.closest('li') === node)) continue;
      // Data tables (with headers or a caption, like an infobox) don't read as prose; layout tables do.
      const table = node.closest('table');
      if (table && best.contains(table) && table.querySelector('th,caption')) continue;
      let text = node.innerText.trim();
      for (const list of lists.reverse()) {  // from the end: "Area codes" has the item "A" in it too
        if (node.checkVisibility() && !list.checkVisibility()) continue;  // a folded list is not in it
        const words = list.innerText.trim(), at = text.lastIndexOf(words);
        if (at < 0) continue;
        text = text.slice(0, at) + text.slice(at + words.length);
      }
      // Citation markers like [12] read as noise without the reference list.
      // innerText, not a clone's textContent, so hidden math and line breaks stay as rendered.
      for (const sup of node.querySelectorAll('sup.reference')) text = text.replace(sup.innerText.trim(), '');
      text = text.trim();
      if (!text) continue;
      blocks.push({ heading: /^H/.test(node.tagName), text });
      if (!lists.length) whole = node;
    }
    const heading = document.querySelector('h1');
    return { title: (heading && heading.innerText.trim()) || document.title, blocks, rtl: getComputedStyle(best).direction === 'rtl' };
    """
}

/// Forwards the scroll view's pan to the tab, which isn't an NSObject.
@MainActor final class PullTracker: NSObject {
    let handler: (UIPanGestureRecognizer) -> Void
    let finger = FingerX()
    init(_ handler: @escaping (UIPanGestureRecognizer) -> Void) { self.handler = handler }
    @objc func fire(_ pan: UIPanGestureRecognizer) { handler(pan) }
}

/// Watches where one finger is on screen without ever recognising, so it never takes a touch from the page.
final class FingerX: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private(set) var x: CGFloat?
    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { x = touches.first?.location(in: nil).x }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { x = touches.first?.location(in: nil).x }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { x = nil; state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { x = nil; state = .failed }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Links that ask for a new window (target=_blank) open in the same tab; a window a script opens
/// gets a tab of its own, which the script can talk to. A long-pressed link offers a new tab.
final class PopupOpener: NSObject, WKUIDelegate {
    @MainActor static let shared = PopupOpener()
    /// Opens a URL in a new tab, shown at once or left behind this one; set by the browser.
    @MainActor var openInNewTab: (_ url: URL, _ show: Bool) -> Void = { _, _ in }
    /// Makes a tab for a script's window; set by the browser.
    @MainActor var openWindow: (WKWebViewConfiguration, Tab) -> WKWebView? = { _, _ in nil }
    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        guard let url = elementInfo.linkURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in
            UIMenu(children: [
                UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in
                    MainActor.assumeIsolated { PopupOpener.shared.openInNewTab(url, true) }
                },
                UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.url = url },
            ] + suggested)
        }
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A pop-up from the page itself replaces it, as before; one from an embedded frame
        // (an ad, say) may not navigate the page it sits in, so it gets a tab of its own.
        guard navigationAction.targetFrame == nil else { return nil }
        let address = navigationAction.request.url, scheme = address?.scheme?.lowercased() ?? ""
        // window.open: a sign-in or payment page reports back to the page that opened it, and
        // `window.open('')` is sent somewhere later. A form's POST too: loading it from here
        // would lose what was filled in. WebKit loads these itself.
        if navigationAction.navigationType == .other || navigationAction.request.httpMethod == "POST",
           ["http", "https", "blob", "about", ""].contains(scheme), let tab = (webView.navigationDelegate as? PageDelegate)?.tab {
            return PopupOpener.shared.openWindow(configuration, tab)
        }
        // Web pages only: loading the page's own data: pop-up from here would get past
        // WebKit's block on pages sending themselves to a top-level data: URL.
        guard let url = address else { return nil }
        // `window.open('mailto:…')`: WebKit asks about these here only, not as a page to load.
        if !PageDelegate.webSchemes.contains(scheme) {
            (webView.navigationDelegate as? PageDelegate)?.appLink(url, from: navigationAction)
            return nil
        }
        // blob: too from the page itself — a PDF it just made — which WebKit lets it open anyway.
        if navigationAction.sourceFrame.isMainFrame, ["http", "https", "blob"].contains(scheme) {
            // The load below no longer carries the tap that asked for it.
            if PageDelegate.tapped(navigationAction), let tab = (webView.navigationDelegate as? PageDelegate)?.tab {
                tab.typed = url; tab.guessed = false
            }
            webView.load(navigationAction.request)
        }
        else if ["http", "https"].contains(scheme) { PopupOpener.shared.openInNewTab(url, true) }
        return nil
    }
    /// window.close(), which only a window a script opened may do.
    func webViewDidClose(_ webView: WKWebView) { (webView.navigationDelegate as? PageDelegate)?.tab?.onDownloadOnly() }

    // Without these WebKit answers for you: alert() is lost and confirm() is always Cancel.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        guard let page = webView.navigationDelegate as? PageDelegate else { return completionHandler() }
        page.dialog(message, from: frame, in: webView, cancellable: false) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard let page = webView.navigationDelegate as? PageDelegate else { return completionHandler(false) }
        page.dialog(message, from: frame, in: webView) { completionHandler($0 != nil) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        guard let page = webView.navigationDelegate as? PageDelegate else { return completionHandler(nil) }
        page.dialog(prompt, from: frame, in: webView, field: WebAppRules.fieldText(defaultText), then: completionHandler)
    }
}

struct Visit: Codable, Hashable { var url: URL; var title: String; var at: Date }
/// A tab put away after sitting unopened, as Arc Search does; reopened from the tab switcher's archive.
struct Archived: Codable, Hashable, Identifiable { var id: UUID; var spaceID: UUID; var url: URL; var title: String; var at: Date }

@MainActor @Observable final class Browser {
    private(set) var tabs: [Tab] = []
    var selectedID: UUID?
    var spaceID: UUID {
        // Incognito never outlives the app: a relaunch starts in the Space you came from.
        didSet { if spaceID != SpaceRow.incognito.id { UserDefaults.standard.set(spaceID.uuidString, forKey: "space") } }
    }
    private(set) var history: [Visit] = []
    private(set) var archived: [Archived] = []
    /// Seconds a tab can sit unopened before it's archived; 0 keeps tabs open.
    var archiveAfter: Double { didSet { UserDefaults.standard.set(archiveAfter, forKey: "archiveAfter"); archiveIdle() } }
    var engine: SearchEngine { didSet { UserDefaults.standard.set(engine.rawValue, forKey: "engine") } }
    var blocksAds = Blocker.enabled { didSet { Blocker.enabled = blocksAds } }
    enum Editing { case current, newTab }
    /// The address field is open: for the page on screen, or for a new tab.
    var editing: Editing?
    /// What's typed in the address field while editing.
    var query = ""
    /// When a link from another app last arrived, so search doesn't open over it and open sheets step aside.
    var externalOpen: Date?
    /// The Space to go back to when Incognito is switched off.
    private(set) var beforeIncognito: UUID?
    /// The page on screen then, to return to when the search sheet's switch goes on and off again.
    private var tabBeforeIncognito: UUID?
    var onTabsChanged: () -> Void = {}
    /// A page visited, and the Space it was in.
    var onVisit: (Visit, UUID) -> Void = { _, _ in }
    /// History from other devices, when history sync is on.
    var syncedHistory: () -> [Visit] = { [] }
    /// Both lists are kept newest first, so they're merged rather than sorted again on every keystroke.
    var allHistory: [Visit] {
        let synced = syncedHistory()
        guard !synced.isEmpty else { return history }
        var merged: [Visit] = []
        merged.reserveCapacity(history.count + synced.count)
        // What this device published before it took a new identity (`ICloudJournal.sharesDevice`) comes
        // back as another's: listed once. As in `forget(published:)`, its time may be a moment later.
        func add(_ visit: Visit) {
            if let last = merged.last, last.at.timeIntervalSince(visit.at) < 15, last.url == visit.url { return }
            merged.append(visit)
        }
        var (i, j) = (0, 0)
        while i < history.count, j < synced.count {
            if history[i].at >= synced[j].at { add(history[i]); i += 1 } else { add(synced[j]); j += 1 }
        }
        for visit in history[i...] { add(visit) }
        for visit in synced[j...] { add(visit) }
        return merged
    }
    /// One in-memory store shared by Incognito tabs (so a sign-in carries across them),
    /// replaced with a fresh one when the last Incognito tab closes.
    static var privateStore = WKWebsiteDataStore.nonPersistent()
    private let tabsFile = Store.directory.appending(path: "tabs.json")
    private let historyFile = Store.directory.appending(path: "history.json")
    private let archiveFile = Store.directory.appending(path: "archive.json")

    init() {
        let space = UserDefaults.standard.string(forKey: "space").flatMap(UUID.init(uuidString:))
        spaceID = space == SpaceRow.incognito.id ? Local.space : space ?? Local.space
        engine = UserDefaults.standard.string(forKey: "engine").flatMap(SearchEngine.init(rawValue:)) ?? .google
        archiveAfter = UserDefaults.standard.object(forKey: "archiveAfter") as? Double ?? 86_400
        tabs = Store.list(Tab.Saved.self, in: tabsFile).map(Tab.init).filter { !$0.isPrivate }; tabs.forEach(watch)
        history = Store.list(Visit.self, in: historyFile)
        archived = Store.list(Archived.self, in: archiveFile)
        PopupOpener.shared.openInNewTab = { [weak self] url, show in self?.open(url, show: show) }
        PopupOpener.shared.openWindow = { [weak self] configuration, opener in self?.openWindow(configuration, from: opener) }
        selectedID = UserDefaults.standard.string(forKey: "tab").flatMap(UUID.init(uuidString:))
        if selected?.spaceID != spaceID { selectedID = nil }
        Blocker.start()
    }

    var selected: Tab? { tabs.first { $0.id == selectedID } }
    /// Without the ones behind a locked folder: that folder is the way back to them.
    var spaceTabs: [Tab] { tabs.filter { $0.spaceID == spaceID && !isBehindFolder($0) } }
    /// The addresses of the pins in locked folders.
    var lockedHomes: () -> Set<URL> = { [] }
    /// By sync or Handoff. A locked folder's page stays here, open or not, as on the Mac.
    func goesToOtherDevices(_ tab: Tab) -> Bool {
        !tab.isPrivate && ["http", "https"].contains(tab.url.scheme ?? "") && !tab.url.isTooLongToKeep
            && !isFromLockedFolder(tab)
    }
    private func isFromLockedFolder(_ tab: Tab) -> Bool { (tab.home ?? tab.folder).map(lockedHomes().contains) == true }
    /// Tabs opened from their pin since Vane last left the screen.
    private var opened: Set<UUID> = []
    /// Whether a favourite, or a pin outside a locked folder, opens this page in this Space: then it opens this very tab.
    var opensFreely: (URL, UUID) -> Bool = { _, _ in false }
    private func isBehindFolder(_ tab: Tab) -> Bool {
        guard !opened.contains(tab.id), isFromLockedFolder(tab), let home = tab.home ?? tab.folder else { return false }
        return !opensFreely(home, tab.spaceID)
    }
    /// Vane comes back on screen: a locked folder's tabs are behind it again, live as they are, as its row locks.
    func lockFolders() {
        opened = []
        closed.removeAll { ($0.saved.home ?? $0.saved.folder).map(lockedHomes().contains) == true }
        if let selected, isBehindFolder(selected) {
            if editing == .current { editing = nil }
            select(nil, snapshot: false)
        }
    }
    /// The tab you were on, or opened, before this one, in this Space: a flick up on the bar's tab stack swaps to it.
    var previous: Tab? { spaceTabs.filter { $0.id != selectedID }.max { $0.active < $1.active } }

    /// `snapshot: false` when the search sheet's keyboard is up: the picture taken as the sheet opened stays.
    func select(_ tab: Tab?, snapshot: Bool = true) {
        if tab?.id != selectedID {
            if snapshot { selected?.takeSnapshot() }
            selected?.leaveFullscreen()
            selected?.active = .now
            // Each tab shows with its bar out; a shrunk bar is about the page that was scrolled.
            tab?.collapsed = false
        }
        tab?.active = .now
        selectedID = tab?.id
        UserDefaults.standard.set(tab?.id.uuidString, forKey: "tab")
        // Keeps the last-seen times on disk, so a tab just looked at isn't archived after a relaunch.
        // Only the times changed, which other devices don't see: no sync for this.
        save(sync: false)
    }

    /// The tab after or before the one on screen, round at the ends; the newest when none is.
    func selectNext(_ step: Int) {
        let tabs = spaceTabs
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == selectedID }.map { ($0 + step + tabs.count) % tabs.count }
        select(tabs[index ?? tabs.count - 1])
    }

    /// Favourites and pinned links return to the tab they opened, like on the Mac. `shared` is
    /// the other Spaces a favourite belongs to (its profile's): it is one tab, and it follows you.
    /// `show: false` loads a new tab behind the one on screen.
    func open(_ url: URL, home: URL? = nil, shared: [UUID] = [], newTab: Bool = true, show: Bool = true) {
        // Whatever opens a page (a link from another app, a favourite) closes the search sheet over it.
        let searching = editing != nil
        editing = nil
        if let home { opened.formUnion(tabs.filter { $0.folder == home }.map(\.id)) }
        if let home, let existing = tabs.first(where: { $0.home == home && $0.spaceID == spaceID })
            ?? tabs.first(where: { $0.home == home && shared.contains($0.spaceID) }) {
            existing.spaceID = spaceID
            opened.insert(existing.id)
            return select(existing, snapshot: !searching)
        }
        if !newTab, let tab = selected {
            tab.reading = nil
            tab.webView.load(URLRequest(url: url))
            return
        }
        let tab = Tab(.init(id: UUID(), spaceID: spaceID, url: url, title: url.host(percentEncoded: false) ?? url.absoluteString, home: home))
        watch(tab)
        opened.insert(tab.id)
        tabs.append(tab)
        if show { select(tab, snapshot: !searching) } else {
            // The size it will be shown at: a page may measure itself as it loads.
            let web = tab.webView
            if let shown = selected, shown.isLoaded { web.frame = shown.webView.bounds }
        }
        save()
    }
    /// A tab for a window the opener's script asked for. WebKit loads it, so the two pages can
    /// talk. Blank until its page commits, as any address is (see `pending`).
    private func openWindow(_ configuration: WKWebViewConfiguration, from opener: Tab) -> WKWebView? {
        guard tabs.contains(where: { $0.id == opener.id }) else { return nil }
        let tab = Tab(.init(id: UUID(), spaceID: opener.spaceID, url: URL(string: "about:blank")!, title: "New Tab", home: nil))
        tab.popup = configuration
        tab.opener = opener.id
        tab.folder = opener.home ?? opener.folder
        opened.insert(tab.id)
        watch(tab)
        tabs.append(tab)
        let web = tab.webView
        if opener.id == selectedID { select(tab) }
        save()
        return web
    }
    func close(_ tab: Tab) {
        // Gone already: its page closed itself as you did, or its card was flicked twice on the way out.
        guard tabs.contains(where: { $0 === tab }) else { return }
        tab.leaveFullscreen()
        tabs.removeAll { $0.id == tab.id }
        // A translation running for it would keep its page, and any sound it plays, alive until done.
        tab.translation = nil
        // Kept for Reopen Closed Tab, with its back and forward list; Incognito's go for good.
        if !tab.isPrivate {
            // A tab not shown since relaunch has its list only in its file.
            closed.append(Closed(saved: tab.saved, state: tab.interactionState ?? Tab.savedState(tab.id)))
            if closed.count > 20 { closed.removeFirst(closed.count - 20) }
        }
        try? FileManager.default.removeItem(at: Tab.stateFile(tab.id))
        forgetPrivateData()
        // The address being edited was this tab's.
        if selectedID == tab.id, editing == .current { editing = nil }
        if selectedID == tab.id { select(spaceTabs.first { $0.id == tab.opener } ?? spaceTabs.last) }
        save()
    }
    func closeTabs(in space: UUID) {
        // As in `close`: a running translation would keep the page, and its sound, alive.
        for tab in tabs where tab.spaceID == space { tab.translation = nil; try? FileManager.default.removeItem(at: Tab.stateFile(tab.id)) }
        closed.removeAll { $0.saved.spaceID == space }
        tabs.removeAll { $0.spaceID == space }
        forgetPrivateData()
        archived.removeAll { $0.spaceID == space }; saveArchive()
        if selected == nil { select(nil) }
        save()
    }
    /// Tabs closed this session, newest last. Memory only.
    struct Closed { var saved: Tab.Saved; var state: Any? }
    private(set) var closed: [Closed] = []
    /// The last closed tab back, with its back and forward list, in the Space on screen; in its
    /// own if that one belongs to another profile, whose sign-ins it needs.
    func reopenClosed(_ id: UUID? = nil) {
        let found = id.map { id in closed.lastIndex { $0.saved.id == id } } ?? closed.indices.last
        guard let index = found else { return }
        let item = closed.remove(at: index)
        var saved = item.saved
        let here = spaceID == SpaceRow.incognito.id ? beforeIncognito ?? Local.space : spaceID
        let own = ProfileStores.profile(saved.spaceID)
        if own == nil || ProfileStores.identifier(for: own) == ProfileStores.identifier(for: ProfileStores.profile(here)) { saved.spaceID = here }
        if saved.spaceID != spaceID { switchSpace(saved.spaceID) }
        saved.active = .now
        let tab = Tab(saved)
        tab.restoreState = item.state
        watch(tab)
        tabs.append(tab)
        let searching = editing != nil
        editing = nil
        select(tab, snapshot: !searching)
        save()
    }

    /// Low on memory: pages out of view let their web views go. Each keeps its picture and
    /// history, and loads again where it was when next opened. Music or a video playing out of
    /// view keeps its page, and so do a script's window and the page that opened it: a sign-in
    /// has to report back.
    func unloadHidden() {
        let open = Set(tabs.map(\.id)), openers = Set(tabs.compactMap(\.opener))
        for tab in tabs where tab.id != selectedID && !openers.contains(tab.id) && tab.opener.map(open.contains) != true {
            Task { if await !tab.playing(), tab.id != selectedID { tab.unload() } }
        }
    }

    /// Tabs left in a Space that's gone (deleted on another device, or dropped with an Apple
    /// Account change) move to `fallback`, as does the Space on screen, so none are unreachable.
    func adoptTabs(keeping spaces: Set<UUID>, fallback: UUID) {
        let live = spaces.union([SpaceRow.incognito.id])
        var moved = false
        for tab in tabs where !live.contains(tab.spaceID) { tab.spaceID = fallback; moved = true }
        for index in archived.indices where !live.contains(archived[index].spaceID) { archived[index].spaceID = fallback; moved = true }
        if moved { save(); saveArchive() }
        // Moved just now, or with its Space on the Mac.
        for tab in tabs { tab.followProfile() }
        // Reopen Closed Tab in Incognito goes back to it, which must not be a Space gone now.
        if let before = beforeIncognito, !live.contains(before) { beforeIncognito = fallback }
        guard !live.contains(spaceID) else { return }
        // The page on screen moved with its Space's tabs, so it stays on screen.
        if selected != nil { spaceID = fallback } else { switchSpace(fallback) }
    }
    /// On the Spaces home you stay on the home; on a page you land on that Space's last tab.
    func switchSpace(_ id: UUID) {
        // Already there (New Incognito Tab in Incognito): the page on screen stays.
        guard id != spaceID else { return }
        let home = selectedID == nil
        // Leaving Incognito with the search sheet open is its switch: back to the page under the sheet.
        let back = editing != nil && spaceID == SpaceRow.incognito.id ? tabs.first { $0.id == tabBeforeIncognito && $0.spaceID == id && !isBehindFolder($0) } : nil
        if id == SpaceRow.incognito.id { beforeIncognito = spaceID; tabBeforeIncognito = selectedID }
        spaceID = id
        select(back ?? (home ? nil : spaceTabs.last), snapshot: editing == nil)
    }

    /// Opens what was picked or typed in the address field, then closes it.
    func go(_ url: URL?) {
        guard let url else { return }
        open(url, newTab: editing == .newTab || selected == nil)
        selected?.typed = url
        selected?.guessed = false
        editing = nil
    }
    /// Another app's address, as a QR code may hold.
    nonisolated static func otherApp(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "sms: what is it" is a question; "tel:+90 555 123" is a number.
        guard !text.contains(": "), let url = URL(string: text),
              ["mailto", "tel", "sms", "facetime", "facetime-audio"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
    /// Typed text, read as `destination(for:)` does. A bare address Vane sent to https itself may
    /// offer its http version if nothing answers there (PageDelegate).
    func go(typed text: String) {
        if let url = Self.otherApp(text) {
            editing = nil
            UIApplication.shared.open(url)
            return
        }
        let url = destination(for: text)
        go(url)
        if let url, url == Self.guess(text) { selected?.guessed = true }
    }

    /// A scanned code: an address opens, anything else (a Wi-Fi network, a contact) waits in the field to be read first.
    func scanned(_ code: String) {
        let search = destination(for: code) == engine.url(for: code.trimmingCharacters(in: .whitespacesAndNewlines))
        if search, Self.otherApp(code) == nil { query = code; unsent = code } else { go(typed: code) }
    }
    /// What a code said, which goes to no search engine for its completions while it stands as it is.
    @ObservationIgnored private(set) var unsent: String?

    /// Text from the address field: a URL if it looks like one, otherwise a search.
    func destination(for text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(page: text), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host() != nil { return url }
        return Self.guess(text) ?? engine.url(for: text)
    }
    /// An address typed without a scheme: https first.
    private static func guess(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return AddressText.looksLikeHost(text) ? URL(page: "https://" + text) : nil
    }
    /// Typed text by its words. The keyboard's own suggestions leave a space after theirs.
    static func words(_ text: String) -> [Substring] { TextMatch.fold(text).split(whereSeparator: \.isWhitespace) }
    /// Whether a page's address or title has each of the words, in any order.
    static func has(_ words: [Substring], _ url: URL, _ title: String) -> Bool {
        let address = TextMatch.fold(url.absoluteString), title = TextMatch.fold(title)
        return words.allSatisfy { address.contains($0) || title.contains($0) }
    }
    func suggestions(for text: String, limit: Int = 8) -> [Visit] {
        let words = Self.words(text)
        guard !words.isEmpty else { return [] }
        // Not a lazy filter: one that remembers what it saw gives another answer when it is read a second time.
        var seen = Set<URL>(), found: [Visit] = []
        // A page already listed is passed over before its texts are searched again.
        for visit in allHistory where !seen.contains(visit.url) && Self.has(words, visit.url, visit.title) {
            seen.insert(visit.url)
            found.append(visit)
            if found.count == limit { break }
        }
        return found
    }
    /// What the search sheet lists. When newer pages have filled the list, what was typed as it stands leads:
    /// a page with those words together, or the front page of the site you are typing. Without it, a
    /// site you read every day was never offered itself.
    func matches(for text: String) -> [Visit] {
        let found = suggestions(for: text), words = Self.words(text)
        guard found.count == 8, let name = words.first.map({ String($0) }) else { return found }
        let phrase = [Substring(words.joined(separator: " "))]
        guard let first = allHistory.first(where: { visit in
            if words.count > 1 { return Self.has(phrase, visit.url, visit.title) }
            guard visit.url.path().count < 2, visit.url.query() == nil else { return false }
            let host = "." + URL.shownHost(visit.url.host()?.lowercased() ?? "")
            // Not its ending: "co" is not the name of every .com or .com.tr site.
            guard let at = host.range(of: "." + name)?.lowerBound else { return false }
            let ending = host.firstRange(of: /\.((com?|org|net|gov|edu|ac)\.[a-z]{2}|[^.]*)$/)!.lowerBound
            return at == host.startIndex || at < ending
        }) else { return found }
        return [first] + found.filter { $0.url != first.url }.prefix(7)
    }
    /// The pages visited last, newest first, each once.
    func recentPages(_ limit: Int) -> [Visit] {
        var seen = Set<URL>(), found: [Visit] = []
        for visit in allHistory where seen.insert(visit.url).inserted {
            found.append(visit)
            if found.count == limit { break }
        }
        return found
    }
    /// Takes one page out of this device's history, every visit to it.
    func forget(_ visit: Visit) {
        history.removeAll { $0.url == visit.url }
        saveHistory()
        forgetClosed([visit.url])
    }
    /// Closed tabs are history too (`clearHistory`): Reopen Closed Tab has none on a deleted page.
    private func forgetClosed(_ pages: Set<URL>) {
        closed.removeAll { pages.contains($0.saved.url.withoutSignIn ?? $0.saved.url) }
    }

    /// Takes out visits made here that another device deleted, or cleared with its history.
    func forget(published: [Visit]) {
        let times = Dictionary(grouping: published, by: \.url)
        // Not to the second: a version before this one dated them when they were published, a moment later.
        history.removeAll { visit in times[visit.url]?.contains { abs($0.at.timeIntervalSince(visit.at)) < 15 } == true }
        saveHistory()
        forgetClosed(Set(times.keys).subtracting(allHistory.map(\.url)))
    }

    /// The tab on screen becomes the favourite's or pin's own, so tapping that link returns to it.
    func keep(_ tab: Tab) { tab.home = tab.url; save() }
    /// A removed favourite or pin keeps its tabs no longer: they archive like any other.
    /// ponytail: clears the url's other keep too (a pin on the same url); tapping that pin then opens a fresh tab.
    func release(_ home: URL) {
        // A pin in a locked folder has the same address: they are its tabs.
        guard !lockedHomes().contains(home) else { return }
        for tab in tabs where tab.home == home { tab.home = nil }
        save()
    }

    /// The addresses of every favourite and pin, or nil when the library can't say.
    var homes: () -> Set<URL>? = { nil }
    /// Archives tabs left unopened longer than `archiveAfter`. Tabs opened from a pinned tab or
    /// favourite stay, as on the Mac, and so do the one on screen and a locked folder's.
    /// A tab still playing (a radio stream left on all night) stays too; `playing` lists those already asked.
    func archiveIdle(playing: Set<UUID>? = nil) {
        // One removed on another device keeps its tabs no longer, as in `release`.
        if let homes = homes() { for tab in tabs { if let home = tab.home, !homes.contains(home) { tab.home = nil } } }
        guard archiveAfter > 0 else { return }
        let cutoff = Date.now.addingTimeInterval(-archiveAfter)
        let idle = tabs.filter { !$0.isPrivate && $0.home == nil && !isFromLockedFolder($0) && $0.id != selectedID && $0.active < cutoff && !(playing?.contains($0.id) ?? false) }
        guard !idle.isEmpty else { return }
        // Only a loaded page can play: ask those first, then come back with the answer.
        if playing == nil, idle.contains(where: \.isLoaded) {
            Task {
                var sounding = Set<UUID>()
                for tab in idle where tab.isLoaded { if await tab.playing() { sounding.insert(tab.id) } }
                archiveIdle(playing: sounding)
            }
            return
        }
        archived.insert(contentsOf: idle.reversed().map { Archived(id: $0.id, spaceID: $0.spaceID, url: $0.url, title: $0.title, at: .now) }, at: 0)
        // ponytail: newest 500 kept; plenty for a phone's archive.
        archived = Array(archived.prefix(500))
        tabs.removeAll { tab in idle.contains { $0.id == tab.id } }
        // As in `close`: a running translation would keep the page.
        for tab in idle { tab.translation = nil; try? FileManager.default.removeItem(at: Tab.stateFile(tab.id)) }
        // Both files at once: a kill between them would leave a tab open and archived.
        save(); saveArchive(); flush()
    }
    func unarchive(_ item: Archived) {
        archived.removeAll { $0.id == item.id }; saveArchive()
        open(item.url)
    }
    func clearArchive() { archived = []; saveArchive() }

    func clearHistory() {
        history = []; saveHistory(); clearArchive(); flush()
        for file in [tabsFile, historyFile, archiveFile, Library.file] { Store.forgetUnreadable(file) }
        SitePrefs.forget()
        for tab in tabs { tab.insecureHosts = [] }
        // Closed tabs and saved back lists are history too.
        closed = []
        try? FileManager.default.removeItem(at: Tab.statesFolder)
        ProfileStores.clear()
    }

    /// The last Incognito tab closed: drop its cookies and website data with the store.
    private func forgetPrivateData() {
        guard !tabs.contains(where: \.isPrivate) else { return }
        Browser.privateStore = .nonPersistent()
    }

    private func watch(_ tab: Tab) {
        tab.onDownloadOnly = { [weak self, weak tab] in
            guard let self, let tab, self.tabs.contains(where: { $0 === tab }) else { return }
            withAnimation(.smooth(duration: 0.3)) { self.close(tab) }
            // As on the Mac: a sign-in's window, or a tab opened onto a file, is nothing to go back to.
            self.closed.removeAll { $0.saved.id == tab.id }
        }
        tab.onPull = { [weak self, weak tab] choice in
            guard let self, let tab else { return }
            switch choice {
            case .newTab: self.editing = .newTab
            case .reload: tab.reload()
            // Back in place first, so the closing page fades out whole rather than shifted down.
            case .close: tab.pull = nil; withAnimation(.smooth(duration: 0.3)) { self.close(tab) }
            }
        }
        tab.onChange = { [weak self, weak tab] in
            guard let self, let tab else { return }
            guard !tab.isPrivate else { return }
            // WebKit keeps `name:password@` in a page's address. Suggestions and iCloud read this.
            let page = tab.url.withoutSignIn ?? tab.url
            if let recorded = tab.recorded, recorded.url == page {
                // A title that still changes long after the page loaded is a clock or a "(1) New
                // message": not what the page is called, and nothing to sync each second.
                if recorded.at.timeIntervalSinceNow < -10 { self.save(sync: false); return }
                // Same page, new title: its row keeps its place, and one you deleted stays deleted.
                if let index = self.history.firstIndex(where: { $0.at == recorded.at && $0.url == recorded.url }), self.history[index].title != tab.title {
                    self.history[index].title = tab.title
                    self.saveHistory()
                }
            } else if ["http", "https"].contains(tab.url.scheme ?? ""), !tab.url.isTooLongToKeep {
                if self.history.first?.url == page { self.history.removeFirst() }
                let visit = Visit(url: page, title: tab.title, at: .now)
                tab.recorded = visit
                self.history.insert(visit, at: 0)
                // ponytail: capped flat list; move to SQLite if history search gets slow.
                if self.history.count > 5000 { self.history.removeLast(self.history.count - 5000) }
                self.saveHistory()
                // Published a moment later, once the page has its title (unless you deleted it meanwhile).
                let space = tab.spaceID
                Task { [weak self, weak tab] in
                    // A page that names itself from script may only do so near the end of its load.
                    for second in 1...10 {
                        try? await Task.sleep(for: .seconds(1))
                        let left = tab?.recorded.map { $0.at != visit.at } == true
                        // Passed through already: a page rewriting its address as you scroll is one visit.
                        if left, second == 1 { return }
                        if left || tab?.isLoading != true { break }
                    }
                    guard let self, let settled = self.history.first(where: { $0.at == visit.at && $0.url == visit.url }) else { return }
                    self.onVisit(settled, space)
                }
            }
            self.save()
        }
    }
    /// Tab and history writes in a burst (every title and address change as a page loads) are
    /// coalesced into one write shortly after, made off the main thread; `flush` writes now.
    @ObservationIgnored private var tabsDirty = false
    @ObservationIgnored private var historyDirty = false
    @ObservationIgnored private var archiveDirty = false
    @ObservationIgnored private var syncDirty = false
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    /// One serial queue, so writes land in the order they were made.
    private static let disk = DispatchQueue(label: "vane.browser.disk", qos: .utility)
    private func save(sync: Bool = true) {
        tabsDirty = true
        if sync { syncDirty = true }
        scheduleWrite()
    }
    private func scheduleWrite() {
        guard writeTask == nil else { return }
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            self?.flush()
        }
    }
    /// Writes whatever is waiting. `wait` blocks until it's on disk (going to the background, tests).
    func flush(wait: Bool = false) {
        writeTask?.cancel(); writeTask = nil
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        let (tabsFile, historyFile, archiveFile) = (tabsFile, historyFile, archiveFile)
        let tabs = tabsDirty ? self.tabs.filter { !$0.isPrivate }.map(\.saved) : nil
        let history = historyDirty ? self.history : nil
        let archived = archiveDirty ? self.archived : nil
        tabsDirty = false; historyDirty = false; archiveDirty = false
        if tabs != nil || history != nil || archived != nil {
            Self.disk.async {
                // Not on disk (it is full): still waiting, for the next change or the next time you leave.
                if let history, (try? Store.write(JSONEncoder().encode(history), to: historyFile)) == nil {
                    Task { @MainActor in self.historyDirty = true }
                }
                // The tabs only once the archive has the ones that moved there: in both files for a
                // moment, never in neither.
                do {
                    if let archived {
                        do { try Store.write(JSONEncoder().encode(archived), to: archiveFile) }
                        catch CocoaError.fileWriteNoPermission {} // `Store.unread`: not in this run, and the tabs don't wait for it.
                    }
                    if let tabs { try Store.write(JSONEncoder().encode(tabs), to: tabsFile) }
                } catch {
                    let (tabsWait, archiveWaits) = (tabs != nil, archived != nil)
                    Task { @MainActor in
                        if tabsWait { self.tabsDirty = true }
                        if archiveWaits { self.archiveDirty = true }
                    }
                }
            }
        }
        if wait {
            // Going to the background: each open page's back and forward list, so a relaunch
            // keeps it (read back, once, when the tab is next shown).
            let states = self.tabs.filter { !$0.isPrivate }.compactMap { tab in (tab.interactionState as? Data).map { (tab.id, $0) } }
            Self.disk.async {
                try? FileManager.default.createDirectory(at: Tab.statesFolder, withIntermediateDirectories: true)
                for (id, data) in states where (try? Data(contentsOf: Tab.stateFile(id))) != data {
                    try? data.write(to: Tab.stateFile(id), options: options)
                }
            }
            Self.disk.sync {}
        }
        if syncDirty { syncDirty = false; onTabsChanged() }
    }
    private func saveArchive() { archiveDirty = true; scheduleWrite() }
    private func saveHistory() { historyDirty = true; scheduleWrite() }
}

/// Each profile's cookies and website data, apart from the others', as on the Mac
/// (`ProfileManager.dataStore`). Which store is whose follows from the profile's id alone, so it
/// is the same at every launch, whenever the profile arrives from iCloud.
@MainActor enum ProfileStores {
    /// The profile a Space is in; set by the app.
    static var profile: (UUID) -> UUID? = { _ in nil }
    /// Kept while Vane runs: a store let go would lose its session cookies.
    private static var stores: [UUID: WKWebsiteDataStore] = [:]

    /// Nil is WebKit's default store. It belongs to the Mac's first profile and to this phone's
    /// own Spaces, which are all there is before the first sync.
    nonisolated static func identifier(for profile: UUID?) -> UUID? {
        guard let profile, profile != MacBackup.defaultProfile, profile != Local.profile else { return nil }
        // WebKit raises an exception for the all-zero id, so a damaged record gets another.
        return profile.uuidString == "00000000-0000-0000-0000-000000000000" ? Local.space : profile
    }
    static func store(for profile: UUID?) -> WKWebsiteDataStore {
        guard let id = identifier(for: profile) else { return .default() }
        if let store = stores[id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: id)
        stores[id] = store
        return store
    }

    private static func registered() async -> [UUID] {
        // Asked before any WebKit object exists, WebKit crashes (see the Mac's `registeredDataStores`).
        _ = Browser.privateStore
        return await withCheckedContinuation { done in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { ids in done.resume(returning: ids) }
        }
    }
    private static func empty(_ store: WKWebsiteDataStore) async {
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
    /// Empties every profile's store.
    static func clear() {
        // The ones in use at once, then those not opened since launch.
        let known = Set(stores.keys)
        for store in [WKWebsiteDataStore.default()] + Array(stores.values) {
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        Task {
            for id in await registered() where !known.contains(id) {
                await empty(WKWebsiteDataStore(forIdentifier: id))
            }
        }
    }

    nonisolated static func orphaned(_ id: UUID, profiles: Set<UUID>) -> Bool {
        !profiles.contains { identifier(for: $0) == id }
    }
    /// Removes the stores of profiles that are gone. `profiles` is asked again for each one, as
    /// a sync can bring a profile back meanwhile; nil when it can't say, and nothing is removed.
    static func sweep(keeping profiles: @escaping @MainActor () -> Set<UUID>?) {
        Task {
            for id in await registered() {
                guard let live = profiles(), orphaned(id, profiles: live) else { continue }
                stores[id] = nil
                do { try await WKWebsiteDataStore.remove(forIdentifier: id) }
                catch {
                    // Still in use: emptied now, and removed at a later launch.
                    guard let live = profiles(), orphaned(id, profiles: live) else { continue }
                    await empty(WKWebsiteDataStore(forIdentifier: id))
                }
            }
        }
    }
}

enum SearchEngine: String, CaseIterable, Identifiable {
    case google, duckduckgo, bing, ecosia
    var id: String { rawValue }
    var name: String { ["google": "Google", "duckduckgo": "DuckDuckGo", "bing": "Bing", "ecosia": "Ecosia"][rawValue]! }
    func url(for query: String) -> URL? {
        let base = ["google": "https://www.google.com/search", "duckduckgo": "https://duckduckgo.com/",
                    "bing": "https://www.bing.com/search", "ecosia": "https://www.ecosia.org/search"][rawValue]!
        var components = URLComponents(string: base)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.withPlusEncoded
    }

    /// The engine's own completions, as on the Mac (`SearchSuggestions`): off unless turned on in
    /// Settings, since they send what you type to the engine. Never asked in Incognito, nor for
    /// anything that could be an address, a path or a credential.
    static var suggests: Bool { UserDefaults.standard.bool(forKey: "searchSuggestions") }
    nonisolated static func mayAsk(_ text: String) -> Bool {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let word = q.prefix { !$0.isWhitespace }
        guard q.count >= 2, !q.contains("://"), !q.contains("@"), !q.hasPrefix("/"), !q.hasPrefix("~"),
              // `name:something`, as on the Mac: the start of an address, until a space makes it a
              // phrase. A path has spaces too: `nas:/My Files`.
              !word.dropLast().contains(":")
                || (word.endIndex != q.endIndex && !q.contains("/") && !q.contains("\\")),
              // A scanned Wi-Fi code: not a phrase, though the network's name may have a space in it.
              !q.lowercased().hasPrefix("wifi:"),
              !AddressText.looksLikeHost(q), Browser.otherApp(q) == nil else { return false }
        // A single word with a dot (a host, a file name) stays here.
        return q.contains(" ") || !q.contains(".")
    }
    func suggestionURL(for text: String) -> URL? {
        // UTF-8 both ways for Google: by default it may answer in Latin-1, which doesn't parse as JSON.
        let base = ["google": "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8",
                    "duckduckgo": "https://duckduckgo.com/ac/", "bing": "https://api.bing.com/osjson.aspx",
                    "ecosia": "https://ac.ecosia.org/autocomplete?type=list"][rawValue]!
        var components = URLComponents(string: base)!
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: self == .bing ? "query" : "q", value: text)]
        return components.withPlusEncoded
    }
    /// DuckDuckGo answers `[{"phrase": …}]`; the rest OpenSearch's `[query, [phrases], …]`.
    /// Anything else is no completions, never an error.
    nonisolated static func parseSuggestions(_ data: Data) -> [String] {
        let json = try? JSONSerialization.jsonObject(with: data)
        let phrases = (json as? [[String: Any]])?.compactMap { $0["phrase"] as? String }
            ?? ((json as? [Any])?.dropFirst().first as? [String]) ?? []
        return Array(phrases.filter { !$0.isEmpty }.prefix(5))
    }
    /// No cookies either way and no cache, so completions aren't tied to a signed-in session.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 2; c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.urlCache = nil
        return URLSession(configuration: c)
    }()
    func suggestions(for text: String) async -> [String] {
        guard let url = suggestionURL(for: text), let (data, _) = try? await Self.session.data(from: url) else { return [] }
        return Self.parseSuggestions(data)
    }
}

extension URLComponents {
    /// URLComponents leaves "+" bare in a query, which engines read as a space: "c++" searched for "c".
    var withPlusEncoded: URL? {
        var copy = self
        copy.percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return copy.url
    }
}

/// Hosts the selected tab's web view; swapping tabs swaps the child view.
struct WebContainer: UIViewRepresentable {
    let tab: Tab
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ host: UIView, context: Context) {
        let web = tab.webView
        guard web.superview !== host else { return }
        // WebKit left a stand-in here and brings the page back itself. Taking it now would end the full screen.
        if tab.isFullscreen, !host.subviews.isEmpty { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        web.frame = host.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(web)
        if tab.recoverWhenShown { tab.recover() }
        // Set in another tab of the site, meanwhile.
        else if let url = web.url { SitePrefs.applyZoom(tab.zoom ?? SitePrefs.zoom(url), to: web) }
    }
}
