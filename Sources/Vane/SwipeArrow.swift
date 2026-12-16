import AppKit
import WebKit

/// Arc's two-finger back/forward swipe (#1047): the page stays where it is, and a dark
/// circle with an arrow slides in from the edge you swipe from. Let go and the page goes
/// back or forward at once, as ⌘[ and ⌘] would.
///
/// WebKit still runs the gesture. It knows what Vane cannot: whether the page took the
/// sideways scroll itself (a carousel, a map, a spreadsheet), whether there is anywhere to
/// go, and whether a release commits. Only its picture changes. WebKit slides whatever its
/// custom swipe views are, and draws the previous page's snapshot beneath them. Here that
/// is `proxy`, inside a hidden `shield`, so neither the slide nor the snapshot is seen.
/// The snapshot was the bug: WebKit keeps it in purgeable memory, and a purged one left
/// a blank panel under the sliding page until the previous page loaded again.
@MainActor final class SwipeArrow: NSView {
    /// Arc's circle, measured from a recording: 75pt across half of it, centred on the edge.
    static let radius: CGFloat = 75
    /// The share of the page's width the fingers travel before the circle is all the way in.
    static let fullAt: CGFloat = 0.25

    /// The layer WebKit slides going back. It reports each move: going back, WebKit moves
    /// only this and never calls the snapshot callback, since the snapshot stays put.
    final class MovingLayer: CALayer {
        var moved: (@MainActor @Sendable () -> Void)?
        override var transform: CATransform3D {
            didSet {
                let moved = moved
                MainActor.assumeIsolated { moved?() }
            }
        }
    }

    final class Proxy: NSView {
        override func makeBackingLayer() -> CALayer { MovingLayer() }
    }

    private let shield = NSView()
    /// The page the swipe goes to, as WebKit last saw it: up the moment the fingers lift
    /// and until WebKit takes its snapshot down, as Safari does. A page WebKit could not
    /// keep live has to load again, and this is what makes the switch feel instant.
    let cover = NSView()
    let proxy = Proxy()
    let disc: NSView
    private let glyph = NSImageView()
    private var direction: CGFloat = 0
    /// Let go: WebKit's slide-off still moves the proxy, but the arrow is done.
    private var released = false
    /// Where WebKit last put the snapshot, in window coordinates: going forward, it slides
    /// in from the right and the page moves less, if at all.
    var snapshot = CGRect.zero

    /// Interface style › Mac (#1048) seats the arrow on Liquid Glass, like its other chrome.
    // ponytail: reads the stored style rather than `Look.mac`, which arrives with #1048;
    // swap to `Look.mac` once that lands. Read once, like every interface style.
    static let glass = UserDefaults.vane.string(forKey: Look.interfaceStyleKey) == "mac"

    /// Put the arrow over `web` and point WebKit's swipe at it. Once per web view.
    @discardableResult static func attach(to web: WKWebView) -> SwipeArrow? {
        let setViews = NSSelectorFromString("_setCustomSwipeViews:")
        let setMoved = NSSelectorFromString("_setDidMoveSwipeSnapshotCallback:")
        // Without both, WebKit keeps its own slide, which still works.
        guard web.responds(to: setViews), web.responds(to: setMoved),
              !web.subviews.contains(where: { $0 is SwipeArrow }) else { return nil }
        let arrow = SwipeArrow(frame: web.bounds)
        web.addSubview(arrow)
        web.perform(setViews, with: [arrow.proxy])
        let moved: @convention(block) (CGRect) -> Void = { [weak arrow] rect in
            MainActor.assumeIsolated {
                arrow?.snapshot = rect
                arrow?.follow()
            }
        }
        // As a block object: `perform` would otherwise box the closure as a Swift value.
        web.perform(setMoved, with: unsafeBitCast(moved, to: AnyObject.self))
        return arrow
    }

