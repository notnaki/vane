import AppKit
import WebKit

/// Arc's two-finger back/forward swipe (#1047): the page stays where it is, and a dark
/// half-circle with an arrow grows out of the edge you swipe from. Let go past the point
/// of no return and the page goes back or forward, as ⌘[ and ⌘] would.
///
/// WebKit still runs the gesture. It knows what Vane cannot: whether the page took the
/// sideways scroll itself (a carousel, a map, a spreadsheet), whether there is anywhere to
/// go, and when the release commits. Only its picture changes. WebKit slides whatever its
/// custom swipe views are, and draws the previous page's snapshot beneath them. Here that
/// is `proxy`, inside a hidden `shield`, so neither the slide nor the snapshot is seen.
/// The snapshot was the bug: WebKit keeps it in purgeable memory, and a purged one left
/// a blank panel under the sliding page until the previous page loaded again.
@MainActor final class SwipeArrow: NSView {
    /// The circle's radius once the swipe will navigate, as Arc draws it.
    static let radius: CGFloat = 64
    /// The share of the page's width the fingers travel before the circle is full.
    /// WebKit's own release threshold sits further along, so a full circle never lies.
    static let fullAt: CGFloat = 0.3

    private let shield = NSView()
    let proxy = NSView()
    let disc: NSView
    private let glyph = NSImageView()
    private var direction: CGFloat = 0
    private weak var web: WKWebView?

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
        arrow.web = web
        web.addSubview(arrow)
        web.perform(setViews, with: [arrow.proxy])
        let moved: @convention(block) (CGRect) -> Void = { [weak arrow] snapshot in arrow?.follow(snapshot) }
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
            disc.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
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
        proxy.frame = bounds
        proxy.autoresizingMask = [.width, .height]
        proxy.wantsLayer = true
        shield.addSubview(proxy)
        addSubview(shield)
        glyph.symbolConfiguration = .init(pointSize: 22, weight: .bold)
        glyph.contentTintColor = Self.glass ? .labelColor : .white
        glyph.setAccessibilityElement(false)
        // Beside the disc, not in it: a glass view's own subviews may draw under the glass.
        addSubview(disc)
        addSubview(glyph)
        show(false)
    }

    private func show(_ shown: Bool) {
        disc.isHidden = !shown
        glyph.isHidden = !shown
        if shown { disc.alphaValue = 1 }
    }

    /// Leaving the window mid-swipe can skip WebKit's end of it; start clean either way.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reset()
    }

    /// No swipe under way: nothing shown and no side taken.
    func reset() {
        direction = 0
        show(false)
    }

    required init?(coder: NSCoder) { nil }

    /// Never in the way of the page: clicks, drags and the cursor all belong to it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    /// How far the fingers have taken the page, signed: positive goes back. Back, WebKit
    /// slides the page (the proxy) right over the snapshot; forward, it slides the snapshot
    /// in from the right over a page that moves less, if at all. `snapshot` is that
    /// snapshot's frame in window coordinates.
    private func travel(_ snapshot: CGRect) -> CGFloat {
        let width = bounds.width
        guard width > 0, let layer = proxy.layer else { return 0 }
        if layer.transform.m41 > 0 { return layer.transform.m41 / width }
        let page = convert(bounds, to: nil)
        if snapshot.width > 0, snapshot.minX > page.minX + 0.5 { return -(page.maxX - snapshot.minX) / width }
        return 0
    }

    /// Called by WebKit each time it would have moved the page or its snapshot.
    func follow(_ snapshot: CGRect) {
        let progress = travel(snapshot)
        // A swipe keeps its side until it ends, as the page did, even past zero.
        if direction == 0, progress != 0 {
            direction = progress > 0 ? 1 : -1
            glyph.image = NSImage(systemSymbolName: direction > 0 ? "arrow.left" : "arrow.right",
                                  accessibilityDescription: nil)
        }
        let grown = min(1, max(0, progress * direction) / Self.fullAt)
        guard grown > 0 else { show(false); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        show(true)
        let radius = Self.radius * grown
        let edge = direction > 0 ? bounds.minX : bounds.maxX
        disc.frame = NSRect(x: edge - radius, y: bounds.midY - radius, width: radius * 2, height: radius * 2)
        if let glass = disc as? NSGlassEffectView { glass.cornerRadius = radius } else { disc.layer?.cornerRadius = radius }
        // The arrow sits in the half of the circle that shows, and grows with it.
        let side = 30 * grown
        glyph.frame = NSRect(x: edge + direction * radius / 2 - side / 2,
                             y: bounds.midY - side / 2, width: side, height: side)
        glyph.alphaValue = min(1, grown * 1.5)
        CATransaction.commit()
    }

    /// The gesture is over, whether it navigated or was let go.
    func end() {
        direction = 0
        guard !disc.isHidden else { return }
        if Motion.reduced {
            show(false)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            disc.animator().alphaValue = 0
            glyph.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.direction == 0 else { return }
                self.show(false)
            }
        })
    }

    static func on(_ web: WKWebView) -> SwipeArrow? {
        web.subviews.lazy.compactMap { $0 as? SwipeArrow }.first
    }
}

extension Tab {
    /// WebKit's word that a swipe has begun (`WKNavigationDelegatePrivate`). A swipe whose
    /// end never arrived must not leave its arrow, or its side, to this one.
    @objc(_webViewDidBeginNavigationGesture:)
    func webViewDidBeginNavigationGesture(_ webView: WKWebView) {
        SwipeArrow.on(webView)?.reset()
    }

    /// WebKit's word that its swipe is over (`WKNavigationDelegatePrivate`): `item` is
    /// where it is going, or nil when the swipe was let go short.
    @objc(_webViewDidEndNavigationGesture:withNavigationToBackForwardListItem:)
    func webViewDidEndNavigationGesture(_ webView: WKWebView, withNavigationToBackForwardListItem item: WKBackForwardListItem?) {
        SwipeArrow.on(webView)?.end()
    }
}