    private override init(frame: NSRect) {
        if Self.glass {
            let glass = NSGlassEffectView()
            glass.cornerRadius = Self.radius
            disc = glass
        } else {
            disc = NSView()
            disc.wantsLayer = true
            disc.layer?.backgroundColor = NSColor(white: 0.02, alpha: 0.96).cgColor
            disc.layer?.cornerRadius = Self.radius
        }
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        // Half the circle is past the page's edge; it must not draw over the sidebar.
        clipsToBounds = true
        shield.frame = bounds
        shield.autoresizingMask = [.width, .height]
        shield.wantsLayer = true
        shield.isHidden = true
        proxy.wantsLayer = true
        proxy.frame = bounds
        proxy.autoresizingMask = [.width, .height]
        (proxy.layer as? MovingLayer)?.moved = { [weak self] in self?.follow() }
        shield.addSubview(proxy)
        addSubview(shield)
        cover.frame = bounds
        cover.autoresizingMask = [.width, .height]
        cover.wantsLayer = true
        cover.isHidden = true
        addSubview(cover)
        disc.frame.size = NSSize(width: Self.radius * 2, height: Self.radius * 2)
        glyph.symbolConfiguration = .init(pointSize: 30, weight: .bold)
        glyph.contentTintColor = Self.glass ? .labelColor : .white
        glyph.imageScaling = .scaleNone
        glyph.setAccessibilityElement(false)
        // Beside the disc, not in it: a glass view's own subviews may draw under the glass.
        addSubview(disc)
        addSubview(glyph)
        show(false)
    }

    required init?(coder: NSCoder) { nil }

    /// Never in the way of the page: clicks, drags and the cursor all belong to it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    private func show(_ shown: Bool) {
        disc.isHidden = !shown
        glyph.isHidden = !shown
    }

    /// Leaving the window mid-swipe can skip WebKit's end of it; start clean either way.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reset()
    }

    /// No swipe under way: nothing shown and no side taken.
    func reset() {
        released = false
        direction = 0
        snapshot = .zero
        show(false)
        hideCover()
    }

    /// Counts covers, so a late hide cannot take down a newer swipe's.
    private var covers = 0
    private func hideCover() {
        covers += 1
        cover.isHidden = true
        cover.layer?.sublayers = nil
    }

    /// WebKit took its snapshot down, but the page can still be a frame behind and show
    /// the page the swipe left (seen on a recording). The cover stays for the page's next
    /// frame, or a second at most.
    func finish(in web: WKWebView) {
        released = false
        direction = 0
        snapshot = .zero
        show(false)
        guard !cover.isHidden else { return }
        let hide = hider()
        let presented = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        if web.responds(to: presented) {
            let block: @convention(block) () -> Void = { MainActor.assumeIsolated { hide() } }
            web.perform(presented, with: block)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { hide() } }
    }

    /// Takes down the cover showing now, and only that one.
    private func hider() -> @MainActor @Sendable () -> Void {
        let token = covers
        return { [weak self] in
            guard let self, self.covers == token else { return }
            self.hideCover()
        }
    }

    /// Copies WebKit's snapshot of where the swipe goes, from the hidden shield, to the
    /// cover, at rest. Nothing when WebKit has none, purged or never taken: the page then
    /// stays as it is until the next one draws, as ⌘[ does.
    private func showCover() {
        guard let root = shield.layer?.sublayers?.first(where: { $0.name == "Gesture Swipe Root Layer" }),
              let shot = root.sublayers?.first(where: { $0.name == "Gesture Swipe Snapshot Layer" }),
              let contents = shot.contents else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let still = CALayer()
        still.bounds = root.bounds
        still.anchorPoint = root.anchorPoint
        still.position = root.position
        still.isGeometryFlipped = root.isGeometryFlipped
        still.backgroundColor = root.backgroundColor
        let image = CALayer()
        image.bounds = shot.bounds
        image.anchorPoint = shot.anchorPoint
        image.position = shot.position
        image.isGeometryFlipped = shot.isGeometryFlipped
        image.contents = contents
        image.contentsGravity = shot.contentsGravity
        image.contentsScale = shot.contentsScale
        image.contentsRect = shot.contentsRect
        still.addSublayer(image)
        cover.layer?.sublayers = [still]
        cover.isHidden = false
        CATransaction.commit()
    }

    /// How far the fingers have taken the page, signed: positive goes back.
    private var travel: CGFloat {
        let width = bounds.width
        guard width > 0, let layer = proxy.layer else { return 0 }
        if layer.transform.m41 > 0 { return layer.transform.m41 / width }
        let page = convert(bounds, to: nil)
        if snapshot.width > 0, snapshot.minX > page.minX + 0.5 { return -(page.maxX - snapshot.minX) / width }
        return 0
    }

    /// Called each time WebKit would have moved the page or its snapshot.
    func follow() {
        guard !released else { return }
        let travel = travel
        // A swipe keeps its side until it ends, as the page did, even past zero.
        if direction == 0, travel != 0 {
            direction = travel > 0 ? 1 : -1
            glyph.image = NSImage(systemSymbolName: direction > 0 ? "arrow.left" : "arrow.right",
                                  accessibilityDescription: nil)
        }
        let shown = min(1, max(0, travel * direction) / Self.fullAt)
        guard shown > 0 else { show(false); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        show(true)
        // The circle slides in from behind the edge until its centre sits on it.
        let edge = direction > 0 ? bounds.minX : bounds.maxX
        let centre = NSPoint(x: edge - direction * Self.radius * (1 - shown), y: bounds.midY)
        disc.setFrameOrigin(NSPoint(x: centre.x - Self.radius, y: centre.y - Self.radius))
        // The arrow rides in the half that shows.
        glyph.frame = NSRect(x: centre.x + direction * Self.radius / 2 - 24, y: centre.y - 24, width: 48, height: 48)
        CATransaction.commit()
    }

    /// The fingers have lifted. Navigate now rather than after WebKit's slide-off animation:
    /// its own navigation to the same item, when it comes, is then a no-op (tested).
    func release(to item: WKBackForwardListItem?, in web: WKWebView) {
        reset()
        released = true
        guard let item else { return }
        showCover()
        // Should WebKit never end the swipe (its page crashed mid-slide), the picture
        // must not stay over the live page.
        let hide = hider()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { hide() } }
        if item != web.backForwardList.currentItem { web.go(to: item) }
    }

    static func on(_ web: WKWebView) -> SwipeArrow? {
        web.subviews.lazy.compactMap { $0 as? SwipeArrow }.first
    }
}

/// WebKit's private word on its swipe (`WKNavigationDelegatePrivate`), via the web view's
/// navigation delegate. Extension pages' delegate proxies forward these to the tab.
extension Tab {
    /// A swipe whose end never arrived must not leave its arrow, or its side, to this one.
    @objc(_webViewDidBeginNavigationGesture:)
    func webViewDidBeginNavigationGesture(_ webView: WKWebView) {
        SwipeArrow.on(webView)?.reset()
    }

    /// The fingers lifted: `item` is where the swipe goes, or nil when it was let go short.
    @objc(_webViewWillEndNavigationGesture:withNavigationToBackForwardListItem:)
    func webViewWillEndNavigationGesture(_ webView: WKWebView, withNavigationToBackForwardListItem item: WKBackForwardListItem?) {
        SwipeArrow.on(webView)?.release(to: item, in: webView)
    }

    /// WebKit has taken its snapshot down: the page it covered has drawn.
    @objc(_webViewDidEndNavigationGesture:withNavigationToBackForwardListItem:)
    func webViewDidEndNavigationGesture(_ webView: WKWebView, withNavigationToBackForwardListItem item: WKBackForwardListItem?) {
        SwipeArrow.on(webView)?.finish(in: webView)
    }
}
