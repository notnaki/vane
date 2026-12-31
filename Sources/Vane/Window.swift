import AppKit
import SwiftUI
import Combine
import WebKit
import VaneCore

/// The native browser frame, page-paint coordination, and traffic-light placement.
///
/// AppKit picks where the lights go from the titlebar's height, and it re-picks after every
/// resize, every key/resign-key and every restored frame. An empty compact toolbar gets that
/// metric *close* to `Look.lightsCentre` — measured 19.75 against a row centred on 19 — but
/// close is what the user saw as "the traffic lights aren't in the same place as the others".
/// So the buttons are moved back onto the line after every layout pass, whatever AppKit did.
package final class VaneWindow: NSWindow {
    #if DEBUG
    /// Test-only: a window never ordered in reports itself visible, so a benchmark can run
    /// the app's real motion paths (which skip hidden windows) without showing anything.
    var visibleForTesting = false
    package override var isVisible: Bool { visibleForTesting || super.isVisible }
    #endif
    /// Whether the pointer is over the sidebar. Per window, not per profile store: a Space
    /// switch across profiles swaps the sidebar's store under a pointer that never moved.
    let sidebarPointer = SidebarPointer()
    private var resizePreparation: WindowResizePreparation?
    private var resizeAnchor: WindowResizeAnchor?
    private var committingResize = false
    private var sidebarResizePreparation: SidebarPageResizePreparation?
    private var livePageResizeBuffer: LivePageResizeBuffer?
    private var liveResizeOwner = UUID()
    private var sidebarDrag = false
    private var sidebarResizePublication: SidebarResizePublication?
    /// The window's own setting while a live resize defers key-view-loop rebuilds.
    private var keyViewLoopBeforeLiveResize: Bool?
    /// A drag deferred rebuilds that SwiftUI has not yet made up for.
    private var keyViewLoopStale = false
    /// A live resize holds the deferral until the drag ends.
    private var liveResizeHoldsKeyViewLoop = false
    /// Animated chrome or list motion holds the deferral until this deadline.
    private var motionKeyViewLoopEnd: DispatchTime?
    /// SwiftUI rebuilds the whole key-view loop each frame a focusable view moves, in a
    /// window that does not recalculate its own: over half the main thread of a folder
    /// opening, a third of a sidebar slide's. While anything animates, let it mark the
    /// loop stale instead, and rebuild it once after the motion, as a live resize does.
    func deferKeyViewLoop(through duration: TimeInterval) {
        let end = DispatchTime.now() + duration
        if let current = motionKeyViewLoopEnd, current >= end { return }
        let waiting = motionKeyViewLoopEnd != nil
        motionKeyViewLoopEnd = end
        holdKeyViewLoop()
        if !waiting { releaseKeyViewLoopAfterMotion() }
    }

    /// Seconds until the current chrome or list motion is over; 0 at rest.
    var motionRemaining: TimeInterval {
        guard let end = motionKeyViewLoopEnd else { return 0 }
        return max(0, Double(Int64(end.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)) / 1e9)
    }

    /// AppKit works out again where the window may be dragged from on each frame that any view
    /// moves, asking every view in the window: over half the main thread of a sidebar scroll,
    /// and more with each tab. The list lies below the title bar and Vane drags the window by
    /// the sidebar itself (`sendEvent`), so its scroll changes nothing there. AppKit's own
    /// "needs reset" stays set meanwhile, and the scroll's end settles it once. Should AppKit
    /// drop this private method, nothing calls the override and scrolling costs what it did.
    @objc(_resetDragMarginsIfNeeded) func resetDragMarginsIfNeeded() {
        if NativeSidebarLiveScroll.holdDragMargins(of: self) { return }
        Self.appKitResetDragMargins?(self, Self.resetDragMarginsSelector)
    }
    private static let resetDragMarginsSelector = NSSelectorFromString("_resetDragMarginsIfNeeded")
    private static let appKitResetDragMargins: (@convention(c) (NSWindow, Selector) -> Void)? = {
        guard let method = class_getInstanceMethod(NSWindow.self, resetDragMarginsSelector) else { return nil }
        return unsafeBitCast(method_getImplementation(method), to: (@convention(c) (NSWindow, Selector) -> Void).self)
    }()

    /// Every visible browser window: a list or Space animation names no window.
    static func deferKeyViewLoops(through duration: TimeInterval) {
        // Nil in model-only tests that never create the application.
        guard let app = NSApp as NSApplication? else { return }
        for case let window as VaneWindow in app.windows where window.isVisible {
            window.deferKeyViewLoop(through: duration)
        }
    }

    private func releaseKeyViewLoopAfterMotion() {
        guard let end = motionKeyViewLoopEnd else { return }
        DispatchQueue.main.asyncAfter(deadline: end) { [weak self] in
            guard let self, let end = self.motionKeyViewLoopEnd else { return }
            guard DispatchTime.now() >= end else { return self.releaseKeyViewLoopAfterMotion() }
            // Stale until keyboard navigation next walks it: rebuilding here re-lays
            // out the whole window (25–35 ms), a hitch right as each motion lands.
            self.motionKeyViewLoopEnd = nil
            self.restoreKeyViewLoop()
        }
    }

    package override func selectNextKeyView(_ sender: Any?) {
        rebuildStaleKeyViewLoop()
        super.selectNextKeyView(sender)
    }

    package override func selectPreviousKeyView(_ sender: Any?) {
        rebuildStaleKeyViewLoop()
        super.selectPreviousKeyView(sender)
    }

    package override func selectKeyView(following view: NSView) {
        rebuildStaleKeyViewLoop()
        super.selectKeyView(following: view)
    }

    package override func selectKeyView(preceding view: NSView) {
        rebuildStaleKeyViewLoop()
        super.selectKeyView(preceding: view)
    }

    private func holdKeyViewLoop() {
        guard keyViewLoopBeforeLiveResize == nil else { return }
        keyViewLoopBeforeLiveResize = autorecalculatesKeyViewLoop
        autorecalculatesKeyViewLoop = true
    }

    /// The window's own setting returns once neither a drag nor a motion holds it.
    private var libraryResizePreparation: SidebarPageResizePreparation?
    private var committingLibraryClose = false

    /// A Library close widens the page by moving its leading edge left, as a sidebar close
    /// does. Paint that width under the card's clip first, then close: resized as the slide
    /// left, the page showed its old, narrower paint for a few frames. True when the close
    /// waits for that paint and runs `commit` after it; the result names that wait.
    /// Replaces any close still waiting.
    func prepareLibraryClose(_ store: TabStore, commit: @escaping @MainActor () -> Void) -> AnyObject? {
        guard !committingLibraryClose else { return nil }
        cancelLibraryClosePreparation()
        let slide = store.librarySwipeMonitor.slide
        // Not under a finger: the page is already laid out at the slide's edge there.
        guard store.libraryOpen, store.libraryGesture.progress == nil, !store.spaceSwiping,
              !Motion.isInstant, !slide.isSliding, !sidebarPageSliding, isVisible, !isPreparingPageResize,
              !inLiveResize, let root = contentView,
              let expansion = slide.closeExpansion(sidebar: store.sidebarShown ? SidebarWidth.inWindow(store) : BrowserPageFrame.gap),
              expansion > 0.5 else { return nil }
        // From the open Library at rest; a swipe that just let go leaves the hosts' layout
        // flagged disabled until the window next lays it out.
        let pages = WindowResizePreparation.targets(in: root, nextSize: root.bounds.size, leadingExpansion: expansion,
                                                    admitDisabled: true)
        guard !pages.isEmpty else { return nil }
        let preparation = SidebarPageResizePreparation(window: self, pages: pages,
            isCurrent: { [weak self, weak store] in
                guard let self, let store else { return false }
                return store.window === self && store.profileVisible && store.libraryOpen
            }, commit: { [weak self, weak store] in
                guard let self, store != nil else { return }
                self.committingLibraryClose = true
                defer { self.committingLibraryClose = false }
                commit()
            })
        // A paint that never comes must not keep the Library open.
        preparation.commitsOnCancel = true
        libraryResizePreparation = preparation
        preparation.start()
        return preparation
    }

    /// A close is waiting for the page's wider paint (`prepareLibraryClose`).
    var libraryClosePending: Bool { libraryResizePreparation?.awaitingPaint == true }
    func libraryClosePending(by preparation: AnyObject) -> Bool {
        libraryResizePreparation === preparation && libraryClosePending
    }
    /// Running the close a preparation waited for.
    var isCommittingLibraryClose: Bool { committingLibraryClose }

    /// Drops a waiting close's paint and keeps the Library (it does not commit).
    /// `only`: leave a wait other than that one alone.
    func cancelLibraryClosePreparation(only preparation: AnyObject? = nil) {
        guard preparation == nil || preparation === libraryResizePreparation else { return }
        libraryResizePreparation?.commitsOnCancel = false
        libraryResizePreparation?.cancel()
        libraryResizePreparation = nil
    }

    private func restoreKeyViewLoop() {
        guard !liveResizeHoldsKeyViewLoop, motionKeyViewLoopEnd == nil,
              let previous = keyViewLoopBeforeLiveResize else { return }
        keyViewLoopBeforeLiveResize = nil
        autorecalculatesKeyViewLoop = previous
        keyViewLoopStale = true
    }

    /// A second close command cancels the pending close; a command after its
    /// publication may proceed as a normal reopen.
    func cancelSidebarResize() -> Bool {
        cancelLiveSidebarResize()
        let waiting = sidebarResizePreparation?.awaitingPaint == true
        sidebarResizePreparation?.commitsOnCancel = false
        sidebarResizePreparation?.cancel()
        sidebarResizePreparation = nil
        return waiting
    }

    /// Gesture disappearance belongs only to the continuous drag. The separate
    /// discrete close may already be painting/animating its covered endpoint.
    func cancelLiveSidebarResize() {
        if sidebarDrag {
            sidebarResizePublication?.cancel()
            livePageResizeBuffer?.cancel()
        }
    }

    package override var contentView: NSView? {
        willSet {
            if newValue !== contentView {
                keyViewLoopStale = false
                livePageResizeBuffer?.cancel()
            }
        }
        didSet { if let contentView { keepLayoutEngine(in: contentView) } }
    }
    /// Without any constraint, AppKit has no persistent Auto Layout engine for the window, so every
    /// layout pass walks the whole view tree looking for a view that needs one
    /// (`_findAnySubviewNeedingAutoLayoutEngine`), which made sidebar scrolling drop frames.
    /// One hidden, zero-size constrained view keeps the engine alive and skips that walk.
    private func keepLayoutEngine(in view: NSView) {
        let id = NSUserInterfaceItemIdentifier("VaneLayoutEngineAnchor")
        guard !view.subviews.contains(where: { $0.identifier == id }) else { return }  // first launch swaps the browser back
        let anchor = NSView(frame: .zero)
        anchor.identifier = id
        anchor.translatesAutoresizingMaskIntoConstraints = false
        anchor.isHidden = true
        view.addSubview(anchor)
        NSLayoutConstraint.activate([
            anchor.widthAnchor.constraint(equalToConstant: 0), anchor.heightAnchor.constraint(equalToConstant: 0),
            anchor.leadingAnchor.constraint(equalTo: view.leadingAnchor), anchor.topAnchor.constraint(equalTo: view.topAnchor),
        ])
    }

    package override func orderOut(_ sender: Any?) {
        resizeAnchor = nil
        keyViewLoopStale = false
        livePageResizeBuffer?.cancel()
        super.orderOut(sender)
    }

    /// Mid sidebar slide the page is already laid out at its widest edge
    /// (`PaintedLibraryNavigation`); a close then needs no wider paint.
    var sidebarPageSliding = false

    func prepareSidebarClose(_ store: TabStore) -> Bool {
        guard !sidebarPageSliding, isVisible, !isPreparingPageResize, !inLiveResize, let root = contentView,
              store.sidebarShown, !store.libraryOpen else { return false }
        let expansion = SidebarWidth.inWindow(store) - BrowserPageFrame.gap
        let pages = WindowResizePreparation.targets(in: root, nextSize: root.bounds.size,
                                                    leadingExpansion: expansion)
        guard !pages.isEmpty else { return false }
        let preparation = SidebarPageResizePreparation(window: self, pages: pages,
            isCurrent: { [weak self, weak store] in
                guard let self, let store else { return false }
                return store.window === self && store.profileVisible && store.sidebarShown && !store.libraryOpen
            }, commit: { [weak self, weak store] in
                guard let self, let store, store.window === self else { return }
                store.sidebarShown = false
            })
        // A tab switched before the paint must not swallow the ⌘S.
        preparation.commitsOnCancel = true
        sidebarResizePreparation = preparation
        preparation.start()
        return true
    }

    private var toolbarResizePreparation: SidebarPageResizePreparation?

    /// Hiding View › Show Toolbar raises the page's top edge by `MainToolbar.height`. Paint the
    /// page at its new height under the card's clip first, exactly as a sidebar close does,
    /// then flip the setting; the slide then moves a page that has already reflowed once.
    /// Showing is not buffered, as a sidebar open is not: a shorter page would leave the
    /// card's foot bare. A second toggle while the first is still waiting for paint cancels
    /// it; anything else that ends the wait still flips the setting.
    func prepareToolbarToggle(_ store: TabStore, commit: @escaping @MainActor () -> Void) -> Bool {
        if toolbarResizePreparation?.awaitingPaint == true {
            toolbarResizePreparation?.commitsOnCancel = false
            toolbarResizePreparation?.cancel()
            toolbarResizePreparation = nil
            return true
        }
        toolbarResizePreparation?.cancel()
        toolbarResizePreparation = nil
        // Mid-slide the host is between heights, so no prepared height would match it.
        // A split's panes keep their strips with the pref off, so their pages don't grow.
        guard MainToolbar.shown, !store.paneStripsShown, !MainToolbar.sliding, isVisible,
              !isPreparingPageResize,
              !inLiveResize, let root = contentView, !store.isLittle, !store.libraryOpen
        else { return false }
        let pages = WindowResizePreparation.targets(in: root, nextSize: root.bounds.size,
                                                    heightExpansion: MainToolbar.height)
        guard !pages.isEmpty else { return false }
        pages.forEach { $0.topAnchored = true }
        let preparation = SidebarPageResizePreparation(window: self, pages: pages,
            isCurrent: { [weak self, weak store] in
                guard let self, let store else { return false }
                return store.window === self && store.profileVisible && !store.libraryOpen && MainToolbar.shown
            }, commit: { if MainToolbar.shown { commit() } })
        preparation.commitsOnCancel = true
        toolbarResizePreparation = preparation
        preparation.start()
        return true
    }

    var isPreparingPageResize: Bool {
        resizePreparation?.isPreparing == true || livePageResizeBuffer?.isPreparing == true
            || toolbarResizePreparation?.awaitingPaint == true
    }

    /// A covered native commit already runs AppKit's window layout lifecycle.
    /// Its prepared WebKit viewport does not need another eager hosting render
    /// from inside setFrameSize. All other sizing retains immediate propagation.
    var isCommittingBufferedPageResize: Bool {
        committingResize && resizeAnchor != nil && !sidebarDrag
            && livePageResizeBuffer?.usesNativeSidebarSizing == false
    }

    func beginSidebarResize(_ store: TabStore, frameDriver: SidebarResizePublication.FrameDriver? = nil) {
        _ = cancelSidebarResize()
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        sidebarDrag = true
        let owner = UUID()
        liveResizeOwner = owner
        livePageResizeBuffer = LivePageResizeBuffer(window: self, axes: NSSize(width: 1, height: 0),
            isCurrent: { [weak self, weak store] in
                guard let self, let store else { return false }
                return self.liveResizeOwner == owner && store.window === self && store.profileVisible
                    && store.sidebarShown && !store.libraryOpen
            }, apply: { [weak self] _, width in
                if let width { self?.sidebarResizePublication?.enqueue(width) }
            }, completion: { [weak self] in
                guard let self, self.liveResizeOwner == owner else { return }
                self.sidebarResizePublication?.cancel()
                self.sidebarResizePublication = nil
                self.livePageResizeBuffer = nil
                self.sidebarDrag = false
                self.rebuildStaleKeyViewLoop()
            })
        guard let buffer = livePageResizeBuffer, let root = contentView else {
            livePageResizeBuffer?.cancel()
            sidebarDrag = false
            return
        }
        let frameLayout = SidebarResizeFrameLayout(window: self, root: root,
            isCurrent: { [weak self, weak buffer] in
                guard let self, let buffer, self.liveResizeOwner == owner,
                      self.livePageResizeBuffer === buffer else { return false }
                return buffer.validateSidebarPublication()
            })
        sidebarResizePublication = SidebarResizePublication(buffer: buffer,
            frameDriver: frameDriver ?? SidebarResizePublication.displayFrames(for: self),
            afterFrame: { frameLayout.presentFrame() },
            publish: { [weak store] width in
                let previous = SidebarWidth.shared.width
                SidebarWidth.shared.setLiveWidth(width, available: store?.window?.contentView?.bounds.width)
                frameLayout.didPublishWidth(from: previous, to: SidebarWidth.shared.width)
            })
        buffer.start()
    }

    @discardableResult func updateSidebarResize(_ width: CGFloat) -> Bool {
        guard sidebarDrag else { return false }
        return livePageResizeBuffer?.request(frame: frame, sidebarWidth: width) == true
    }

    @discardableResult func endSidebarResize(_ width: CGFloat, completion: @escaping @MainActor () -> Void) -> Bool {
        guard updateSidebarResize(width), let buffer = livePageResizeBuffer else { return false }
        sidebarResizePublication?.finish()
        buffer.finish(completion)
        return true
    }

    /// A split divider drag, through the same paint-ahead buffer as a window drag: the pane
    /// that grows waits for its page to paint the new width, so no grey strip opens beside
    /// it, and the one that shrinks keeps its old paint pinned until the new one lands.
    func beginSplitResize(_ store: TabStore, from base: [Double], extent: CGFloat, vertical: Bool) {
        _ = cancelSidebarResize()
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        guard let panes = store.activeSplit?.tabs else { return }
        let owner = UUID()
        liveResizeOwner = owner
        let split = LivePageResizeBuffer.SplitResize(weights: base, size: { [weak store] web, original, weights in
            guard let store, let i = panes.firstIndex(where: { id in store.tabs.first { $0.id == id }?.web === web }),
                  weights.indices.contains(i), base.indices.contains(i) else { return original }
            let d = extent * CGFloat(weights[i] - base[i])
            return vertical ? NSSize(width: original.width, height: max(1, original.height + d))
                : NSSize(width: max(1, original.width + d), height: original.height)
        }, apply: { [weak store] in store?.setSplitWeights($0) })
        livePageResizeBuffer = LivePageResizeBuffer(window: self,
            axes: vertical ? NSSize(width: 0, height: 1) : NSSize(width: 1, height: 0),
            frameDriver: SidebarResizePublication.displayFrames(for: self),
            split: split,
            isCurrent: { [weak self, weak store] in
                guard let self, let store else { return false }
                return self.liveResizeOwner == owner && store.window === self && store.profileVisible
                    && store.activeSplit?.tabs == panes && !store.libraryOpen
            }, apply: { _, _ in },
            completion: { [weak self] in
                guard let self, self.liveResizeOwner == owner else { return }
                self.livePageResizeBuffer = nil
            })
        livePageResizeBuffer?.start()
    }

    /// False when no buffer owns the drag; the caller then sets the weights directly.
    @discardableResult func updateSplitResize(_ weights: [Double]) -> Bool {
        livePageResizeBuffer?.request(frame: frame, weights: weights) == true
    }

    func endSplitResize() { livePageResizeBuffer?.finish() }

    @discardableResult func preparePageResize(frame: NSRect, display: Bool) -> Bool {
        _ = cancelSidebarResize()
        livePageResizeBuffer?.cancel()
        if resizePreparation == nil {
            resizePreparation = WindowResizePreparation(window: self) { [weak self] frame, display in
                self?.commitPreparedResize(frame, display: display)
            }
        }
        return resizePreparation?.request(frame: frame, display: display) == true
    }

    private func commitPreparedResize(_ frame: NSRect, display: Bool) {
        committingResize = true
        super.setFrame(frame, display: false)
        committingResize = false
        BufferedResizeLayout.release()
        if display { viewsNeedDisplay = true }
    }

    func beginPageResize(at point: NSPoint = NSEvent.mouseLocation) {
        _ = cancelSidebarResize()
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        resizeAnchor = WindowResizeAnchor(frame: frame, pointer: point)
        let nearHorizontal = min(abs(point.x - frame.minX), abs(point.x - frame.maxX)) <= 24
        let nearVertical = min(abs(point.y - frame.minY), abs(point.y - frame.maxY)) <= 24
        let owner = UUID()
        liveResizeOwner = owner
        livePageResizeBuffer = LivePageResizeBuffer(window: self,
            axes: NSSize(width: nearHorizontal ? 1 : 0, height: nearVertical ? 1 : 0),
            frameDriver: SidebarResizePublication.displayFrames(for: self),
            trailing: resizeAnchor?.fixedRight == true,
            apply: { [weak self] frame, _ in self?.commitPreparedResize(frame, display: true) },
            completion: { [weak self] in
                guard let self, self.liveResizeOwner == owner else { return }
                self.livePageResizeBuffer = nil
                self.rebuildStaleKeyViewLoop()
            })
        livePageResizeBuffer?.start()
        resizePreparation?.beginLiveResize()
        // Every frame of a vertical resize moves focusable chrome, and SwiftUI then
        // rebuilds the whole key-view loop at once in a window that does not
        // recalculate its own: a quarter of the main thread per frame, growing with
        // the tab count. Let it mark the loop stale instead, until the drag ends.
        liveResizeHoldsKeyViewLoop = true
        holdKeyViewLoop()
    }

    func proposedPageResize(_ size: NSSize) -> NSSize {
        guard !committingResize, let resizeAnchor, !styleMask.contains(.fullScreen) else { return size }
        let target = resizeAnchor.frame(for: size)
        if livePageResizeBuffer?.request(frame: target) == true { return frame.size }
        return preparePageResize(frame: target, display: true) ? frame.size : size
    }

    /// A window that is closing, miniaturising, changing its content or entering
    /// full screen ends the drag without the rebuild; its chrome is not resized.
    func endPageResize(rebuildingKeyViewLoop: Bool = true) {
        resizeAnchor = nil
        liveResizeHoldsKeyViewLoop = false
        restoreKeyViewLoop()
        if !rebuildingKeyViewLoop { keyViewLoopStale = false }
        livePageResizeBuffer?.finish()
        resizePreparation?.endLiveResize()
        rebuildStaleKeyViewLoop()
    }

    /// SwiftUI orders its loop by its own focus items, which AppKit's
    /// `recalculateKeyViewLoop()` does not reproduce, and it rebuilds only when a
    /// focusable view moves. So once the drag's buffer has retired, move them: one
    /// undisplayed resize of the content view and back, as a last drag frame would.
    private func rebuildStaleKeyViewLoop() {
        guard keyViewLoopStale, keyViewLoopBeforeLiveResize == nil, livePageResizeBuffer == nil,
              let view = contentView else { return }
        guard isVisible else { keyViewLoopStale = false; return }
        keyViewLoopStale = false
        let size = view.frame.size
        // Two points, so a centred control still moves a whole one. Inward: a
        // larger viewport would clamp every scroll view sitting at its end, and
        // shrinking back would not undo it.
        isRebuildingKeyViewLoop = true
        view.setFrameSize(NSSize(width: size.width - 2, height: size.height - 2))
        view.setFrameSize(size)
        isRebuildingKeyViewLoop = false
        let held = heldPageHosts
        heldPageHosts = []
        held.forEach { $0.applyHeldFrame() }
    }

    /// A Library slide or sidebar toggle in progress: repeated calls extend it, so a
    /// held shortcut is one motion. `BrowserHostingView` reuses its focus answer meanwhile.
    private var chromeMotionEnd = DispatchTime.now()
    private(set) var isChromeMoving = false
    /// Which motion a cached answer belongs to.
    private(set) var chromeMotion = 0

    func noteChromeMotion(through duration: TimeInterval) {
        let end = DispatchTime.now() + duration
        if end > chromeMotionEnd { chromeMotionEnd = end }
        deferKeyViewLoop(through: duration + 0.05)
        guard !isChromeMoving else { return }
        isChromeMoving = true
        chromeMotion &+= 1
        endChromeMotionWhenStill()
    }

    private func endChromeMotionWhenStill() {
        DispatchQueue.main.asyncAfter(deadline: chromeMotionEnd) { [weak self] in
            guard let self, self.isChromeMoving else { return }
            guard DispatchTime.now() >= self.chromeMotionEnd else { return self.endChromeMotionWhenStill() }
            self.isChromeMoving = false
        }
    }

    /// The chrome moves and returns within one turn. Every `WebHost` sits it out
    /// and then takes the last frame it was given, which is the one it has, so no
    /// page sees a viewport it was never shown at.
    private(set) var isRebuildingKeyViewLoop = false
    var heldPageHosts: [WebHost] = []

    package override func close() {
        _ = cancelSidebarResize()
        endPageResize(rebuildingKeyViewLoop: false)
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        super.close()
    }

    /// Ordering a window that is in the Dock orders its tile, so it has to come out first.
    private var leavingDock = false
    package override func makeKeyAndOrderFront(_ sender: Any?) {
        if isMiniaturized, !leavingDock {
            leavingDock = true
            deminiaturize(sender)
            leavingDock = false
        }
        super.makeKeyAndOrderFront(sender)
    }

    package override func miniaturize(_ sender: Any?) {
        _ = cancelSidebarResize()
        endPageResize(rebuildingKeyViewLoop: false)
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        super.miniaturize(sender)
    }

    package override func toggleFullScreen(_ sender: Any?) {
        _ = cancelSidebarResize()
        endPageResize(rebuildingKeyViewLoop: false)
        livePageResizeBuffer?.cancel()
        resizePreparation?.cancel()
        super.toggleFullScreen(sender)
    }

    /// Posted with the window when a full-screen transition fails; AppKit tells only the delegate.
    static let fullScreenFailed = Notification.Name("VaneWindowFullScreenFailed")

    /// In full screen AppKit lifts the titlebar out into a window of its own, laid over the
    /// top of this one. A toolbar keeps that window on screen for good, and there the
    /// titlebar is no longer transparent: an opaque strip as tall as the toolbar that covers
    /// the sidebar's top row and the top of the page, and takes every click meant for them.
    /// Vane's toolbar is empty and only there for the lights' sake (see `Windows.open`), so
    /// it hides with the menu bar and comes back with it, lights and all.
    nonisolated static func fullScreenPresentation(
        _ proposed: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        proposed.union(.autoHideToolbar)
    }

    /// Where a light's frame origin has to sit for its centre to land `Look.lightsCentre`
    /// below the window's top edge. `top` is that top edge in the button's superview's own
    /// (unflipped, y-up) coordinates, so this is the same arithmetic whatever titlebar view
    /// AppKit happens to have parented the buttons to.
    nonisolated static func lightOriginY(windowTop top: CGFloat, buttonHeight h: CGFloat,
                                         peeking: Bool = false) -> CGFloat {
        top - lightsCentre(peeking: peeking) - h / 2
    }

    /// The lights follow the floating panel's inset so they stay on its top row.
    /// The additional clearance is shared with the panel's layout and gesture bounds.
    nonisolated static func lightsCentre(peeking: Bool) -> CGFloat {
        peeking ? Look.floatingSidebarGap + Look.topInset + Look.topRow / 2 : Look.lightsCentre
    }

    /// How far right of AppKit's own x the lights sit. Zero docked — AppKit's x already
    /// matches Arc's, 18.75pt from the window edge and 23pt apart — and the panel's inset
    /// while peeking.
    nonisolated static func lightsOffsetX(peeking: Bool) -> CGFloat {
        peeking ? Look.floatingSidebarGap : 0
    }

    /// True while the sidebar is hidden *and* the pointer has peeked the floating panel back.
    /// Set from `BrowserWindow`, which is the only thing that knows.
    package var peekingSidebar = false {
        didSet { if peekingSidebar != oldValue { centreTrafficLights() } }
    }

    /// AppKit's own x for each light, captured the first time we see it. Read once and kept:
    /// after the first shift the button's own frame is no longer AppKit's answer, and AppKit
    /// puts it back to this on its own relayouts, so a delta from "wherever it is now" drifts
    /// by the inset every time the peek opens.
    private var baseX: [NSWindow.ButtonType: CGFloat] = [:]

    /// AppKit finds each standard button by walking the whole view tree, and every layout
    /// pass asks for all three. Reuse a button while it is still installed in this window;
    /// AppKit's replacements (style mask or fullscreen changes) detach the old one.
    private let lightButtons = NSMapTable<NSNumber, NSButton>.strongToWeakObjects()

    package override func standardWindowButton(_ kind: NSWindow.ButtonType) -> NSButton? {
        let key = NSNumber(value: kind.rawValue)
        if let button = lightButtons.object(forKey: key), button.window === self { return button }
        let button = super.standardWindowButton(kind)
        lightButtons.setObject(button, forKey: key)
        return button
    }

    /// Interpolated by the same SwiftUI transaction as the sidebar. Keep this
    /// across AppKit relayouts instead of snapping back to the destination row.
    private var trafficLightOffset: CGPoint?

    /// Runs `move`, which places the lights, and slides them there from where they were
    /// on the render server (`LayerSlide`): the buttons and the face painted over them.
    func glideTrafficLights(begin: CFTimeInterval, timing: LayerSlide.Timing, _ move: () -> Void) {
        var views: [NSView] = Self.lightKinds.compactMap { standardWindowButton($0) }
        if let lightsAtRest { views.append(lightsAtRest) }
        let before = views.map { ($0.frame.origin, $0.superview) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        move()
        for (view, (origin, host)) in zip(views, before) {
            // Frames are in the superview's space, which is also the layer's translation
            // space (AppKit flips the host layer to match a flipped view).
            guard view.superview === host, !view.isHidden, let layer = view.layer else { continue }
            let dx = origin.x - view.frame.origin.x, dy = origin.y - view.frame.origin.y
            if abs(dx) > 0.01 {
                LayerSlide.add(LayerSlide.animation(.x, from: dx, to: 0, begin: begin, timing: timing), to: layer)
            }
            if abs(dy) > 0.01 {
                LayerSlide.add(LayerSlide.animation(.y, from: dy, to: 0, begin: begin, timing: timing), to: layer)
            }
        }
        CATransaction.commit()
    }

    func placeTrafficLights(offset: CGPoint, visibility: CGFloat, peeking: Bool) {
        trafficLightOffset = offset
        for kind in Self.lightKinds {
            if let button = standardWindowButton(kind), button.isHidden != (visibility <= 0.001) {
                button.isHidden = visibility <= 0.001
            }
        }
        peekingSidebar = peeking
        centreTrafficLights()
    }

    /// The lights' resting face, laid over AppKit's own three. See `TrafficLightRest`.
    private var lightsAtRest: TrafficLightRest?

    /// An auto-hidden Little Vane bar has taken the lights with it. Kept here rather than
    /// set once on the buttons: AppKit replaces them on full-screen and style-mask changes.
    var lightsHiddenByBar = false {
        didSet {
            guard lightsHiddenByBar != oldValue else { return }
            for kind in Self.lightKinds { standardWindowButton(kind)?.isHidden = lightsHiddenByBar }
            centreTrafficLights()
        }
    }

    /// The three buttons, in AppKit's own left-to-right order — which is the order
    /// `Look.lightColours` is written in.
    package static let lightKinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    func centreTrafficLights() {
        let peeking = peekingSidebar
        for kind in Self.lightKinds {
            guard let button = standardWindowButton(kind), let host = button.superview else { continue }
            if lightsHiddenByBar, !button.isHidden { button.isHidden = true }
            // The window's top edge in base coordinates is its own height; convert that into
            // whatever space the buttons are laid out in. The buttons' window, not always
            // this one: in full screen the titlebar lives in AppKit's own strip of a window,
            // and this window's height put the lights a screen above it.
            let top = host.convert(NSPoint(x: 0, y: (host.window ?? self).frame.height), from: nil).y
            let wantY = trafficLightOffset.map {
                top - Look.lightsCentre - $0.y - button.frame.height / 2
            } ?? Self.lightOriginY(windowTop: top, buttonHeight: button.frame.height, peeking: peeking)
            let base = baseX[kind] ?? button.frame.origin.x
            baseX[kind] = base
            let wantX = base + (trafficLightOffset?.x ?? Self.lightsOffsetX(peeking: peeking))
            guard abs(button.frame.origin.y - wantY) > 0.01
                    || abs(button.frame.origin.x - wantX) > 0.01 else { continue }
            button.setFrameOrigin(NSPoint(x: wantX, y: wantY))
        }
        dressTrafficLights()
    }

    /// Keeps `TrafficLightRest` sitting exactly on the three buttons — which have just been
    /// moved, and which AppKit moves back, hides and shows on its own. Called from the one
    /// place that already runs after every one of those.
    private func dressTrafficLights() {
        let buttons = Self.lightKinds.compactMap { standardWindowButton($0) }
        guard buttons.count == Self.lightKinds.count, let host = buttons[0].superview else { return }
        let rest = lightsAtRest ?? TrafficLightRest()
        lightsAtRest = rest
        // Above everything the titlebar has, so the discs cover AppKit's own buttons rather
        // than hiding behind them. Re-asserted rather than added once: AppKit adds and
        // removes its own titlebar views, and an overlay underneath one of them is not one.
        if host.subviews.last !== rest { host.addSubview(rest, positioned: .above, relativeTo: nil) }
        rest.follow(buttons, key: isKeyWindow)
    }

    /// Every AppKit relayout ends here, which makes this the one hook that catches a resize,
    /// a live-resize step, a restored frame and a first ordering-in alike.
    package override func layoutIfNeeded() {
        super.layoutIfNeeded()
        centreTrafficLights()
    }

    /// Nothing under a Library takes the keyboard, including while its panel is still
    /// sliding over a sidebar that has not been disabled yet.
    package override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        guard MainActor.assumeIsolated({ LibrarySidebarCover.admits(responder, in: self) }) else { return false }
        if let view = responder as? NSView, MainActor.assumeIsolated({ SearchCover.covers(view) }) { return false }
        // Rows and tiles take focus for Tab. SwiftUI also gives it to one that is clicked, and
        // the arrow keys then walked the sidebar instead of scrolling the page. A click leaves
        // the keyboard with the page; anything else that had it (a rename, a row) lets it go.
        if let mousePress, responder != nil, !(responder is NSText), !(responder is NSControl),
           MainActor.assumeIsolated({
               !Self.isInPage(responder) && NativeSidebarNavigation.hasControl(at: mousePress, in: self)
           }) {
            if !MainActor.assumeIsolated({ Self.isInPage(firstResponder, orEasel: true) }) { super.makeFirstResponder(nil) }
            return false
        }
        return super.makeFirstResponder(responder)
    }

    /// Where the mouse-down being delivered landed; nil at any other time.
    private var mousePress: NSPoint?

    private static func isInPage(_ responder: NSResponder?, orEasel: Bool = false) -> Bool {
        sequence(first: responder as? NSView, next: { $0?.superview }).contains {
            $0 is WKWebView || orEasel && $0 is any EaselPageHost
        }
    }

    /// WebKit offers unhandled DOM keys back to AppKit asynchronously. A page can
    /// act on a key (for example YouTube's L) without preventing its default, so
    /// reaching the window is not evidence that the user's shortcut was invalid.
    /// This is only the fallback: the page and Vane's shortcut monitor run first.
    package override func keyDown(with event: NSEvent) {
        if MainActor.assumeIsolated({ Self.isInPage(firstResponder) }) { return }
        super.keyDown(with: event)
    }

    /// Whether the last press was on bare ground. A first click that closed the last tab's row
    /// or a toast leaves ground under the second, which is not a double-click on it.
    private var pressedGround = false

    /// Arc's sidebar *is* the window's title bar: dragging its bare ground moves the window,
    /// and dragging anything on it does that thing instead. `WindowDragGround` is SwiftUI's
    /// own answer to "is the pointer on bare ground", so this is the whole of it — and it
    /// deliberately does not use `isMovableByWindowBackground`, which cannot tell the
    /// difference and moved the window from a drag on a tab row.
    package override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { mousePress = event.locationInWindow }
        defer { mousePress = nil }
        if event.type == .leftMouseUp { MainActor.assumeIsolated { PictureInPicture.browserMouseUp = event.timestamp } }
        MainActor.assumeIsolated { AutoDownloads.note(event); TrackpadHaptics.note(event) }
        // Setup and the quit scrim own their input. In particular,
        // stale sidebar hover must never turn its buttons into window drags.
        if MainActor.assumeIsolated({ FirstLaunch.isPresenting || QuitDialog.isUp }) {
            super.sendEvent(event)
            return
        }
        MainActor.assumeIsolated { PasswordChooser.handlePointer(event) }
        // Escape takes the saved-account list down first — it is the newest thing on screen
        // and the one thing the user cannot dismiss any other way — then drops a
        // multi-select, then stops a page that is still coming in, and *only* then, so a
        // page's own dialog, menu or full-screen video keeps its Escape the rest of the time.
        if event.type == .keyDown, event.keyCode == 53,
           MainActor.assumeIsolated({
               PasswordChooser.dismiss(in: self) || Selection.clear(in: self)
                   || TabActions.stopLoading(in: self)
           }) { return }
        // A released Library opening has not installed its Escape button yet.
        // Keep Escape ahead of the page during that short presentation tail.
        if event.type == .keyDown, event.keyCode == 53,
           MainActor.assumeIsolated({
               guard let store = TabStore.all.first(where: { $0.window === self && $0.profileVisible }),
                     !store.libraryOpen, store.librarySwipeMonitor.intendsOpen(in: store),
                     store.palette == nil, !store.findOpen, attachedSheet == nil,
                     NSApp.modalWindow == nil else { return false }
               Library.close(store)
               return true
           }) { return }
        // ⌘A takes the current tab's whole section — but only when nothing that types has
        // the focus, which is the whole of `Selection.selectAll`'s job.
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.chordCharacters?.lowercased() == "a",
           MainActor.assumeIsolated({ Selection.selectAll(in: self) }) { return }
        if event.type == .leftMouseDown {
            let at = event.locationInWindow, secondOnGround = pressedGround
            pressedGround = MainActor.assumeIsolated({
                Self.picksUpWindow(overGround: WindowDragGround.shared.over(in: self, at: at),
                                   onLight: onTrafficLight(at))
            })
            if pressedGround {
                // The ground is the title bar, so a double-click does what System Settings ›
                // Desktop & Dock says one on a title bar does (AppKit never sees this one).
                if event.clickCount == 2, secondOnGround {
                    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                    case _ where styleMask.contains(.fullScreen): break     // it would only beep
                    case "None": break
                    case "Minimize": performMiniaturize(nil)
                    default: performZoom(nil)
                    }
                    return
                }
                // Runs its own event loop until the button comes up, and gives us AppKit's
                // edge snapping and Spaces handling for nothing.
                performDrag(with: event)
                return
            }
        }
        super.sendEvent(event)
    }

    /// Whether a left mouse-down picks the window up, given what is under the pointer.
    ///
    /// The second half is the bug this exists for. The traffic lights are AppKit's own
    /// buttons, in the titlebar view, *above* the content view — and the drag ground is a
    /// SwiftUI view laid under the whole sidebar (under Little Vane's whole bar), which
    /// knows nothing about a view hierarchy it is not in. SwiftUI reports that ground as
    /// hovered while the pointer is on a light, so "over" alone said bare ground over the
    /// close button: `sendEvent` turned the click into `performDrag`, which for a click
    /// with no movement starts and ends a window move and never reaches the button. ×, −
    /// and the zoom button all did nothing, in every Vane window — most visibly in a Little
    /// Vane, where the lights are the only way to close, minimise or zoom it.
    ///
    /// Pure, so the rule can be proved without a window server. `onLight` is an autoclosure
    /// because this runs on every left mouse-down in the app and the ground is the cheap
    /// half — an integer read — while the light test is three `hitTest`s and two coordinate
    /// conversions. Off the ground there is nothing to ask.
    nonisolated static func picksUpWindow(overGround: Bool,
                                          onLight: @autoclosure () -> Bool) -> Bool {
        overGround && !onLight()
    }

    /// True while `point` — in the window's own coordinates — is on one of the traffic
    /// lights. The three standard buttons and nothing else: the titlebar view spans the
    /// window's whole width, and the bar drawn across it is meant to pick the window up
    /// everywhere the lights are not. A hidden button (`showTrafficLights(false)`, a
    /// collapsed window) is not there to be clicked and does not stop a drag.
    @MainActor func onTrafficLight(_ point: NSPoint) -> Bool {
        for kind in Self.lightKinds {
            guard let button = standardWindowButton(kind), !button.isHidden,
                  let host = button.superview else { continue }
            // `hitTest` takes a point in the *superview's* space, and answers nil for a
            // button that is hidden or disabled — which is the answer we want either way.
            if button.hitTest(host.convert(point, from: nil)) != nil { return true }
        }
        return false
    }

    /// Becoming or resigning key swaps the buttons' images and can re-lay them without a
    /// layout pass of the window's own.
    package override func becomeKey() { super.becomeKey(); centreTrafficLights() }
    package override func resignKey() { super.resignKey(); centreTrafficLights() }
}

/// The traffic lights, in the two faces Vane draws itself.
///
/// At rest in the key window they are three all-but-invisible discs — the chrome's own ink,
/// a hair above the ground behind them — each ringed in its own colour just enough to tell ×
/// from − from ⤢. The moment the pointer reaches any one of the three, all three come up in
/// full red, yellow and green with their glyphs: together, not one at a time, because they
/// are one group and lighting only the one under the pointer reads as a rollover on a button
/// rather than as a window waking up. Leaving all three takes them back.
///
/// In a window that has not got the keyboard they rest as plain grey discs, no colour, and
/// the pointer reaching them brings the full lights in just the same — as Arc's and every
/// other Mac window's do in the background, so a window behind can be closed or minimised
/// without first clicking it forward.
///
/// ponytail: paint laid *over* AppKit's own buttons, which are faded out under it, rather
/// than three buttons of our own. The full-colour face is then AppKit's — exactly the lights
/// every other Mac app has, glyphs and key states and all — and there is nothing to wire up:
/// `alphaValue` hides a button without taking it out of hit-testing, so every click, and
/// AppKit's own hover, still land on the real buttons underneath. One overlay across all
/// three rather than one each, so "any of them" is a single tracking area instead of three
/// that have to agree with each other.
/// The resting lights' painter, for VaneWindows' welcome preview (its sample window draws
/// the same three discs). `TrafficLightRest` itself stays internal.
@MainActor package func drawTrafficLightDiscs(_ discs: [CGRect], key: Bool) {
    TrafficLightRest.drawDiscs(discs, key: key)
}

final class TrafficLightRest: NSView {
    /// Each light's disc, in this view's own coordinates, left to right.
    private var discs: [CGRect] = []
    /// AppKit's own three, underneath. Faded out except in the one state that is theirs.
    private var lights: [NSButton] = []
    private var hover: NSTrackingArea?
    /// Whether the window this is in has the keyboard, and whether the pointer is away from
    /// all three lights. Between them they pick the face.
    private var key = true
    private var resting = true

    /// Paint, never a target: the buttons underneath are the things being clicked.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// True while AppKit's own buttons are the ones to show: the pointer on the group, in a
    /// key window or a background one alike.
    private var lit: Bool { !resting }

    /// Sits the overlay on `buttons` — which have just been moved onto the sidebar's row, and
    /// which AppKit hides with the rest of the chrome. Hidden when they are: a window with no
    /// sidebar has no lights, and three discs floating on a bare page is worse than none.
    ///
    /// Every line here writes only on a change. This runs inside the window's own display
    /// pass — `centreTrafficLights` is called from `layoutIfNeeded` — and a view that asks
    /// for another display every time it is displayed is an infinite one: AppKit throws
    /// "more Display Window passes than there are views in the window" and the app dies.
    func follow(_ buttons: [NSButton], key isKey: Bool) {
        guard let first = buttons.first else { return }
        let union = buttons.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        let wanted = buttons.map {
            let box = $0.frame.offsetBy(dx: -union.origin.x, dy: -union.origin.y)
            return CGRect(x: box.midX - Look.lightDisc / 2, y: box.midY - Look.lightDisc / 2,
                          width: Look.lightDisc, height: Look.lightDisc)
        }
        if frame != union { frame = union }
        if discs != wanted { discs = wanted; needsDisplay = true }
        var moved = false
        if lights != buttons { lights = buttons; moved = true }
        if key != isKey { key = isKey; moved = true; needsDisplay = true }
        if moved { show(animated: false) }
        let gone = buttons.contains { $0.isHidden }
        if isHidden != gone { isHidden = gone }
        if hover?.rect != bounds {
            if let old = hover { removeTrackingArea(old) }
            // `.activeAlways`: the pointer reaching a background window's lights still has to
            // be heard, or one that goes into the background under the pointer keeps whatever
            // face it had when it lost the keyboard.
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                      owner: self)
            addTrackingArea(area)
            hover = area
            // A tracking area only ever reports crossings after it exists. The pointer can
            // already be parked on the lights when the window is first laid out — moving no
            // further, so no `mouseEntered` is ever coming — and they would sit dim under it
            // until it left and came back. Read where it actually is instead.
            let inside = window.map {
                bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil))
            } ?? false
            if resting == inside { resting = !inside; show(animated: false) }
        }
    }

    override func mouseEntered(with event: NSEvent) { resting = false; show(animated: true) }
    override func mouseExited(with event: NSEvent) { resting = true; show(animated: true) }

    /// Crossfades this face against AppKit's own three underneath, which is the whole of the
    /// hover. The list's own timing, so the chrome moves at one speed; Reduce Motion cuts.
    private func show(animated: Bool) {
        let duration = animated && !Motion.reduced ? Look.listSeconds : 0
        fade(to: lit ? 0 : Look.lightHoverAlpha, duration: duration)
        for light in lights { light.fade(to: lit ? Look.lightHoverAlpha : 0.001, duration: duration) }
    }

    /// The discs are ink over whatever the space is washed in, and ink is appearance-keyed.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.drawDiscs(discs, key: key)
    }

    static func drawDiscs(_ discs: [CGRect], key: Bool) {
        let ringed = key ? Look.lightRingOpacity : Look.lightInactiveRingOpacity
        for (i, disc) in discs.enumerated() where i < Look.lightColours.count {
            (key ? Look.lightRest : Look.lightInactive).setFill()
            NSBezierPath(ovalIn: disc).fill()
            guard ringed > 0 else { continue }
            // `strokeBorder`'s trick, by hand: half the line's width in, so the whole point
            // lands inside the disc instead of blurring across its antialiased edge.
            let ring = NSBezierPath(ovalIn: disc.insetBy(dx: Look.lightRing / 2,
                                                         dy: Look.lightRing / 2))
            ring.lineWidth = Look.lightRing
            Look.lightColours[i].withAlphaComponent(ringed).setStroke()
            ring.stroke()
        }
    }
}

/// Window bookkeeping + session restore. ponytail: no NSDocument, no window controller
/// hierarchy — a list of live TabStores and their NSWindows is the whole model.
@MainActor package enum Windows {
    private static var delegates: [WindowDelegate] = []

    /// The window in front, whatever kind it is — a Little Arc included, because ⌘L, ⌘R,
    /// Find and the rest have to act on the window the user is looking at. keyWindow is nil
    /// while a sheet or panel is up, so fall back to the most recently opened one rather
    /// than doing nothing; the fallback skips Little Arcs, since a menu item fired with no
    /// key window meant the browser.
    /// Anything that moves rows around a sidebar, a Space or the archive wants `main`.
    package static var current: TabStore? {
        // Browser commands in a website dialog must never target the opener behind it.
        // The key window may be a popover or a panel hanging off a Little Vane or a Peek:
        // then that one is what the user is looking at, not the browser window behind it.
        var window = NSApp.keyWindow
        while let here = window {
            if WebsitePopupWindow.owns(here) { return nil }
            if let store = TabStore.all.first(where: { $0.window === here }) { return store }
            window = behind(here)
        }
        return main
    }

    /// The window `window` belongs to: the one it hangs off, or for a page in full screen, which
    /// WebKit shows in a window of its own, the one it was taken from.
    private static func behind(_ window: NSWindow) -> NSWindow? {
        if let parent = window.sheetParent ?? window.parent { return parent }
        guard let page = window.firstResponder as? WKWebView,
              let home = WebHost.fullScreenPicture(of: page)?.window, home !== window else { return nil }
        return home
    }

    /// `main` for the menu's own commands: like `current`, nil over a website's dialog,
    /// whose opener ⌘D, ⌃⇥ or ⇧⌘K must not touch.
    package static var commandTarget: TabStore? {
        guard !overWebsitePopup else { return nil }
        // Not only `main`: another window may stand in front of the one a full-screen video is from.
        if let store = current, !store.isLittle, !store.isParked { return store }
        return main
    }

    /// The tab whose page fills the key window's screen, which its own window may have left since.
    package static var fullScreenTab: Tab? {
        guard let page = NSApp.keyWindow?.firstResponder as? WKWebView,
              WebHost.fullScreenPicture(of: page) != nil else { return nil }
        return TabStore.all.lazy.flatMap(\.everyTab).first { $0.existingWeb === page } ?? WebsitePopupWindow.tab(showing: page)
    }

    /// A command that needs a window when there is none. Nil over a website's own popup,
    /// where `current` is nil on purpose.
    package static func openIfNone() -> TabStore? { overWebsitePopup ? nil : open() }

    /// The key window is a website's popup, or a sheet or panel hanging off one (its
    /// upload panel, a resubmit alert), as `current` walks it.
    private static var overWebsitePopup: Bool {
        var window = NSApp.keyWindow
        while let here = window {
            if WebsitePopupWindow.owns(here) { return true }
            window = behind(here)
        }
        return false
    }

    // MARK: ⌘W

    /// What ⌘W closes.
    package enum CloseTarget: Equatable, Sendable {
        /// A tab in the window the keystroke was aimed at — `current`.
        case tab
        /// The key window itself, because it holds no tabs to close.
        case window
        /// The Library, because it is standing in front of the tabs.
        case library
    }

    /// Vane has windows of its own that hold no tabs at all — Settings, History, Extensions —
    /// and `current` deliberately falls back to the frontmost browser window when the key
    /// window is not one of its stores. Together those meant ⌘W over Settings left Settings
    /// open and quietly archived a tab in a browser window *behind* it, which is both a key
    /// that does nothing and a tab the user did not close. In every Mac app, ⌘W over a window
    /// with nothing to close inside it closes the window.
    ///
    /// A window attached to another — a Peek's child window, a popover, a panel or a sheet
    /// hanging off the browser — is still aimed at the window behind it, which is where
    /// `current` already looks. So is no key window at all, which is what `current`'s fallback
    /// was written for.
    ///
    /// The Library is a panel *in* the window, not a window of its own, so the key window
    /// holds tabs while it is up and ⌘W archived a tab behind it — a tab the user could not
    /// even see go. Arc's ⌘W there shuts the Library, which is the thing in front.
    package nonisolated static func closeTarget(hasKey: Bool, keyHoldsTabs: Bool,
                                        keyIsAttached: Bool,
                                        libraryOpen: Bool) -> CloseTarget {
        guard !hasKey || keyHoldsTabs || keyIsAttached else { return .window }
        return libraryOpen ? .library : .tab
    }

    // MARK: Bringing the window forward

    /// Whether the window a command is about to make or show a tab in has to be raised first.
    ///
    /// `current` and `main` both fall back to the frontmost browser window when the key
    /// window is one of Vane's own tabless ones — Settings, History, Extensions. Acting on
    /// that window is right; leaving it behind the one in front is not, because the new tab,
    /// the address bar it opens with and the Space just switched to are all out of sight. Arc
    /// and Safari both act *and* bring the window forward.
    ///
    /// Not for a window that is already key — raising it would be a no-op with a flicker —
    /// and not for a Peek, a popover, a panel or a sheet hanging off a window: the
    /// child is already over the window it belongs to, and taking key away from it is how a
    /// popover dismisses itself. With no key window at all Vane is not the app in front, and
    /// pulling a window over whatever is is not ours to do. A window in the Dock is the other
    /// way to have no key window with Vane in front, and that one does have to come out.
    nonisolated static func raises(hasKey: Bool, targetIsKey: Bool, keyIsAttached: Bool,
                                   targetInDock: Bool = false) -> Bool {
        targetInDock || (hasKey && !targetIsKey && !keyIsAttached)
    }

    // MARK: The keyboard

    /// Whether the page has to be handed the keyboard back.
    ///
    /// AppKit leaves a window's first responder as *the window itself* the moment the view
    /// holding the keyboard is taken out of the hierarchy — which is exactly what closing the
    /// command bar or the find bar does to its field. A window in that state answers nothing
    /// down the responder chain, so ⌘V, ⌘C, ⌘X, ⌘Z and ⌘A quietly die (they are targetless
    /// standard menu items — see Standard.swift) and the page can be neither typed into nor
    /// scrolled until it is clicked. `Library.close` already hands it back on the way out of
    /// the panel; the bars that float over the page need it for the same reason.
    ///
    /// Only when nobody holds it: never taken off a field that has it, and never invented for
    /// a window with no page in it. Never while the Library is up either — the rail takes no
    /// first responder of its own, so a window showing it looks exactly like one nobody holds
    /// the keyboard in, and handing the page the keyboard there would send ⌘F to the page
    /// instead of to the panel the user is looking at (`TabStore.keyboardOnPage`).
    nonisolated static func handsKeyboardBack(nobodyHasIt: Bool, hasPage: Bool,
                                              libraryOpen: Bool) -> Bool {
        nobodyHasIt && hasPage && !libraryOpen
    }

    /// The frontmost ordinary browser window, never a Little Arc. What a link from another
    /// app opens a tab in, what a Little Arc hands its page over to, and what every menu
    /// item that needs a sidebar acts on. See LittleArc.swift.
    /// Never a parked store: it is a profile a window *has been* in, with no window of its
    /// own to raise and no chrome on screen to act on. See `Windows.hop`.
    package static var main: TabStore? {
        let ordinary = TabStore.all.filter { !$0.isLittle && !$0.isParked && $0.window != nil }
        return front(ordinary)
    }

    /// The key window, else the one in front, else the newest.
    package static func front(_ stores: [TabStore]) -> TabStore? {
        if stores.count < 2 { return stores.first }
        if let key = stores.first(where: { $0.window?.isKeyWindow == true }) { return key }
        let ordered = (NSApp as NSApplication?)?.orderedWindows ?? []
        return ordered.lazy.compactMap { window in stores.first { $0.window === window } }.first ?? stores.last
    }

    /// The window the menus act on, restricted to one profile — and to one kind of window.
    ///
    /// `isPrivate` has to match, and defaults to the ordinary window every caller means. A
    /// Private Window is not a window a page can be quietly handed to: it keeps no history,
    /// holds no Space, and throws its cookies away when it closes. Without the test, a
    /// private Little Vane whose own window was key fell through to `mine.last` and handed
    /// its page — with its url, its title and its cookies — to an ordinary window, which is
    /// the one thing a Private Window exists not to allow. It reads the other way too: a
    /// page from an ordinary Little Vane must not land in an incognito window that will
    /// throw it away.
    ///
    /// A parked store is not one either: it is this profile all right, but it is behind
    /// another profile's in a window that is showing that one, so handing a page to it would
    /// put it somewhere nobody is looking. `switchTo(profile:)` is what brings one back.
    package static func current(in profileID: UUID, isPrivate: Bool = false) -> TabStore? {
        let mine = TabStore.all.filter {
            $0.profileID == profileID && !$0.isLittle && !$0.isParked
                && $0.window != nil && $0.isPrivate == isPrivate
        }
        return front(mine)
    }

    @discardableResult
    package static func open(isPrivate: Bool = false, urls: [URL] = [],
                     profile: Profile? = nil, space: Space? = nil,
                     parked: [String: Parked] = [:], focus: Bool = true,
                     session: [Session.Entry]? = nil, selected: UUID? = nil, frame: String? = nil,
                     restoringLegacySession: Bool = false, recoveringSession: Bool = false) -> TabStore {
        let profile = isPrivate ? .incognito : profile ?? space.flatMap { s in
            ProfileManager.shared.profiles.first { $0.id == s.profileID }
        } ?? ProfileManager.shared.active
        // Arc's rule: every tab in a browser window lives in a Space, so an ordinary window
        // always resolves to one — the Space it was asked for, else the profile's last-used
        // one, else its first, and the profile is given a first one if it has none. A
        // private window is Arc's incognito: no Space, nothing written down.
        let space = isPrivate ? nil : Spaces.resolve(space, for: profile)
        let store = TabStore(isPrivate: isPrivate, urls: urls, profileID: profile.id, space: space,
                             parked: parked, session: session, selected: selected,
                             restoringLegacySession: restoringLegacySession, recoveringSession: recoveringSession)
        // Live folders keep themselves filled for as long as a window is open. A private
        // window holds none — it has no Pinned section — so it does not start the clock.
        if !isPrivate {
            LiveFoldersHooks.begin(profile.id)
            FavouritePreviewWarmup.shared.begin()
        }
        let window = VaneWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = WindowTitle.current(in: store)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // An empty toolbar, never shown: it only exists to make the titlebar 38pt tall,
        // which puts AppKit's own idea of where the lights go within a point of the
        // sidebar's top row instead of 3pt above it — so the one frame that is drawn before
        // `VaneWindow.centreTrafficLights` first runs is already near enough not to jump.
        // The titlebar is transparent and the toolbar has no items, so nothing of it is
        // ever drawn. `VaneWindow` is what actually holds the lights on the line.
        window.toolbar = NSToolbar(identifier: "VaneEmpty")
        window.toolbarStyle = .unifiedCompact
        window.tabbingMode = .disallowed          // Vane draws its own tabs
        // A window made in code is `isReleasedWhenClosed` by default, which under ARC is an
        // over-release — the close animation reaching a window ARC has already freed. See
        // `LittleArc.open`, where it crashed, and `SettingsWindow`, which turns it off too.
        window.isReleasedWhenClosed = false
        // The window itself draws nothing: `WindowGlass` inside the content view is the
        // only ground, so the desktop shows through the sidebar and the gap around the page
        // card. An opaque window would paint over it before SwiftUI ever ran.
        window.isOpaque = false
        // Not `.clear`: a non-opaque window lets the pointer fall through wherever its
        // pixels are fully transparent, and the behind-window blur is drawn by the window
        // server, not into our pixels — so hover over the sidebar's ground came and went
        // with the glyphs under it. A hair of alpha makes the whole window hit-testable and
        // draws nothing anyone can see.
        window.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        let delegate = WindowDelegate(store)
        delegates.append(delegate)
        window.delegate = delegate
        // `BrowserWindowHost`, not `BrowserWindow` directly: a window hops profiles in place,
        // so which store it is showing is a thing that changes. The host is what watches it.
        window.contentView = BrowserWindowHost(shown: delegate.shown)
        // Full-size content fills the frame. The content limit avoids minSize's
        // additional toolbar inset on compact windows.
        window.contentMinSize = NSSize(width: 470, height: 380)
        // Position first, autosave second, as SettingsWindow does: `setFrameUsingName`
        // says whether there was a saved frame, and centring after it would throw the
        // saved position away and keep only the size — which is what every launch did.
        let name = isPrivate ? "" : "VaneMain"
        // Windows, not stores: a window that has hopped profiles holds several, and cascading
        // the first real window off a parked one would lose the saved frame.
        if let frame {
            window.setFrame(from: frame)      // moved onto a screen that is still there
        } else if let front = Windows.front(TabStore.all.filter({ $0 !== store && !$0.isParked && !$0.isLittle })) {
            // Beside the window in front, on its screen. A zero point leaves that one where it
            // is and answers with where the next belongs. A Little Vane or a Peek is not a
            // browser window to cascade off: with only one of those open, the saved frame wins.
            // At its size too, as Safari does: the name below is that window's, so this one
            // would otherwise keep the 1280×840 it was made with. Not a full-screen one's.
            if let ahead = front.window, !ahead.styleMask.contains(.fullScreen) {
                window.setFrame(NSRect(origin: window.frame.origin, size: ahead.frame.size), display: false)
            }
            window.cascadeTopLeft(from: front.window?.cascadeTopLeft(from: .zero) ?? NSPoint(x: 40, y: 40))
        } else if name.isEmpty || !window.setFrameUsingName(name) {
            window.center()
        }
        // ponytail: AppKit writes this frame into its own defaults domain, not
        // `UserDefaults.vane`, so a `VANE_DATA_DIR` instance still inherits the real app's
        // window size. Cosmetic, and the upgrade path is saving the frame ourselves — a
        // whole second frame-restoration path for a window that opens in the right place.
        // Taking the name moves the window to the frame last saved under it, too.
        let placed = window.frame
        window.setFrameAutosaveName(name)
        window.setFrame(placed, display: false)
        store.window = window
        // Here, not only in `BrowserWindow.onAppear`: the content view appears before the
        // window is on the store, so a Space pinned to light or dark came up wearing the
        // system's appearance until something else edited it.
        store.applySpaceAppearance()
        SharedTabs.refreshPresentation()
        // A link opened from a floating page may need its first ordinary window, but
        // must leave the source window key just like a background tab does.
        if focus { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        store.extensions.sync()
        // A restored session's splits are not on yet; `Session.restore` sweeps after them.
        if session == nil { Archive.sweep([store]) }
        return store
    }

    /// Make a profile active and put a window for it in front: the one that is already open,
    /// the one the front window has parked behind the profile it is showing, else its restored
    /// session, else a fresh window. This is what a "Profiles" menu item calls.
    @discardableResult
    package static func switchTo(profile: Profile) -> TabStore {
        ProfileManager.shared.active = profile
        if let existing = current(in: profile.id) {
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        // A window that has walked along the strip into another profile is still holding this
        // one, parked, with its pages loaded. Bringing that back is the same window — opening
        // a second one for a profile the user can already see the Spaces of would be two
        // windows where the strip says there is one.
        if let front = main, let window = front.window,
           let held = parked(profile.id, in: window),
           let space = held.currentSpace ?? Spaces.resolve(nil, for: profile),
           let hopped = hop(front, to: space) {
            window.makeKeyAndOrderFront(nil)
            return hopped
        }
        if Session.restore(profile: profile), let restored = current(in: profile.id) { return restored }
        return open(profile: profile)
    }

    /// Select an open tab, including stashed Spaces behind another profile in this window.
    /// The command bar lists tabs from every store; a parked store has no `window` to raise,
    /// so bring its profile to the front before selecting its tab.
    @discardableResult
    package static func reveal(_ tab: Tab, in owner: TabStore) -> Bool {
        guard owner.everyTab.contains(where: { $0 === tab }) else { return false }
        if let window = owner.parkedIn {
            guard let showing = TabStore.all.first(where: { $0.window === window }),
                  let spaceID = owner.space(stashing: tab.id) ?? owner.currentSpaceID,
                  let space = owner.spaces.first(where: { $0.id == spaceID }),
                  hop(showing, to: space) === owner else { return false }
        } else if owner.window == nil {
            return false
        }
        owner.reveal(tab.id)
        owner.window?.makeKeyAndOrderFront(nil)
        owner.focusPageAfterHop()
        return true
    }

    // MARK: Hopping profile in place

    /// Show another profile in this window, in place.
    ///
    /// Arc's Spaces strip runs across every profile, so walking off the end of one profile's
    /// Spaces arrives in the next profile's — in the *same* window, not another one. A window
    /// keeps one store per profile it has been in: the one on screen, and the ones parked
    /// behind it with their pages still loaded and their Spaces still stashed, so hopping back
    /// is as cheap as a Space switch.
    ///
    /// Not one store showing two profiles: a `TabStore` is built out of its profile's website
    /// data store, cookie jar, history, favicon cache and extension host, and none of those
    /// can be re-homed under a live web view. The window swaps which store it points at
    /// instead. BrowserWindowHost keeps each profile's interface with its parked store,
    /// so returning reuses the page host and sidebar rather than rebuilding them.
    ///
    /// Returns nil, changing nothing, for a window that has no profile to hop *to*: a private
    /// window and a Little Vane are both spaceless.
    @discardableResult
    static func hop(_ store: TabStore, to space: Space) -> TabStore? {
        guard !store.isPrivate, !store.isLittle, !store.isParked,
              space.profileID != store.profileID,
              let window = store.window,
              let delegate = window.delegate as? WindowDelegate,
              let profile = ProfileManager.shared.profiles.first(where: { $0.id == space.profileID })
        else { return nil }
        // Every route into a hop must persist the departing Space, including the Profiles
        // menu's direct call above. Otherwise its tabs exist only in the parked store until
        // the next session save and a crash before then loses them.
        store.saveCurrentSpace()
        // A Peek over this window shows the departing profile's page: ⌘O or a ⌘-click in it
        // would hand that page to the store being parked, out of sight. It goes with it.
        if Peek.live?.parent === store { Peek.close(animated: false) }
        // A keyboard or menu switch can leave from under the Library. Its visit ends here,
        // or the parked profile would come back with the panel up, or with an opening swipe
        // still to land.
        if store.libraryOpen || store.librarySwipeMonitor.intendsOpen(in: store) {
            Motion.instant { Library.close(store) }
        }
        // Either the store this window already has for that profile, or a new one opened
        // straight into the Space being walked to — there is no intermediate Space to show.
        let arriving = parked(profile.id, in: window)
            ?? TabStore(profileID: profile.id, space: space)
        // Visibility belongs to the window, across every Space and profile. Apply it
        // before mounting the arriving host, including when reusing a parked profile.
        arriving.sidebarShown = store.sidebarShown
        arriving.sidebarPeeking = store.sidebarPeeking
        arriving.sidebarPresentationRevision &+= 1
        if let slide = (window.contentView as? BrowserWindowHost)?.spaceSlide,
           slide.isActive, slide.isSource(store) {
            // Hide live rows and carry the gesture's tint/footer before mounting the
            // arriving profile. The native sidebar continues travelling above this host.
            slide.attach(arriving)
        }
        store.sidebarPeeking = false
        Habits.switched(store, to: nil)
        Habits.selected(store, tab: nil)
        store.parkedIn = window
        store.window = nil
        store.profileVisible = false
        arriving.parkedIn = nil
        arriving.window = window
        arriving.profileVisible = true
        ProfileManager.shared.active = profile
        // Live folders keep themselves filled for as long as a window is showing the profile.
        LiveFoldersHooks.begin(profile.id)
        // A Space deleted while this store was parked leaves it pointing at one that is not
        // on disk, and an ordinary window always shows a real Space.
        arriving.resolveStaleSpace()
        let parkedOn = arriving.current
        arriving.switchTo(space: space)         // a no-op for a store built into it just now
        Archive.sweep([arriving])
        if arriving.spaceArrival == nil { Habits.switched(arriving, to: arriving.currentSpaceID) }
        if arriving.tabArrival == nil { Habits.selected(arriving, tab: arriving.current) }
        arriving.applySpaceAppearance()
        delegate.shown.store = arriving         // expose only the finalized destination
        // A cached host can take another display turn to acknowledge visibility.
        // The next gesture already belongs to this profile when hop returns.
        arriving.librarySwipeMonitor.install(arriving)
        if arriving.sidebarShown || arriving.sidebarPeeking {
            arriving.spaceGesture.monitor.install(arriving)
        }
        SharedTabs.refreshPresentation()
        store.extensions.sync()
        arriving.extensions.sync()
        // The parked profile is intentionally absent from SharedTabs' visible-window
        // election. Its outgoing panes still need their call departure considered.
        store.onScreenTabs.forEach(CallPopout.presentationChanged)
        // A playing video pops out as it does on any other way out of a tab, and comes home to
        // the page this window is back on. A page arrived at by selection has been told already.
        for tab in store.onScreenTabs where tab.existingWeb != nil { PictureInPicture.enterIfPlaying(tab) }
        if arriving.current == parkedOn {
            for tab in arriving.onScreenTabs where tab.existingWeb != nil { PictureInPicture.exitIfAuto(tab) }
        }
        // Also set synchronously: a cached host may already have observed this title while
        // its profile was parked and had no window to update.
        window.title = WindowTitle.current(in: arriving)
        rebuild()                               // the Spaces menu's checkmark has changed profile
        // Swapping the profile host detaches the old first responder. Put the keyboard on
        // the arriving page once AppKit has mounted it, so a keyboard switch can keep typing.
        arriving.focusPageAfterHop()
        return arriving
    }

    /// Take a store's pages down: see `Tab.tearDown`. Every Space it was keeping alive
    /// behind its own goes too — see `Stash`.
    fileprivate static func drop(_ store: TabStore) {
        let pages = store.everyTab
        Library.shared.forgetPrivateQuery(in: store)
        TabStore.all.removeAll { $0 === store }
        SharedTabs.release(pages, excluding: store)
        store.extensions.sync()
        // After the removal, so it can see whether this was the profile's last window: the
        // live folders' timer must not outlive the sidebar drawing them.
        LiveFoldersHooks.forgetProfile(store.profileID)
    }

    /// A deleted profile's pages go with it, as its pop-ups do: nothing done in them could be
    /// kept. A window showing it moves on to the profile that is active now.
    static func forget(profileID: UUID) {
        let going = TabStore.all.filter { $0.profileID == profileID && ($0.window != nil || $0.isParked) }
        guard !going.isEmpty else { return }
        let space = Spaces.resolve(nil, for: ProfileManager.shared.active)
        for store in going {
            if let window = store.window, store.isLittle || space.flatMap({ hop(store, to: $0) }) == nil { window.close() }
            if TabStore.all.contains(where: { $0 === store }) { drop(store) }
        }
        SharedTabs.refreshPresentation()
    }

    /// The store this window is holding for `profileID` behind the one it is showing, if it
    /// has been in that profile before.
    private static func parked(_ profileID: UUID, in window: NSWindow) -> TabStore? {
        TabStore.all.first { $0.parkedIn === window && $0.profileID == profileID }
    }

    @MainActor fileprivate final class WindowDelegate: NSObject, NSWindowDelegate {
        /// Which of the window's stores is on screen. A window keeps one store per profile it
        /// has been in (see `hop`), so the delegate follows the swap rather than holding one
        /// store for the window's life — and the chrome watches the same object.
        let shown: ShownStore
        var store: TabStore { shown.store }
        init(_ store: TabStore) { shown = ShownStore(store) }
        /// Belt and braces around `VaneWindow.layoutIfNeeded`: a resize that AppKit satisfies
        /// without a full layout pass still moves the lights, and this catches it.
        /// The store's window, not the notification's: a `Notification` is not Sendable and
        /// may not cross into the main actor, while the store already holds the window.
        @MainActor private func recentre() {
            (store.window as? VaneWindow)?.centreTrafficLights()
        }
        func windowDidResize(_ n: Notification) { recentre() }
        func windowWillStartLiveResize(_ n: Notification) {
            (store.window as? VaneWindow)?.beginPageResize()
        }
        func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
            (sender as? VaneWindow)?.proposedPageResize(frameSize) ?? frameSize
        }
        func windowDidEndLiveResize(_ n: Notification) {
            (store.window as? VaneWindow)?.endPageResize()
            recentre()
        }
        func windowDidBecomeKey(_ n: Notification) {
            recentre()
            MainActor.assumeIsolated {
                // Another window's profile stayed the one the menus export and delete.
                if !store.isPrivate, ProfileManager.shared.active.id != store.profileID,
                   let profile = ProfileManager.shared.profiles.first(where: { $0.id == store.profileID }) {
                    ProfileManager.shared.active = profile
                }
                rebuild(); SharedTabs.refreshPresentation(); store.extensions.sync()
            }
        }
        func windowDidResignKey(_ n: Notification) {
            recentre()
            MainActor.assumeIsolated { store.extensions.sync() }
        }
        func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
            VaneWindow.fullScreenPresentation(proposed)
        }
        func windowDidEnterFullScreen(_ n: Notification) { recentre() }
        func windowDidExitFullScreen(_ n: Notification) { recentre() }
        /// AppKit reports a failed transition only to the delegate; the sidebar's top row
        /// listens for it to undo the corner it moved its toggle into.
        func windowDidFailToEnterFullScreen(_ window: NSWindow) {
            NotificationCenter.default.post(name: VaneWindow.fullScreenFailed, object: window)
        }
        func windowDidFailToExitFullScreen(_ window: NSWindow) {
            NotificationCenter.default.post(name: VaneWindow.fullScreenFailed, object: window)
        }
        /// Arc's auto picture-in-picture, the other way out of a page: minimising the window
        /// pops the playing video out, and bringing the window back puts it home. *Will*, not
        /// did: the page has to still be on screen when it is asked, the same reason
        /// `enterIfPlaying` keeps the tab mounted while it waits for the answer.
        /// Every pane of a split, not just the focused one — the other pane is just as much
        /// what the user was watching.
        func windowWillMiniaturize(_ n: Notification) {
            MainActor.assumeIsolated { store.onScreenTabs.forEach { PictureInPicture.enterIfPlaying($0, minimizingWindow: store.window) } }
        }
        func windowDidDeminiaturize(_ n: Notification) {
            MainActor.assumeIsolated { store.onScreenTabs.forEach(PictureInPicture.exitIfAuto) }
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool { LeavePrompt.closes(sender) }
        func windowWillClose(_ n: Notification) {
            MainActor.assumeIsolated {
                // An Easel's open text box: a closing window's views are not told they are going.
                // ponytail: one being typed in in another window is saved and closed too.
                NotificationCenter.default.post(name: AppLifecycle.savesDrafts, object: nil)
                Session.enqueueSave()
                // Every store the window is holding, not only the one on screen: a window
                // that has hopped profiles keeps the ones behind it alive, pages and all.
                // See `hop`.
                let window = store.window
                let held = [store] + (window.map { w in
                    TabStore.all.filter { $0.parkedIn === w }
                } ?? [])
                held.forEach(Windows.drop)
                // The save above still held this window; the next autosave must drop it
                // even when closing it published nothing (a background window's ×).
                Session.dirty = true
                if !store.isPrivate, !AppLifecycle.shared.quitInProgress {
                    // Next turn: ⌥-click on × closes every window in this one, and then none of
                    // them was put away beside another.
                    let profile = store.profileID
                    DispatchQueue.main.async { Session.closed(profile: profile) }
                }
                SharedTabs.refreshPresentation()
                delegates.removeAll { $0 === self }
            }
        }
    }
}

/// Which `TabStore` a window is showing right now.
///
/// A window hops profiles in place — Arc's Spaces strip runs across every profile — so the
/// store is not fixed for the window's life. One small object, watched by the chrome and
/// written by `Windows.hop`, is the whole of that.
@MainActor final class ShownStore: ObservableObject {
    @Published var store: TabStore
    init(_ store: TabStore) { self.store = store }
}

/// The window owns this root's frame. Propagate a native size change through
/// SwiftUI immediately so WebKit receives its viewport before the next commit.
/// Only update the hosting root here; walking every native descendant's layout
/// during the resize also reflows the sidebar's retained controls unnecessarily.
/// Open search owns its window. Nothing behind it takes a shortcut, focus, hover or a
/// tooltip. Not `.disabled` on the browser: flipping that re-renders every control in the
/// window, a 40 ms stall each time search opens and closes.
@MainActor enum SearchCover {
    /// Posted as search opens, so hover lit behind it clears.
    static let opened = Notification.Name("VaneSearchOpened")

    /// True for a view inside a browser host whose search is open (not search's own surface).
    static func covers(_ view: NSView) -> Bool {
        sequence(first: view, next: \.superview).contains { ($0 as? SearchCoveredHost)?.searchOwnsInput == true }
    }

    /// For SwiftUI hover, which has no view: search open in the window under the pointer,
    /// unless `surface` is search itself.
    static func blocksHover(onSearchSurface surface: Bool) -> Bool {
        guard !surface else { return false }
        let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        guard let window = NSApp.window(withWindowNumber: number) else { return false }
        return TabStore.all.contains { $0.window === window && $0.profileVisible && $0.palette != nil }
    }
}

@MainActor protocol SearchCoveredHost: AnyObject { var searchOwnsInput: Bool { get } }

extension EnvironmentValues {
    /// Set on search's own surface, whose controls stay live while it is open.
    @Entry var searchSurface = false
}

extension View {
    /// `onHover` into `hovering`, held off behind open search and cleared as it opens.
    func searchGatedHover(_ hovering: Binding<Bool>, enabled: Bool = true) -> some View {
        modifier(SearchGatedHover(hovering: hovering, enabled: enabled))
    }
}

private struct SearchGatedHover: ViewModifier {
    @Binding var hovering: Bool
    let enabled: Bool
    @Environment(\.searchSurface) private var surface

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 && enabled && !SearchCover.blocksHover(onSearchSurface: surface) }
            .onReceive(NotificationCenter.default.publisher(for: SearchCover.opened)) { _ in
                if hovering, !surface { Motion.instant { hovering = false } }
            }
    }
}

@MainActor final class BrowserHostingView<Content: View>: NSHostingView<Content>, SearchCoveredHost {
    private var applyingFrame = false
    weak var store: TabStore?

    var searchOwnsInput: Bool { store?.palette != nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        searchOwnsInput ? false : super.performKeyEquivalent(with: event)
    }

    override var needsLayout: Bool {
        get { super.needsLayout }
        set { if !newValue || !BufferedResizeLayout.hold(self) { super.needsLayout = newValue } }
    }
    override func layout() { if !BufferedResizeLayout.hold(self) { super.layout() } }

    /// AppKit's drag-region pass asks this on every frame that moves a view under the
    /// titlebar, and SwiftUI answers by walking the whole window's focus tree — about a
    /// third of each Library or sidebar slide frame. Nothing gains or loses
    /// focusability mid-slide, so answer as the motion began.
    private var focusAnswerDuringMotion: (motion: Int, answer: Bool)?
    override var acceptsFirstResponder: Bool {
        if searchOwnsInput { return false }
        guard let window = window as? VaneWindow, window.isChromeMoving else {
            focusAnswerDuringMotion = nil
            return super.acceptsFirstResponder
        }
        if let cached = focusAnswerDuringMotion, cached.motion == window.chromeMotion { return cached.answer }
        let answer = super.acceptsFirstResponder
        focusAnswerDuringMotion = (window.chromeMotion, answer)
        return answer
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previous = frame.size
        super.setFrameSize(newSize)
        guard previous != newSize, window != nil, !isHiddenOrHasHiddenAncestor,
              !applyingFrame else { return }
        guard (window as? VaneWindow)?.isCommittingBufferedPageResize != true else { return }
        applyingFrame = true
        defer { applyingFrame = false }
        super.layout()
    }
}

/// `NSWindow.setFrame` resizes the theme frame, lays the view tree out, and only
/// then resizes the content view. The first step's safe-area and window-geometry
/// notifications dirty every hosting root, so that layout ran SwiftUI's graphs at
/// the old size before the real pass at the new one: a quarter of the main thread
/// per live-resize frame. While the buffer installs its own frame, hosting roots
/// hold those requests; the window re-asserts them once the frame is in place, so
/// the display cycle lays the tree out once, at the new size, in the same commit.
/// A request already pending when the commit begins cannot be withdrawn (AppKit
/// keeps its flag through `needsLayout = false`), so they hold `layout()` itself too.
@MainActor enum BufferedResizeLayout {
    private final class Held { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
    private static var held: [Held] = []

    /// True when `view`'s layout request waits for `release()`.
    static func hold(_ view: NSView) -> Bool {
        guard (view.window as? VaneWindow)?.isCommittingBufferedPageResize == true else { return false }
        if !held.contains(where: { $0.view === view }) { held.append(Held(view)) }
        return true
    }

    static func release() {
        let views = held
        held.removeAll()
        views.forEach { $0.view?.needsLayout = true }
    }
}

/// An empty search layer must pass clicks through to the page and sidebar.
private final class BrowserPaletteLayer: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private final class BrowserPaletteHost: NSHostingView<AnyView> {
    weak var store: TabStore?

    /// No stale-size relayout inside a buffered window commit; see `BufferedResizeLayout`.
    override var needsLayout: Bool {
        get { super.needsLayout }
        set { if !newValue || !BufferedResizeLayout.hold(self) { super.needsLayout = newValue } }
    }
    override func layout() { if !BufferedResizeLayout.hold(self) { super.layout() } }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard store?.palette != nil else { return nil }
        return super.hitTest(point)
    }
}

/// Retained native hosts per profile preserve SwiftUI state and WebKit backing
/// frames. Search has its own layer above both live chrome and native Space travel.
@MainActor final class BrowserWindowHost: NSView {
    let footerPresentation = SpaceFooterPresentation()
    private struct ProfileHosts {
        let content: NSView
        let palette: BrowserPaletteHost
        var views: [NSView] { [content, palette] }
    }
    private var hosts: [ObjectIdentifier: ProfileHosts] = [:]
    private let paletteLayer = BrowserPaletteLayer()
    private var current: ObjectIdentifier?
    private var subscription: AnyCancellable?
    nonisolated(unsafe) private var styleObserver: (any NSObjectProtocol)?
    private var systemAppearance: NSKeyValueObservation?
    private(set) var spaceSlide: ProfileSpaceSlide?
    private var queuedSpaceSelection: (slide: ProfileSpaceSlide, target: Space)?
    private var queueRevision = UUID()

    func clearQueuedSpaceSelection() {
        queuedSpaceSelection = nil
        queueRevision = UUID()
    }

    func queueSpaceSelection(_ target: Space, after slide: ProfileSpaceSlide) {
        clearQueuedSpaceSelection()
        queuedSpaceSelection = (slide, target)
    }

    func takeQueuedSpaceSelection() -> Space? {
        let target = queuedSpaceSelection?.target
        clearQueuedSpaceSelection()
        return target
    }

    func beginSpaceSlide(_ slide: ProfileSpaceSlide, preservingGround: Bool = false) {
        // Capture before cancel resolves the old selection's final wash. The replacement
        // sidebar continues its presentation, so its background must continue it too.
        let ground = preservingGround ? spaceSlide.flatMap { $0.isActive ? $0.captureGroundPresentation() : nil } : nil
        cancelSpaceSlide()
        slide.groundStart = ground
        spaceSlide = slide
        // Idle surfaces are already above the live host. Re-adding one detaches its
        // backing layer until AppKit's next display turn, leaving hidden live rows blank.
        if slide.superview !== self {
            mountSpaceSlide(slide)
            // A cold insertion has no committed backing hierarchy yet. Complete that
            // AppKit display pass before track/start transfers visibility from live rows.
            if slide.layer?.superlayer !== layer { window?.displayIfNeeded() }
        }
    }

    /// Warm preparations and cold gestures share the same native stacking order.
    func mountSpaceSlide(_ slide: ProfileSpaceSlide) {
        addSubview(slide, positioned: .below, relativeTo: paletteLayer)
    }

    func didFinishSpaceSlide(_ slide: ProfileSpaceSlide) {
        guard spaceSlide === slide else { return }
        spaceSlide = nil
        guard let queued = queuedSpaceSelection, queued.slide === slide else { return }
        queuedSpaceSelection = nil
        let revision = queueRevision
        let arrivedID = slide.completedSpaceID
        let window = window
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.queueRevision == revision,
                  self.spaceSlide == nil,
                  let arriving = TabStore.all.first(where: { $0.window === window }),
                  arriving.currentSpaceID == arrivedID, !arriving.libraryOpen,
                  arriving.sidebarShown || arriving.sidebarPeeking else { return }
            // The visible destination has reached rest and its live rows are drawn.
            // Revalidate the last requested Space through the arriving profile's monitor.
            arriving.spaceGesture.monitor.select(queued.target, in: arriving)
        }
    }

    func cancelSpaceSlide() {
        clearQueuedSpaceSelection()
        spaceSlide?.cancel()
        spaceSlide = nil
    }

    init(shown: ShownStore) {
        super.init(frame: .zero)
        paletteLayer.frame = bounds
        paletteLayer.autoresizingMask = [.width, .height]
        addSubview(paletteLayer)
        subscription = shown.$store.sink { [weak self] store in self?.show(store) }
        styleObserver = NotificationCenter.default.addObserver(forName: Look.macStyleChanged, object: nil,
                                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshForStyle() }
        }
        systemAppearance = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.pinParkedProfiles() }
        }
    }

    deinit { styleObserver.map(NotificationCenter.default.removeObserver) }

    /// SwiftUI follows Mac style on its own and the native footer reconfigures from SwiftUI;
    /// hidden Space-swipe previews were drawn in the old style, so drop them. The window's
    /// tree, pages and focus stay as they are. `InterfaceStyle.update` re-seats the lights.
    private func refreshForStyle() {
        for store in TabStore.all where store.window === window { store.spaceGesture.monitor.relieveMemoryPressure() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func profileHosts(for store: TabStore) -> ProfileHosts {
        let id = ObjectIdentifier(store)
        if let existing = hosts[id] { return existing }
        let content = BrowserHostingView(rootView: BrowserWindow(presentsPalette: false)
            .environmentObject(store)
            .environmentObject(ProfileManager.shared)
            .environment(\.spaceFooterPresentation, footerPresentation)
            .font(Look.text)
            .drawnActive())
        WindowActivation.ignore(in: content)
        // The outer native container supplies the frame; do not separately
        // measure minimum, ideal and maximum sizes on each resize.
        content.sizingOptions = []
        content.store = store
        let palette = BrowserPaletteHost(rootView: AnyView(BrowserPaletteOverlay()
            .environmentObject(store)
            .environmentObject(ProfileManager.shared)
            .spaceChrome(store)
            .vaneMotionPolicy()
            .font(Look.text)
            .ignoresSafeArea()))
        palette.store = store
        palette.sizingOptions = []
        let host = ProfileHosts(content: content, palette: palette)
        hosts[id] = host
        return host
    }

    /// A committed profile already has its captured native rows. Prepare the
    /// displayed roots without walking the parked profiles' pending layouts.
    func layoutDisplayedProfile() {
        guard let current, let host = hosts[current] else { return }
        host.content.layoutSubtreeIfNeeded()
        host.palette.layoutSubtreeIfNeeded()
    }

    private func show(_ store: TabStore) {
        let id = ObjectIdentifier(store)
        footerPresentation.activate(store)
        guard current != id else { return }
        // Profile deletion can release a parked store. Do not keep its interface alive.
        let kept = Set(TabStore.all.map(ObjectIdentifier.init)).union([id])
        for stale in Array(hosts.keys) where !kept.contains(stale) {
            hosts.removeValue(forKey: stale)?.views.forEach { $0.removeFromSuperview() }
        }
        let host = profileHosts(for: store)
        let departing = current.flatMap { hosts[$0] }
        for view in host.views {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
        }
        if host.content.superview !== self {
            addSubview(host.content, positioned: .below, relativeTo: (spaceSlide as NSView?) ?? paletteLayer)
        }
        if host.palette.superview !== paletteLayer { paletteLayer.addSubview(host.palette) }
        // Keep both trees mounted when parking a profile, including a typed query.
        if let departing, let holder = window?.firstResponder as? NSView,
           departing.views.contains(where: { holder.isDescendant(of: $0) }) {
            window?.makeFirstResponder(nil)
        }
        departing?.views.forEach { $0.isHidden = true }
        host.content.appearance = nil
        host.views.forEach { $0.isHidden = false }
        current = id
        pinParkedProfiles()
        // A hidden page stops drawing: a parked profile's shared one goes to its stage, and
        // comes back with the profile.
        ShareStage.reconcile()
    }

    /// A parked page that followed the window into another profile's light or dark would
    /// come back in the wrong one and correct itself a few frames after it is shown.
    private func pinParkedProfiles() {
        for (id, host) in hosts where id != current {
            guard let store = host.palette.store else { continue }
            host.content.appearance = store.pinnedAppearance(of: store.chromeSpace) ?? NSApp.effectiveAppearance
        }
    }
}

/// Native previews use the same theme as live chrome. The search overlay and its
/// scrim composite above them, including during search's appearance/dismissal fade.
fileprivate struct NativeSpacePreview: View {
    let preview: SpacePreviewList
    let scope: SidebarNativeReadinessScope
    let theme: SpaceChromeTheme
    let scheme: ColorScheme
    let windowWidth: CGFloat

    var body: some View {
        preview.equatable()
            .environment(\.sidebarWindowWidth, windowWidth)
            .environment(\.sidebarNativeReadinessScope, scope)
            .environment(\.spaceChromeTheme, theme)
            .environment(\.colorScheme, scheme)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .drawnActive()
    }
}

/// Keep the same two sidebar surfaces on a native track from finger movement through
/// landing, including page selection underneath it and a profile host handoff.
/// A captured, frozen sidebar: never focusable, so the titlebar's per-frame focus
/// question does not walk its SwiftUI focus tree while it slides.
private final class SpacePreviewHost<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { false }
    /// What idle preparation last drew here; nil if that has to be drawn again regardless.
    var ink: SpacePreviewList.Ink?
}

@MainActor final class ProfileSpaceSlide: NSView {
    private(set) var outgoing: NSView
    private var incoming: NSView
    private var direction: Int
    private(set) var targetID: UUID
    private var originPreview: SpacePreviewList
    private var targetPreview: SpacePreviewList
    private var preparedOrigin: Space
    private var preparedTarget: Space
    private let preparedFrame: NSRect
    private weak var source: TabStore?
    private weak var destination: TabStore?
    private var finished = false
    private var ownsSidebarVisibility = false
    private var completingSelection = false
    private let includesFavorites: Bool
    private let travelWidth: CGFloat
    private let contentInset: CGFloat
    private var completion: (() -> Void)?
    private var lastTracking: (offset: CGFloat, time: TimeInterval)?
    private var trackingVelocity: CGFloat = 0
    private var lastPublishedDrag: CGFloat
    private var progressLink: CADisplayLink?
    private weak var retirementStore: TabStore?
    private var retirementSpaceID: UUID?
    private var retirementScheduled = false
    private var retirementTimeout: DispatchWorkItem?
    private var retirementReadinessObservation: UUID?
    private var retired = false
    private var wasAttachedToWindow = false
    private let requiresNativePopulation: Bool
    private let outgoingReadinessScope: SidebarNativeReadinessScope
    /// The deepest live scroll offset the outgoing capture has rows for.
    var outgoingCoveredOffset: CGFloat { originPreview.coveredOffset }
    private let incomingReadinessScope: SidebarNativeReadinessScope
    private var sidebarAcknowledgements: [ObjectIdentifier: (spaceID: UUID?, atRest: Bool)] = [:]
    var offset: CGFloat { (outgoing.layer?.presentation()?.frame.minX ?? outgoing.frame.minX) - contentInset }
    private var motionObserver: NSObjectProtocol?

    init(frame: NSRect, outgoing: SpacePreviewList, incoming: SpacePreviewList,
         drag: CGFloat, direction: Int, source: TabStore, includesFavorites: Bool, travelWidth: CGFloat,
         attachesTrees: Bool = true) {
        requiresNativePopulation = NativeCachedSidebarBatchesExperiment.enabled
        let outgoingScope = SidebarNativeReadinessScope(store: source, spaceID: outgoing.space.id, surfaceID: UUID())
        let incomingScope = SidebarNativeReadinessScope(store: source, spaceID: incoming.space.id, surfaceID: UUID())
        outgoingReadinessScope = outgoingScope
        incomingReadinessScope = incomingScope
        self.outgoing = Self.tree(outgoing, scope: outgoingScope, in: source)
        self.incoming = Self.tree(incoming, scope: incomingScope, in: source)
        self.direction = direction
        targetID = incoming.space.id
        originPreview = outgoing
        targetPreview = incoming
        preparedOrigin = outgoing.space
        preparedTarget = incoming.space
        preparedFrame = frame
        self.includesFavorites = includesFavorites
        self.travelWidth = travelWidth
        lastPublishedDrag = drag
        contentInset = max(0, (travelWidth - frame.width) / 2)
        self.source = source
        super.init(frame: frame.insetBy(dx: -contentInset, dy: 0))
        wantsLayer = true
        layer?.masksToBounds = true
        self.outgoing.frame = NSRect(origin: NSPoint(x: drag + contentInset, y: 0), size: frame.size)
        self.incoming.frame = NSRect(origin: NSPoint(x: drag + CGFloat(direction) * travelWidth + contentInset, y: 0), size: frame.size)
        // Idle preparation attaches each tree in its own turn: mounted together, the
        // window's next layout pass laid both out in one block.
        if attachesTrees {
            addSubview(self.outgoing)
            addSubview(self.incoming)
        }
        observeMotion()
    }

    private func observeMotion() {
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if Motion.spaceReduced { self?.finish() }
                }
            }
    }

    private static func root(_ preview: SpacePreviewList, scope: SidebarNativeReadinessScope,
                             in store: TabStore) -> NativeSpacePreview {
        let profile = ProfileManager.shared.profiles.first { $0.id == preview.space.profileID } ?? store.profile
        return NativeSpacePreview(preview: preview, scope: scope,
                                  theme: SpaceChromeTheme(space: preview.space, fallback: profile.colorHex),
                                  scheme: preview.colorScheme,
                                  windowWidth: store.window?.contentView?.bounds.width ?? .infinity)
    }

    private static func tree(_ preview: SpacePreviewList, scope: SidebarNativeReadinessScope,
                             in store: TabStore) -> NSView {
        let host = SpacePreviewHost(rootView: root(preview, scope: scope, in: store))
        // Both captures have an explicit native frame. Intrinsic/min/max fitting
        // probes otherwise lay out the frozen rows again during window layout.
        host.sizingOptions = []
        WindowActivation.ignore(in: host)
        host.wantsLayer = true
        return host
    }

    /// Takes a capture that a change retired (`revokePreparation`) back for the next
    /// preparation, which draws again only the side that changed: a tab switch leaves the
    /// neighbours' trees as they are, a change in one neighbour all but that neighbour's.
    /// False for one that was used, or that is not for this place: build a new one then.
    func renew(outgoing: SpacePreviewList, incoming: SpacePreviewList, frame: NSRect, direction: Int,
               source: TabStore, includesFavorites: Bool, travelWidth: CGFloat) -> Bool {
        guard finished, !retired, superview != nil, lastTracking == nil, !hasStartedLanding,
              self.source === source, targetID == incoming.space.id, preparedFrame == frame, self.direction == direction,
              self.includesFavorites == includesFavorites, self.travelWidth == travelWidth else { return false }
        self.outgoing = Self.keep(self.outgoing, for: outgoing, scope: outgoingReadinessScope, in: source)
        self.incoming = Self.keep(self.incoming, for: incoming, scope: incomingReadinessScope, in: source)
        originPreview = outgoing
        targetPreview = incoming
        preparedOrigin = outgoing.space
        preparedTarget = incoming.space
        finished = false
        observeMotion()
        return true
    }

    private static func shown(in view: NSView) -> NativeSpacePreview? {
        (view as? SpacePreviewHost<NativeSpacePreview>)?.rootView
    }

    /// The captures the two trees were last handed.
    var drawnPreviews: [SpacePreviewList?] { [outgoing, incoming].map { Self.shown(in: $0)?.preview } }

    /// The tree a side goes on with: its own, or a new one where a lazy list has other rows.
    private static func keep(_ view: NSView, for preview: SpacePreviewList, scope: SidebarNativeReadinessScope,
                             in store: TabStore) -> NSView {
        if let shown = Self.shown(in: view), preview.canReplace(shown.preview) { return view }
        let fresh = Self.tree(preview, scope: scope, in: store)
        fresh.frame = view.frame
        view.removeFromSuperview()
        return fresh
    }

    /// Hands a tree its side's new capture, at the offset a new tree would open at, unless it
    /// would draw the same again. Only while hidden, which is idle preparation: a landing
    /// prepares again, over rows that are already moving.
    private func refresh(_ view: NSView, with preview: SpacePreviewList, scope: SidebarNativeReadinessScope) {
        defer { view.layoutSubtreeIfNeeded() }
        guard isHidden, let source, let host = view as? SpacePreviewHost<NativeSpacePreview> else { return }
        let shown = host.rootView, root = Self.root(preview, scope: scope, in: source), ink = preview.ink()
        // Rows that are not all in place would be refused at the swipe: draw those again too.
        let same = shown.preview == preview || ink != nil && ink == host.ink
            && (!requiresNativePopulation || SidebarPreviewPopulation.isReady(in: host))
        host.ink = ink
        guard !same || shown.theme != root.theme || shown.scheme != root.scheme
                || shown.windowWidth != root.windowWidth else { return }
        Motion.instant { host.rootView = root }
        host.layoutSubtreeIfNeeded()
        scroll(host, to: preview.scrollOffset)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { wasAttachedToWindow = true }
        else if wasAttachedToWindow, !retired { cancel() }
    }

    /// A completed cover can remain mounted for presentation handoff. Its identity is
    /// still useful for cleanup, but it must never reacquire input or animation ownership.
    var isActive: Bool { !finished }
    private var restingSpaceID: UUID?
    fileprivate var completedSpaceID: UUID { restingSpaceID ?? targetID }
    func isDestination(_ store: TabStore) -> Bool { destination === store }
    func isSource(_ store: TabStore) -> Bool { source === store }

    func attach(_ store: TabStore) {
        // Activation can replace the profile host during travel or inside completion.
        // Both keep this overlay until the arriving sidebar acknowledges its rest state.
        guard (!finished || completingSelection), destination !== store else { return }
        destination = store
        ownsSidebarVisibility = true
        store.spaceGesture.withPresentationUpdate {
            store.spaceSwiping = true
            store.spaceGesture.outgoing = originPreview
            store.spaceGesture.neighbour = preparedTarget
            store.spaceGesture.previewDirection = direction
            store.spaceGesture.nativeDrag = lastPublishedDrag
            store.spaceGesture.profileSlidesFavorites = includesFavorites
            store.spaceGesture.profileSliding = true
        }
        // Paint before BrowserWindowHost exposes a cached root. Its old settled
        // wash must not appear for a frame before the progress display link runs.
        // Until CA commits a new animation, offset can still report its old/model
        // endpoint; retain the progress actually published for this landing.
        store.spaceGesture.trackGround?(Double(min(1, abs(lastPublishedDrag / travelWidth))))
        store.spaceGesture.nativeGroundDidUpdate = { [weak self] in self?.joinDestinationGround() }
        joinDestinationGround()
    }

    private weak var joinedDestinationSurface: ThemeWashSurface?
    private var finishDestinationGround: ((Space?) -> Void)?

    private func joinDestinationGround() {
        guard isActive, let source, let destination, source !== destination,
              let origin = source.spaceGesture.groundSurface,
              let arriving = destination.spaceGesture.groundSurface,
              arriving !== joinedDestinationSurface else { return }
        // A cold host mounts after attach primed the warm one, so its fresh surface
        // has no model yet. Prime it at the finger's progress before joining: the
        // join turns its own first apply into a no-op, and an unpainted wash would
        // commit bare glass for the host's first frame.
        destination.spaceGesture.trackGround?(Double(min(1, abs(lastPublishedDrag / travelWidth))))
        finishDestinationGround?(destination.swipeSpace)
        finishDestinationGround = destination.spaceGesture.joinNativeGround?(origin)
        if finishDestinationGround != nil { joinedDestinationSurface = arriving }
    }

    private func releaseDestinationGround() {
        destination?.spaceGesture.nativeGroundDidUpdate = nil
        finishDestinationGround?(destination?.swipeSpace)
        finishDestinationGround = nil
        joinedDestinationSurface = nil
    }

    func follows(_ target: Space, direction: Int) -> Bool {
        !finished && targetID == target.id && self.direction == direction
    }

    func preparedFor(origin: Space, target: Space, frame: NSRect, width: CGFloat) -> Bool {
        !finished && preparedOrigin == origin && preparedTarget == target
            && preparedFrame == frame && travelWidth == width
            // The Mac turning light or dark redraws no hidden rows, and changes no Space.
            && Self.shown(in: outgoing)?.scheme == originPreview.colorScheme
            && Self.shown(in: incoming)?.scheme == targetPreview.colorScheme
    }

    /// Catch a returning strip or reverse a committed landing. Rebase the same native
    /// rows around the selected page, retaining their actual compositor positions.
    func resumeTracking(in store: TabStore, dx: CGFloat) -> CGFloat? {
        guard isActive, completion != nil, isSource(store) || isDestination(store) else { return nil }
        let rebase = store.currentSpaceID == preparedTarget.id
        guard rebase ? dx * CGFloat(direction) > 0 : store.currentSpaceID == preparedOrigin.id else { return nil }
        let presentedOffset = offset
        animationID = nil
        completion = nil
        progressLink?.invalidate()
        progressLink = nil
        source?.spaceGesture.monitor.interruptLanding()
        destination?.spaceGesture.monitor.interruptLanding()
        releaseDestinationGround()
        finishGround?(source?.swipeSpace)
        finishGround = nil
        if let previous = source, previous !== store {
            Motion.spaceHandoff {
                previous.spaceDrag = 0
                previous.spaceSwiping = false
                previous.spaceGesture.profileSliding = false
            }
        }
        var drag = presentedOffset
        if rebase {
            drag += CGFloat(direction) * travelWidth
            swap(&outgoing, &incoming)
            swap(&originPreview, &targetPreview)
            swap(&preparedOrigin, &preparedTarget)
            targetID = preparedTarget.id
            direction = -direction
        }
        source = store
        destination = nil
        restingSpaceID = nil
        lastTracking = nil
        trackingVelocity = 0
        outgoing.layer?.removeAnimation(forKey: "space-position")
        incoming.layer?.removeAnimation(forKey: "space-position")
        Motion.spaceHandoff {
            store.spaceSwiping = true
            store.spaceGesture.outgoing = originPreview
            store.spaceGesture.neighbour = preparedTarget
            store.spaceGesture.previewDirection = direction
            store.spaceGesture.travelsFavorites = includesFavorites
            store.spaceGesture.drag = drag
            track(drag: drag)
            publishProgress(drag)
        }
        return drag
    }

    var preparedPopulationReady: Bool {
        guard requiresNativePopulation else { return true }
        // Frozen previews currently use eager/lazy rows; their native markers
        // provide readiness. Honor coordinator requirements if a native section
        // is introduced, without requiring registrations from the existing path.
        return SidebarNativeReadinessCoordinator.shared.isReady(outgoingReadinessScope, allowingUnregistered: true)
            && SidebarNativeReadinessCoordinator.shared.isReady(incomingReadinessScope, allowingUnregistered: true)
            && SidebarPreviewPopulation.isReady(in: outgoing)
            && SidebarPreviewPopulation.isReady(in: incoming)
    }

    /// Finger tracking changes only layer positions; the two hosted lists are laid out once.
    func track(drag: CGFloat, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isActive else { return }
        ownsSidebarVisibility = true
        lastPublishedDrag = drag
        if let previous = lastTracking {
            let dt = now - previous.time
            if dt > 0.001, dt < 0.1 { trackingVelocity = (drag - previous.offset) / dt }
            else { trackingVelocity = 0 }
        }
        lastTracking = (drag, now)
        // Moving the captures under the titlebar asks every hosting view for focus; let
        // the window's own root reuse its answer while the finger moves.
        (window as? VaneWindow)?.noteChromeMotion(through: 0.12)
        if let gesture = source?.spaceGesture {
            if gesture.profileSlidesFavorites != includesFavorites { gesture.profileSlidesFavorites = includesFavorites }
            if !gesture.profileSliding { gesture.profileSliding = true }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outgoing.setFrameOrigin(NSPoint(x: drag + contentInset, y: 0))
        incoming.setFrameOrigin(NSPoint(x: drag + CGFloat(direction) * travelWidth + contentInset, y: 0))
        CATransaction.commit()
        (superview as? BrowserWindowHost)?.footerPresentation.track(
            origin: preparedOrigin.id, target: preparedTarget.id,
            fraction: Double(min(1, abs(drag / travelWidth))))
    }

    func prepare() {
        prepareOutgoing()
        prepareIncoming()
    }
    /// Each side is a whole hosting tree: idle preparation lays them out a turn apart.
    func prepareOutgoing() {
        if outgoing.superview !== self { addSubview(outgoing, positioned: .below, relativeTo: nil) }
        refresh(outgoing, with: originPreview, scope: outgoingReadinessScope)
    }
    func prepareIncoming() {
        if incoming.superview !== self { addSubview(incoming) }
        refresh(incoming, with: targetPreview, scope: incomingReadinessScope)
    }

    @discardableResult private func scroll(_ view: NSView, to offset: CGFloat) -> Bool {
        guard let scroll = SidebarSectionsViewport.scrollView(in: view) else { return false }
        if abs(scroll.documentVisibleRect.minY - offset) > 0.5 {
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        return true
    }

    /// Scrolling changes the viewport, not the captured row structure. Bring the
    /// existing outgoing clip view to the live offset when the gesture claims it.
    func updatePreparedScrollOffset(_ offset: CGFloat) -> Bool {
        scroll(outgoing, to: offset) && preparedPopulationReady
    }

    fileprivate var groundStart: ThemeWashPresentation?
    fileprivate func captureGroundPresentation() -> ThemeWashPresentation? {
        (destination ?? source)?.spaceGesture.captureGround?()
    }
    private var finishGround: ((Space?) -> Void)?
    private var animationID: UUID?
    private(set) var hasStartedLanding = false
    private var committedTrackingVelocity: CGFloat?

    private func freshTrackingVelocity(at now: TimeInterval) -> CGFloat {
        guard let lastTracking,
              now - lastTracking.time < 0.1 else { return 0 }
        return trackingVelocity
    }

    /// Selection stays queued until after its input action returns. A sidebar
    /// hidden before that turn must still finish the committed profile change.
    func armLanding(to target: Space, at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                    completion: @escaping () -> Void) {
        guard isActive else { return }
        // A committed release owns this sample even if page preparation takes
        // longer than the finger-event freshness window.
        committedTrackingVelocity = freshTrackingVelocity(at: now)
        ownsSidebarVisibility = true
        self.completion = completion
        restingSpaceID = target.id
        source?.spaceGesture.withPresentationUpdate {
            source?.spaceGesture.profileSlidesFavorites = includesFavorites
            source?.spaceGesture.profileSliding = true
        }
    }

    func start(duration: TimeInterval, returning: Bool = false, completion: @escaping () -> Void) {
        guard isActive else { return }
        let releaseVelocity = committedTrackingVelocity ?? freshTrackingVelocity(at: ProcessInfo.processInfo.systemUptime)
        committedTrackingVelocity = nil
        hasStartedLanding = true
        ownsSidebarVisibility = true
        self.completion = completion
        restingSpaceID = returning ? preparedOrigin.id : targetID
        let animationID = UUID()
        self.animationID = animationID
        let presentedGround = groundStart ?? (finishGround != nil ? captureGroundPresentation() : nil)
        groundStart = nil
        sidebarAcknowledgements.removeAll()
        (window as? VaneWindow)?.noteChromeMotion(through: duration)
        publishProgress(offset)
        source?.spaceGesture.profileSlidesFavorites = includesFavorites
        source?.spaceGesture.profileSliding = true
        prepare()
        guard let outgoingLayer = outgoing.layer, let incomingLayer = incoming.layer else {
            finish()
            return
        }
        let fromOutgoing = outgoingLayer.presentation()?.position ?? outgoingLayer.position
        let fromIncoming = incomingLayer.presentation()?.position ?? incomingLayer.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let endpoint: CGFloat = returning ? 0 : -CGFloat(direction) * travelWidth
        outgoing.setFrameOrigin(NSPoint(x: endpoint + contentInset, y: 0))
        incoming.setFrameOrigin(NSPoint(x: endpoint + CGFloat(direction) * travelWidth + contentInset, y: 0))
        CATransaction.commit()

        let rate = Float(window?.screen?.maximumFramesPerSecond ?? 60)
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationID == animationID else { return }
                self.finish()
            }
        }
        let animationStart = CACurrentMediaTime()
        var groundTiming: CABasicAnimation?
        var groundFraction = 0.0
        for (layer, from) in [(outgoingLayer, fromOutgoing), (incomingLayer, fromIncoming)] {
            let animation: CABasicAnimation
            if returning {
                let spring = CASpringAnimation(keyPath: "position")
                // Match Look.spaceReturn's response and damping, retaining finger velocity.
                let frequency = 2 * Double.pi / 0.16
                spring.mass = 1
                spring.stiffness = frequency * frequency
                spring.damping = 2 * 0.9 * frequency
                let distance = layer.position.x - from.x
                if distance != 0 { spring.initialVelocity = Double(trackingVelocity / distance) }
                spring.duration = spring.settlingDuration
                animation = spring
            } else {
                let spring = CASpringAnimation(keyPath: "position")
                // Same non-bouncy response as Look.spaceSlide. Scale the physics
                // with custom durations so the sidebar, footer and wash land together.
                let response = Look.spaceSlideResponse * max(duration, 0.001) / Look.spaceSlideDuration
                let frequency = 2 * Double.pi / response
                spring.mass = 1
                spring.stiffness = frequency * frequency
                spring.damping = 2 * frequency
                let distance = layer.position.x - from.x
                if distance != 0 {
                    // Critical damping stays monotonic up to this normalized speed.
                    // Preserve the flick without allowing a fast release to overshoot.
                    spring.initialVelocity = max(0, min(frequency, Double(releaseVelocity / distance)))
                }
                spring.duration = duration
                animation = spring
            }
            // Resolve one shared clock before copying the curve to the wash and
            // footer, including a destination joining on a later display turn.
            animation.beginTime = layer.convertTime(animationStart, from: nil)
            animation.fromValue = NSValue(point: from)
            animation.toValue = NSValue(point: layer.position)
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            layer.add(animation, forKey: "space-position")
            if layer === outgoingLayer {
                groundTiming = animation
                groundFraction = Double(min(1, abs((from.x - outgoingLayer.bounds.width * outgoingLayer.anchorPoint.x - contentInset) / travelWidth)))
            }
        }
        CATransaction.commit()
        // Completion belongs to the two visible row surfaces. The source wash
        // can be parked, and its retained copies deliberately hold their last
        // frame until finish() releases them; they must not gate that release.
        if let groundTiming {
            releaseDestinationGround()
            finishGround?(source?.swipeSpace)
            finishGround = source?.spaceGesture.animateGround?(preparedOrigin, preparedTarget,
                groundFraction, returning ? 0 : 1, groundTiming, presentedGround)
            if let destination {
                destination.spaceGesture.nativeGroundDidUpdate = { [weak self] in self?.joinDestinationGround() }
                joinDestinationGround()
            }
            let footerTiming = groundTiming.copy() as! CABasicAnimation
            // Footer markers own different layers; pass the shared media time
            // explicitly so each marker can convert it to its own local clock.
            footerTiming.beginTime = animationStart
            (superview as? BrowserWindowHost)?.footerPresentation.animate(
                origin: preparedOrigin.id, target: preparedTarget.id,
                from: groundFraction, to: returning ? 0 : 1, timing: footerTiming)
        }
        if let screen = window?.screen ?? NSScreen.main {
            progressLink?.invalidate()
            let link = screen.displayLink(target: self, selector: #selector(advanceProgress(_:)))
            let rate = Float(screen.maximumFramesPerSecond)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            progressLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func advanceProgress(_ link: CADisplayLink) {
        guard !finished, let presentation = outgoing.layer?.presentation() else { return }
        publishProgress(presentation.frame.minX - contentInset)
    }

    private func publishProgress(_ drag: CGFloat) {
        lastPublishedDrag = drag
        guard let window else { return }
        for store in [source, destination].compactMap({ $0 }) {
            // A parked source no longer presents this gesture. Publishing into its
            // footer would render stale metadata and leave a drag for the next visit.
            guard store.window === window else { continue }
            let gesture = store.spaceGesture
            Motion.instant { gesture.nativeDrag = drag }
            gesture.trackGround?(Double(min(1, abs(drag / travelWidth))))
        }
    }

    func cancel() {
        completion = nil
        if finished { retire() }
        else { finish() }
    }

    /// The sidebar owning this overlay has closed. Complete committed selection once,
    /// then uncover the page without waiting for an acknowledgement from a removed tree.
    func sidebarDidDisappear(_ store: TabStore) {
        guard !completingSelection, (destination ?? source) === store,
              !store.sidebarShown, !store.sidebarPeeking else { return }
        (superview as? BrowserWindowHost)?.clearQueuedSpaceSelection()
        // An in-flight completion may attach a different, visible sidebar. Let
        // finish() evaluate that arrival; only an already-finished hidden owner can cut.
        if finished { retire() }
        else { finish() }
    }

    /// An unused idle surface has never owned the gesture's visibility state.
    func discardPreparation() {
        revokePreparation()
        removeFromSuperview()
    }

    /// Everything `discardPreparation` does but leave the window: taking a hidden capture's
    /// hosting trees out of the window is the costly part (a few milliseconds in the
    /// action a tab switch or tab open makes), so that waits for idle and it hides now.
    func revokePreparation() {
        finished = true
        releaseDestinationGround()
        finishGround?(source?.swipeSpace)
        finishGround = nil
        progressLink?.invalidate()
        progressLink = nil
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
        motionObserver = nil
        isHidden = true
    }

    func finish() {
        guard !finished else { return }
        finished = true
        animationID = nil
        progressLink?.invalidate()
        progressLink = nil
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
        motionObserver = nil
        let complete = completion
        completion = nil
        completingSelection = true
        complete?()
        completingSelection = false
        // The wash belongs to the source host. A profile hop parks that host for
        // reuse, so restore its own Space rather than caching the arriving profile's
        // colour. Within one profile, source already selects the destination Space.
        releaseDestinationGround()
        finishGround?(source?.swipeSpace)
        finishGround = nil
        Motion.spaceHandoff {
            destination?.spaceDrag = 0
            destination?.spaceSwiping = false
        }
        if let host = superview as? BrowserWindowHost, host.spaceSlide === self {
            host.footerPresentation.finishProgress()
        }
        // Keep the native rows until the live tree acknowledges its resting identity.
        // The two surfaces contain translucent ink: leaving both visible for extra
        // display frames brightens every row, including a canceled swipe's origin.
        if complete != nil, !Motion.spaceReduced, let window {
            let arriving = destination ?? source
            if let arriving, !arriving.sidebarShown, !arriving.sidebarPeeking {
                retire()
                return
            }
            if let arriving, requiresNativePopulation || arriving.currentSpaceID != preparedOrigin.id
                || arriving.spaceGesture.sectionsView != nil
                || sidebarAcknowledgements[ObjectIdentifier(arriving)] != nil {
                retirementStore = arriving
                retirementSpaceID = arriving.currentSpaceID
                let readinessScope = SidebarNativeReadinessScope(store: arriving, spaceID: arriving.currentSpaceID)
                retirementReadinessObservation = SidebarNativeReadinessCoordinator.shared.observe(readinessScope) { [weak self] in
                    self?.retireIfAcknowledged()
                }
                // A disconnected window may never update its anchor. Bound that
                // exceptional wait; visible sidebar retirement is acknowledged.
                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    // A timer cannot prove delayed native population is ready. Detached
                    // windows cancel unconditionally in viewDidMoveToWindow instead.
                    if self.requiresNativePopulation { self.retireIfAcknowledged() }
                    else { self.retire() }
                }
                retirementTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: timeout)
                retireIfAcknowledged()
            } else {
                scheduleRetirement(in: window)
            }
        } else { retire() }
    }

    /// Called by the live sections' representable after SwiftUI updates their identity
    /// and removes the gesture offset. A display tick alone cannot establish that.
    func sidebarDidUpdate(_ store: TabStore, renderedSpaceID: UUID?, atRest: Bool) {
        // NSHostingView may acknowledge synchronously during completion's final state
        // publication, before finish() knows the arriving store. Retain that rendered
        // identity/rest pair instead of waiting for a second update that may never come.
        guard finished else { return }
        sidebarAcknowledgements[ObjectIdentifier(store)] = (renderedSpaceID, atRest)
        retireIfAcknowledged()
    }

    private func retireIfAcknowledged() {
        guard finished, let store = retirementStore,
              store.currentSpaceID == retirementSpaceID, !store.spaceSwiping,
              SidebarNativeReadinessCoordinator.shared.isReady(
                SidebarNativeReadinessScope(store: store, spaceID: retirementSpaceID),
                allowingUnregistered: !requiresNativePopulation) else { return }
        // Completing the animation does not make the replacement native rows
        // ready. Keep the covered live tree hidden until population can take
        // over, then wait for SwiftUI's actual visibility/rest acknowledgement.
        releaseSidebarVisibility()
        guard let rendered = sidebarAcknowledgements[ObjectIdentifier(store)], rendered.atRest,
              rendered.spaceID == retirementSpaceID, !store.spaceGesture.profileSliding else { return }
        // This acknowledgement is issued by SwiftUI while committing the live opacity
        // and identity. Remove the native list in that same transaction, not two frames
        // later when both lists would already have painted their translucent text.
        retire()
    }

    private func scheduleRetirement(in window: NSWindow) {
        guard !retirementScheduled else { return }
        retirementScheduled = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self else { return }
            guard let window, self.window === window else { self.retire(); return }
            self.superview?.layoutSubtreeIfNeeded()
            _ = SpaceLandingFrame(window: window) { [weak self] in self?.retire() }
        }
    }

    private func retire() {
        guard !retired else { return }
        retired = true
        releaseSidebarVisibility()
        SidebarNativeReadinessCoordinator.shared.removeObservation(retirementReadinessObservation)
        retirementReadinessObservation = nil
        retirementTimeout?.cancel()
        retirementTimeout = nil
        retirementStore = nil
        sidebarAcknowledgements.removeAll()
        let host = superview as? BrowserWindowHost
        // Hidden now, in the transaction that reveals the live rows; out of the window
        // once motion is over. Tearing down its two hosting trees here cost ~30 ms of
        // main thread in the landing's last frames.
        if host != nil {
            isHidden = true
            Self.retired.append(self)
            // Held ⌥⌘→ retires a slide per key repeat while motion never ends: keep
            // only a few waiting, the rest leave as they used to.
            while Self.retired.count > 3 { Self.retired.removeFirst().removeFromSuperview() }
            Self.scheduleBurial()
        } else {
            removeFromSuperview()
        }
        host?.didFinishSpaceSlide(self)
    }

    /// Retired slides waiting, hidden, to leave the window: one per idle turn, each once
    /// its own window has stopped moving.
    private static var retired: [ProfileSpaceSlide] = []
    private static var burial: DispatchWorkItem?
    private static func scheduleBurial() {
        burial?.cancel()
        let work = DispatchWorkItem {
            burial = nil
            if let index = retired.lastIndex(where: { ($0.window as? VaneWindow)?.motionRemaining ?? 0 == 0 }) {
                retired.remove(at: index).removeFromSuperview()
            }
            if !retired.isEmpty { scheduleBurial() }
        }
        burial = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func releaseSidebarVisibility() {
        // Discarding an unused prepared preview must not unhide a different
        // native cover's live rows. Clear ownership before reentrant publication.
        guard ownsSidebarVisibility else { return }
        ownsSidebarVisibility = false
        Motion.spaceHandoff {
            source?.spaceGesture.profileSliding = false
            destination?.spaceGesture.profileSliding = false
        }
    }
}

extension TabStore {
    /// This window, brought to the front on the way past.
    ///
    /// What every command that *makes or shows a tab* acts through — New Tab, ⌘L, Reopen
    /// Closed Tab, switching Space — so the tab it opens is one the user can see and type
    /// into rather than one hidden behind Settings. A passive query (which page is playing,
    /// what the zoom is) still reads `Windows.current` and moves nothing. The rule is
    /// `Windows.raises`, proved offline.
    package var shown: TabStore {
        let key = NSApp.keyWindow
        guard let window,
              Windows.raises(hasKey: key != nil, targetIsKey: window.isKeyWindow,
                             keyIsAttached: key?.parent != nil || key?.sheetParent != nil,
                             targetInDock: window.isMiniaturized && NSApp.isActive)
        else { return self }
        window.makeKeyAndOrderFront(nil)
        return self
    }

    /// Hand the keyboard back to the page once a bar over it has gone — see
    /// `Windows.handsKeyboardBack` for what goes wrong without it.
    ///
    /// A turn later: SwiftUI takes the bar's field out of the view hierarchy on its next pass,
    /// and AppKit only drops the first responder then. The same turn `PaletteView.activate`
    /// already waits for, and for the same reason.
    ///
    /// "Nobody has it" is either of AppKit's two spellings — the window is its own first
    /// responder, or the first responder is a view that has already left the window — so the
    /// answer does not depend on which of the two happens first.
    package func focusPage(from previousPage: NSView? = nil, remaining: Int = 12,
                   waitingFor dismissedResponder: NSResponder? = nil) {
        DispatchQueue.main.async { [weak self, weak previousPage, weak dismissedResponder] in
            guard let self, let window, palette == nil,
                  NSApp.modalWindow == nil, window.attachedSheet == nil else { return }
            let holder = window.firstResponder
            let heldPreviousPage = previousPage.map { previous in
                (holder as? NSView).map { $0 === previous || $0.isDescendant(of: previous) } ?? false
            } ?? false
            // Another pane of the split: it stays on screen, so nothing else takes it from there.
            let heldOtherPane = (holder as? NSView).map { holder in
                self.onScreenTabs.contains { tab in
                    guard tab.id != self.current, let pane: NSView = tab.easelSession.map({
                        EaselTabPage.host($0, in: window.contentView) }) ?? tab.existingWeb else { return false }
                    return holder.isDescendant(of: pane)
                }
            } ?? false
            // Pressed into just now, it is where the user went, though it may not be current yet.
            if heldOtherPane, NSEvent.pressedMouseButtons != 0 { return }
            let nobody = holder == nil || holder === window || heldPreviousPage || heldOtherPane
                || (holder as? NSView).map { $0.window !== window } ?? false
            let page = activePageResponder
            if Windows.handsKeyboardBack(nobodyHasIt: nobody, hasPage: page != nil,
                                         libraryOpen: libraryOpen), let page,
               page.window === window, window.makeFirstResponder(page) { return }
            guard !libraryOpen,
                  nobody || dismissedResponder == nil || holder === dismissedResponder else { return }
            // Search creates its tab on the next turn, and its dismissed field can remain
            // mounted during the exit transition. Wait for that same responder to leave;
            // another control taking focus or a new overlay cancels the handoff.
            if remaining > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                    self?.focusPage(from: previousPage, remaining: remaining - 1,
                                    waitingFor: dismissedResponder ?? holder)
                }
            }
        }
    }

    /// F6 crosses the page/chrome boundary even when WebKit keeps Tab inside its document.
    package func focusNextArea() {
        guard let window, palette == nil, window.attachedSheet == nil,
              NSApp.modalWindow == nil else { return }
        let holder = window.firstResponder
        let page = activePageResponder
        let onPage = (holder as? NSView).map { responder in
            page.map { responder === $0 || responder.isDescendant(of: $0) } ?? false
        } ?? false
        if !onPage, holder != nil, holder !== window,
           let page, page.window === window {
            window.makeFirstResponder(page)
            return
        }
        // With the toolbar up the pill is already on screen; no sidebar to open for it.
        if libraryOpen || !(sidebarShown || MainToolbar.shown) {
            Motion.list {
                libraryOpen = false
                sidebarShown = true
            }
        } else {
            librarySwipeMonitor.cancelPendingActivation(toward: false)
            if mountedAddressEndpoint?.takeFocus(from: holder) == true { return }
        }
        DispatchQueue.main.async { [weak self, weak holder] in
            guard let self, let window = self.window, self.palette == nil,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  window.firstResponder === holder else { return }
            self.chromeFocusRequested = true
        }
    }

    /// A profile hop replaces the whole SwiftUI tree. Its new WebHost may mount one or two
    /// turns after the old first responder disappears, so a single `focusPage()` can run too
    /// early and leave the window holding the keyboard. Retry briefly while nobody else has
    /// taken focus; a newly opened command bar or a clicked field stops the handoff.
    func focusPageAfterHop(remaining: Int = 6) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, let window, palette == nil, !libraryOpen,
                  let page = activePageResponder else { return }
            let holder = window.firstResponder
            let nobody = holder === window || (holder as? NSView).map { $0.window !== window } ?? false
            // A cached profile can restore its previously focused favourite even when
            // reveal selected a different tab. Keep actual text fields alone, but move
            // focus from a stale page to the page this handoff selected.
            let stalePage = holder is WKWebView && holder !== page
            guard nobody || stalePage else { return }
            if page.window === window { window.makeFirstResponder(page) }
            let stillNobody = window.firstResponder === window
                || (window.firstResponder as? NSView).map { $0.window !== window } ?? false
            let stillStalePage = window.firstResponder is WKWebView && window.firstResponder !== page
            if (stillNobody || stillStalePage) && remaining > 1 {
                focusPageAfterHop(remaining: remaining - 1)
            }
        }
    }
}

/// Reopen what was open last time. Private windows are deliberately never written down.
/// One file per profile — the default profile's is still `session.json`.
@MainActor package enum Session {
    private static var restoring = false
    /// Set by any published change on a tab or window (and by window ordering, suspension).
    /// The 30 s autosave skips a session that has not changed; see `Crash.autosavePersisted`.
    /// Starts dirty, and any failed save sets it again. Over-marking only costs a write.
    static var dirty = true
    private static func file(_ profileID: UUID) -> URL {
        ProfileManager.sessionURL(for: profileID, in: Store.directory)
    }

    /// One tab as the session file remembers it. `state` is a base64 `interactionState`:
    /// the back/forward list, the current item and its scroll offset.
    package struct Entry: Codable, Equatable, Sendable {
        package var id: String?
        package var url: String
        package var title: String?
        package var state: String?
        package var kind: TabKind?
        package var home: String?
        var customName: String?
        var needsRecovery: Bool?
        /// `Parked.lastUsed`.
        var lastUsed: Date?

        private enum CodingKeys: String, CodingKey { case id, url, title, state, kind, home, customName, needsRecovery, lastUsed }

        package init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            url = (try? values.decode(String.self, forKey: .url)) ?? ""
            id = try? values.decode(String.self, forKey: .id)
            title = try? values.decode(String.self, forKey: .title)
            state = try? values.decode(String.self, forKey: .state)
            kind = try? values.decode(TabKind.self, forKey: .kind)
            customName = try? values.decode(String.self, forKey: .customName)
            home = try? values.decode(String.self, forKey: .home)
            needsRecovery = try? values.decode(Bool.self, forKey: .needsRecovery)
            lastUsed = try? values.decode(Date.self, forKey: .lastUsed)
        }

        package init(id: String? = nil, url: String, title: String? = nil, state: String? = nil,
             kind: TabKind? = nil, home: String? = nil, customName: String? = nil, needsRecovery: Bool? = nil,
             lastUsed: Date? = nil) {
            self.id = id
            self.url = url
            self.title = title
            self.state = state
            self.kind = kind
            self.home = home
            self.customName = customName
            self.needsRecovery = needsRecovery
            self.lastUsed = lastUsed
        }
    }

    package struct Disk: Codable, Sendable {
        package var version: Int
        package var windows: [[Entry]]
        /// Each window's split views, as the urls of their panes. Optional, so a v2 file —
        /// written before splits existed — still decodes into a session with none.
        package var splits: [[Split.Saved]]?
        /// Which Space each window was showing, aligned index-for-index with `windows`.
        /// Optional so a session written before this existed still decodes, and `""` for a
        /// window that was in none, including a profile whose last Space was deleted.
        package var spaces: [String]?
        /// Selected tab identity per window. Optional so every v1-v3 file still decodes.
        package var selected: [String?]?
        /// Each window's `frameDescriptor`; nil for one in full screen. Optional, like the rest.
        var frames: [String?]? = nil
    }

    /// One validated generation supplies every restoration field. Keep the file choice
    /// with its metadata so a recovery fallback never needs a second primary-file read.
    package struct RestorationSnapshot: Sendable {
        package let windows: [[Entry]]
        package let splits: [[Split.Saved]]
        package let spaces: [UUID?]
        let selected: [UUID?]
        let frames: [String?]
        let hasIdentityFormat: Bool

        var urls: [URL] {
            var seen = Set<String>()
            return windows.flatMap { $0 }.compactMap { URL(string: $0.url) }
                .filter { seen.insert($0.absoluteString).inserted }
        }
    }

    package static func load(_ file: URL, read: (URL) -> Data? = { try? Data(contentsOf: $0) })
        -> (snapshot: RestorationSnapshot, recoveringFile: Bool)? {
        for (index, candidate) in [file, file.appendingPathExtension("previous")].enumerated() {
            if let data = read(candidate), let snapshot = restorationSnapshot(data) {
                return (snapshot, index != 0)
            }
        }
        return nil
    }

    /// Recover damaged optional identity metadata one row at a time. Healthy rows keep
    /// their state and identity; duplicate identifiers keep their first unambiguous use.
    package static func normalizedEntries(_ entries: [Entry]) -> [Entry] {
        var seen = Set<UUID>()
        return entries.map { entry in
            var result = entry
            if let id = entry.id.flatMap(UUID.init(uuidString:)), seen.insert(id).inserted {
                result.id = id.uuidString
            } else {
                var replacement = UUID()
                while !seen.insert(replacement).inserted { replacement = UUID() }
                result.id = replacement.uuidString
            }
            if result.kind == nil { result.kind = .today }
            return result
        }
    }

    /// v3 adds the splits and the per-window Space. v2 is a dictionary so it is
    /// self-describing; v1 was a bare `[[String]]` of urls and is still read, because a
    /// session written by the previous build has to come back — just without the extra
    /// fidelity.
    /// ponytail: no writer for v1 or v2. Downgrading loses the session once, and a browser
    /// that can be downgraded mid-session is not a thing anyone does twice.
    package nonisolated static func encode(_ windows: [[Entry]], splits: [[Split.Saved]] = [],
                       spaces: [String] = [], selected: [String?] = [], frames: [String?] = []) -> Data? {
        try? JSONEncoder().encode(Disk(version: 4, windows: windows,
                                       splits: splits.contains { !$0.isEmpty } ? splits : nil,
                                       spaces: spaces.isEmpty ? nil : spaces,
                                       selected: selected.isEmpty ? nil : selected,
                                       frames: frames.contains { $0 != nil } ? frames : nil))
    }

    package static func decode(_ data: Data) -> [[Entry]] { disk(data).windows }

    /// Keep optional row-metadata tolerance, but never mistake corruption or a future
    /// schema for a successfully saved empty session.
    nonisolated static func readable(_ data: Data) -> Bool { restorationSnapshot(data) != nil }

    private nonisolated static func restorationSnapshot(_ data: Data) -> RestorationSnapshot? {
        if let saved = try? JSONDecoder().decode(Disk.self, from: data) {
            guard (2...4).contains(saved.version),
                  saved.windows.flatMap({ $0 }).allSatisfy({ TabAddress.restorable(URL(string: $0.url)) })
            else { return nil }
            return RestorationSnapshot(windows: saved.windows, splits: saved.splits ?? [],
                spaces: saved.windows.indices.map { index in
                    saved.spaces.flatMap { $0.indices.contains(index) ? UUID(uuidString: $0[index]) : nil }
                }, selected: saved.windows.indices.map { index in
                    saved.selected.flatMap { $0.indices.contains(index) ? $0[index].flatMap(UUID.init(uuidString:)) : nil }
                }, frames: saved.windows.indices.map { index in
                    saved.frames.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                }, hasIdentityFormat: saved.version == 4)
        }
        guard let legacy = try? JSONDecoder().decode([[String]].self, from: data),
              legacy.flatMap({ $0 }).allSatisfy({ TabAddress.restorable(URL(string: $0)) }) else { return nil }
        return RestorationSnapshot(windows: legacy.map { $0.map { Entry(url: $0) } }, splits: [],
                                   spaces: legacy.map { _ in nil }, selected: legacy.map { _ in nil },
                                   frames: legacy.map { _ in nil },
                                   hasIdentityFormat: false)
    }

    /// Each window's splits, in the same order as `decode`'s windows. Empty for a file that
    /// predates them.
    static func decodeSplits(_ data: Data) -> [[Split.Saved]] { disk(data).splits ?? [] }

    /// The Space each of `decode`'s windows was in, padded to the same length so the two
    /// lists can be zipped whatever wrote the file.
    package static func decodeSpaces(_ data: Data) -> [UUID?] {
        let d = disk(data)
        let ids = d.spaces ?? []
        return d.windows.indices.map { i in
            ids.indices.contains(i) ? UUID(uuidString: ids[i]) : nil
        }
    }

    /// The selected tab in each window, padded to the windows list like `decodeSpaces`.
    package static func decodeSelected(_ data: Data) -> [UUID?] {
        let d = disk(data)
        let ids = d.selected ?? []
        return d.windows.indices.map { i in
            ids.indices.contains(i) ? ids[i].flatMap(UUID.init(uuidString:)) : nil
        }
    }

    private static func disk(_ data: Data)
        -> (windows: [[Entry]], splits: [[Split.Saved]]?, spaces: [String]?, selected: [String?]?) {
        if let disk = try? JSONDecoder().decode(Disk.self, from: data) {
            return (disk.windows, disk.splits, disk.spaces, disk.selected)
        }
        let legacy = (try? JSONSerialization.jsonObject(with: data)) as? [[String]] ?? []
        return (legacy.map { $0.map { Entry(url: $0) } }, nil, nil, nil)
    }

    /// Every page the session file holds for a profile, in window order and deduped. What
    /// the one-off migration folds into the profile's first Space: before the Space existed
    /// these tabs were the whole of "the window's tabs", written nowhere else.
    static func urls(for profileID: UUID, in dir: URL = Store.directory) -> [URL] {
        load(ProfileManager.sessionURL(for: profileID, in: dir))?.snapshot.urls ?? []
    }

    /// url → what we knew about it, for `TabStore.init`. Entries with neither a title nor a
    /// state — i.e. every entry from a v1 file — are left out, so those tabs load eagerly
    /// exactly as they do today.
    /// ponytail: keyed by url, so the same page open in two tabs of one window comes back
    /// twice on the same scroll position. Nobody has ever noticed.
    package static func parked(_ entries: [Entry]) -> [String: Parked] {
        var out: [String: Parked] = [:]
        for e in entries where e.title != nil || e.state != nil || e.needsRecovery == true {
            out[e.url] = Parked(title: e.title ?? "",
                                state: e.state.flatMap { Data(base64Encoded: $0) }, needsRecovery: e.needsRecovery == true)
        }
        return out
    }

    /// Remove a moved Space's old window row even if its source profile has no open store.
    /// `save()` only rewrites profiles with live stores, so it cannot clear a closed
    /// profile's prior crash snapshot. Keep every other window and its aligned metadata.
    @discardableResult
    package static func forget(space id: UUID, in profileID: UUID) -> Bool {
        let destination = file(profileID)
        return SessionPersistence.shared.sync(file: destination, requiresPendingWrite: true) { forgetFile(space: id, file: destination) }
    }

    @discardableResult
    package static func forgetAsync(space id: UUID, in profileID: UUID) async -> Bool {
        let destination = file(profileID)
        return await SessionPersistence.shared.perform(file: destination, requiresPendingWrite: true) { forgetFile(space: id, file: destination) }
    }

    /// A Space edited while its profile has no window: the row its last window left would
    /// bring the old tabs back at the next launch. A profile with a window is saved anew.
    package static func forgetIfClosed(space id: UUID, in profileID: UUID) async {
        guard !TabStore.all.contains(where: { !$0.isPrivate && !$0.isLittle && $0.profileID == profileID }) else { return }
        await forgetAsync(space: id, in: profileID)
    }

    package struct StagedForget: Sendable {
        fileprivate let file: URL
        fileprivate let before: RecoverySnapshots.Generations
        fileprivate let after: RecoverySnapshots.Generations
        fileprivate let ownership: SessionPersistence.Ownership
    }
    static func stageForget(space id: UUID, in profileID: UUID) async -> (succeeded: Bool, change: StagedForget?) {
        await stageForget(spaces: [id], in: profileID)
    }
    package static func stageForget(spaces: Set<UUID>, in profileID: UUID) async -> (succeeded: Bool, change: StagedForget?) {
        let destination = file(profileID)
        let edit = await SessionPersistence.shared.mutate(file: destination, requiresPendingWrite: true, ownsResult: { $0.1 != nil && $0.2 != nil }) {
            () -> (Bool, RecoverySnapshots.Generations?, RecoverySnapshots.Generations?) in
            guard let before = try? RecoverySnapshots.Generations.capture(destination) else { return (false, nil, nil) }
            let succeeded = forgetFile(spaces: spaces, file: destination)
            return (succeeded, before, try? RecoverySnapshots.Generations.capture(destination))
        }
        guard let edit else { return (false, nil) }
        guard let before = edit.value.1, let after = edit.value.2 else { return (false, nil) }
        return (edit.value.0, StagedForget(file: destination, before: before, after: after,
            ownership: edit.ownership))
    }
    package static func repair(_ change: StagedForget) async -> Bool {
        await SessionPersistence.shared.repair(change.ownership) { ownsFile in
            guard ownsFile else { return (true, .unchanged) }
            guard let current = try? RecoverySnapshots.Generations.capture(change.file) else { return (false, .failed) }
            guard current == change.after else { return (true, .unchanged) }
            let restored = change.before.restore(change.file)
            return (restored, restored ? .rolledBack : .failed)
        } ?? true
    }

    private nonisolated static func forgetFile(space id: UUID, file: URL) -> Bool {
        forgetFile(spaces: [id], file: file)
    }
    private nonisolated static func forgetFile(spaces removed: Set<UUID>, file: URL) -> Bool {
        let removedIDs = Set(removed.map(\.uuidString))
        // A stale fallback is safe to preview/restore, but cannot authorize deleting or
        // moving a Space out of an unreadable current session.
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return true }
        catch { return false }
        guard readable(data), var snapshot = try? JSONDecoder().decode(Disk.self, from: data) else { return false }
        guard let spaces = snapshot.spaces else { return snapshot.windows.isEmpty }
        guard spaces.count >= snapshot.windows.count else { return false }
        let kept = snapshot.windows.indices.filter {
            !spaces.indices.contains($0) || !removedIDs.contains(spaces[$0])
        }
        guard kept.count != snapshot.windows.count else { return true }
        snapshot.windows = kept.map { snapshot.windows[$0] }
        snapshot.splits = snapshot.splits.map { list in kept.map { list.indices.contains($0) ? list[$0] : [] } }
        snapshot.spaces = kept.map { spaces.indices.contains($0) ? spaces[$0] : "" }
        snapshot.selected = snapshot.selected.map { list in kept.map { list.indices.contains($0) ? list[$0] : nil } }
        snapshot.frames = snapshot.frames.map { list in kept.map { list.indices.contains($0) ? list[$0] : nil } }
        guard let updated = try? JSONEncoder().encode(snapshot) else { return false }
        return RecoverySnapshots.write(updated, to: file, valid: readable)
    }

    /// Profiles whose last window was closed while another profile's stayed open. Their rows
    /// stay on disk, for switching back to them, but a launch leaves them closed.
    package static var closedProfiles: Set<UUID> {
        get { Set((UserDefaults.vane.stringArray(forKey: "closedProfiles") ?? []).compactMap(UUID.init(uuidString:))) }
        set {
            guard newValue != closedProfiles else { return }
            UserDefaults.vane.set(newValue.isEmpty ? nil : newValue.map(\.uuidString), forKey: "closedProfiles")
        }
    }

    /// The window is already out of `TabStore.all`.
    static func closed(profile id: UUID) {
        let open = TabStore.all.filter { !$0.isPrivate && !$0.isLittle && !$0.isParked }
        // ⌥-click on a close button, with one of the others waiting for its page to answer.
        guard !open.contains(where: { $0.everyTab.contains { $0.leaveCheck != nil } }) else { return }
        // The last window of all is where the next launch starts, not one put away.
        if !open.isEmpty, !open.contains(where: { $0.profileID == id }) { closedProfiles.insert(id) }
    }

    /// Every profile's open windows, each into its own file. A profile whose windows are all
    /// closed keeps the session it already had — only profiles with a live window are
    /// rewritten, so quitting from profile B does not erase profile A's session.
    @discardableResult
    package static func save() -> Bool { captureSave(background: false) }

    @discardableResult
    package static func enqueueSave() -> Bool { captureSave(background: true) }

    /// Async backup and quit boundary. Every job already admitted is durable, or a
    /// failure is returned so the dirty marker / existing originals remain intact.
    package static func flushPersistence() async -> Bool {
        let boosts = await SiteBoosts.flushPersistence()
        let session = await SessionPersistence.shared.flush()
        return boosts && session
    }

    private static func captureSave(background: Bool) -> Bool {
        guard !restoring else { return false }
        let ownsSnapshots = Tab.captureSnapshots == nil
        if ownsSnapshots { Tab.captureSnapshots = [:] }
        defer { if ownsSnapshots { Tab.captureSnapshots = nil } }
        var succeeded = true
        // A row's interactionState travels raw; base64 is applied with the JSON off main.
        var byProfile: [UUID: [(entries: [(entry: Entry, state: Data?)], splits: [Split.Saved], space: String,
                                       selected: String?, frame: String?)]] = [:]
        // Restore opens each window in sequence. Save back-to-front so the window the
        // user was working in comes forward last, regardless of its creation order.
        let frontToBack = NSApp.orderedWindows
        let orderedStores = TabStore.all.enumerated().sorted { left, right in
            let a = left.element.window.flatMap { window in frontToBack.firstIndex { $0 === window } }
                ?? Int.max
            let b = right.element.window.flatMap { window in frontToBack.firstIndex { $0 === window } }
                ?? Int.max
            return a == b ? left.offset < right.offset : a > b
        }.map(\.element)
        // Nothing private is written down, and neither is a Little Arc: it is a link
        // someone followed once, not a window to come back up in.
        for store in orderedStores where !store.isPrivate && !store.isLittle {
            // A deleted profile's store can still be on its way out. Its retired
            // destinations intentionally reject writes and it is no longer a session owner.
            guard !SessionPersistence.shared.isRetired(file(store.profileID)) else { continue }
            if !store.saveCurrentSpace() { succeeded = false }
            store.saveStashesInUse()
            // A store parked behind another profile in the same window has just had its Space
            // written, which is where its tabs actually live — but it is not a window of its
            // own, and writing it down as one would bring a second window up for that profile
            // on the next launch, beside the window it is really a part of. See `Windows.hop`.
            //
            // Listed with no window rather than left out, though: a profile left out keeps the
            // session it already had, and what it *had* is this — so the row written back when
            // it was last a window of its own would come back holding pages its Space has
            // since moved on from. A profile with no windows left restores nothing and opens
            // in its Space, which is exactly where the hop left it. A profile that also has a
            // real window elsewhere is unaffected: the empty row is filtered out below.
            guard !store.isParked else {
                byProfile[store.profileID, default: []]
                    .append((entries: [], splits: [], space: "", selected: nil, frame: nil))
                continue
            }
            let entries = store.tabs.compactMap { tab -> (entry: Entry, state: Data?)? in
                // currentURL, not web.url: a suspended tab has no live page and would
                // otherwise drop out of its own session.
                // A pin or favourite on a page that can't come back (a local file, an
                // extension's page) comes back at its home: the row itself must not go. Nor can
                // such a page be the home: a backup refuses it, and the next launch can't open it.
                let pages: [URL?] = [tab.currentURL, tab.stays ? tab.homeURL : nil]
                guard let u = pages.lazy.compactMap({ $0 }).first(where: { TabAddress.restorable($0) }) else { return nil }
                let snap = u == tab.currentURL ? tab.snapshot
                    : Parked(title: TabStore.homeTitle(known: tab.history.title(for: u), url: u))
                return (Entry(id: tab.id.uuidString, url: u.absoluteString, title: snap.title,
                              kind: tab.kind, home: TabStore.pinURL(tab.homeURL), customName: tab.workspaceName,
                              needsRecovery: tab.needsRecovery ? true : nil, lastUsed: tab.lastUsed), snap.state)
            }
            byProfile[store.profileID, default: []]
                .append((entries, store.savedSplits, store.currentSpaceID?.uuidString ?? "",
                         store.current?.uuidString,
                         store.window.flatMap { $0.styleMask.contains(.fullScreen) ? nil : $0.frameDescriptor }))
        }
        closedProfiles.subtract(orderedStores.filter { !$0.isPrivate && !$0.isLittle && !$0.isParked }.map(\.profileID))
        for (profileID, windows) in byProfile {
            // Windows are dropped as whole rows, so a window's splits and its Space never
            // end up filed under the next window's tabs.
            let kept = windows.filter { !$0.entries.isEmpty }
            let destination = file(profileID)
            let rows = kept.map(\.entries), splits = kept.map(\.splits)
            let spaces = kept.map(\.space), selected = kept.map(\.selected)
            let frames = kept.map(\.frame)
            let write: @Sendable () -> Bool = {
                let entries = rows.map { window in window.map { row in
                    var entry = row.entry
                    entry.state = row.state?.base64EncodedString()
                    return entry
                } }
                guard let data = encode(entries, splits: splits, spaces: spaces, selected: selected, frames: frames),
                      RecoverySnapshots.write(data, to: destination, valid: readable) else { return false }
                written.insert(destination)
                return true
            }
            if background {
                if !SessionPersistence.shared.enqueue(file: destination, write) { succeeded = false }
            }
            else if !SessionPersistence.shared.sync(file: destination, write) { succeeded = false }
        }
        return succeeded
    }

    /// The session files this run has written. On the persistence lane only.
    nonisolated(unsafe) private static var written = Set<URL>()

    /// Returns false when there was nothing to restore, so the caller opens a fresh window.
    @discardableResult
    package static func restore(profile: Profile? = nil) -> Bool {
        guard let profile else {
            let manager = ProfileManager.shared
            // Open the active profile last, so its last-used window finishes in front.
            let profiles = manager.profiles.filter { $0.id != manager.active.id } + [manager.active]
            var restored = false
            let closed = closedProfiles
            for profile in profiles where !closed.contains(profile.id) { if restore(profile: profile) { restored = true } }
            return restored || closed.contains(manager.active.id) && restore(profile: manager.active)
        }
        let source = file(profile.id)
        // The run that crashed left this file: its pages open fresh. One this run has written since
        // (its window was closed, and is opened again) is as good as after a quit.
        let crashed = Crash.didCrashLastLaunch && !SessionPersistence.shared.sync { written.contains(source) }
        guard let loaded = load(source) else { return false }
        let snapshot = loaded.snapshot
        let recoveringFile = loaded.recoveringFile || crashed
        let wasRestoring = restoring
        restoring = true
        defer { restoring = wasRestoring }
        let saved = snapshot.splits
        // Each window comes back into the Space it was in. A session row for a deleted or
        // moved Space is skipped: its pages must not reappear in the source profile.
        // Sessions predating per-window Spaces still use the profile's last-used Space.
        // The one place session urls may be migrated into a Space: this is the session being
        // restored, so folding a pre-Spaces file's tabs in is right. `Spaces.resolve` — every
        // other way a window opens — passes none, or "Start Fresh" would put back exactly the
        // pages it was told not to.
        let spaces = ProfileManager.shared.ensureSpaces(
            for: profile, sessionTabs: snapshot.urls)
        let inSpace = snapshot.spaces
        let selected = snapshot.selected
        let hasIdentityFormat = snapshot.hasIdentityFormat
        let knownSpaces = Set(spaces.map(\.id))
        let windows = snapshot.windows.enumerated().filter {
            !$0.element.isEmpty && (inSpace[$0.offset].map { knownSpaces.contains($0) } ?? true)
        }
        guard !windows.isEmpty else { return false }
        for (i, entries) in windows {
            let entries = entries.map { entry in
                var entry = entry
                if recoveringFile { entry.needsRecovery = true }
                return entry
            }
            let identified = hasIdentityFormat || entries.allSatisfy { $0.id.flatMap(UUID.init(uuidString:)) != nil
                                                  && $0.kind != nil }
            let store = Windows.open(urls: identified ? [] : entries.compactMap { URL(string: $0.url) },
                                     profile: profile, space: spaces.first { $0.id == inSpace[i] },
                                     parked: identified ? [:] : parked(entries),
                                     session: identified ? normalizedEntries(entries) : nil,
                                     selected: selected.indices.contains(i) ? selected[i] : nil,
                                     frame: snapshot.frames.indices.contains(i) ? snapshot.frames[i] : nil,
                                     restoringLegacySession: !identified, recoveringSession: recoveringFile)
            // After the window exists, because a split is named by its panes' urls and the
            // tabs that carry them are made by `TabStore.init`.
            store.applySplits(saved.indices.contains(i) ? saved[i] : [])
        }
        // What went past its day while this was closed goes now, not up to a minute into use.
        restoring = wasRestoring
        Archive.sweep()
        return !TabStore.all.isEmpty
    }
}

/// ⌘⇧T. Keep the last 32 closed pages in memory, without retaining their tabs,
/// web views, website data stores or password UI. Nothing in this stack is persisted.
@MainActor package enum ClosedTabs {
    package struct Entry {
        package let url: URL
        package let profileID: UUID
        package let snapshot: Parked
        /// `chrome.sessions`' sessionId, and when it closed.
        package var id = 0
        package var closed = Date.now

        /// Reopen as a new Today row in the current context, just like opening its URL.
        /// Session state stays inside its originating profile; a different profile or a
        /// private window gets a fresh URL load using that destination's website data.
        @MainActor @discardableResult
        package func reopen(in store: TabStore) -> Tab? {
            guard !AppLifecycle.shared.persistenceExitInProgress else { return nil }
            // Private windows and Little Vane can't hold one; VanePages.open picks a window that can.
            if let page = VanePage(url) { return VanePages.open(page, profileID: profileID, from: store) }
            let destination = store.isLittle ? LittleArc.open(nil, isPrivate: store.isPrivate, profileID: store.profileID) : store
            let tab = destination.newBlankTab(focus: false)
            let parked = !destination.isPrivate && destination.profileID == profileID ? snapshot : Parked()
            tab.park(url: url, parked)
            destination.palette = nil
            destination.current = tab.id   // selection resumes the parked history, with URL fallback
            destination.focusPage()        // the bar had the keyboard
            return tab
        }
    }

    /// Posted when the stack changes; `chrome.sessions.onChanged` listens.
    package static let changed = Notification.Name("vane.closedTabsChanged")
    package private(set) static var stack: [Entry] = [] {
        didSet { NotificationCenter.default.post(name: changed, object: nil) }
    }
    private static var lastID = 0
    static func push(_ tab: Tab) {
        guard !tab.isPrivate, let url = tab.currentURL, TabAddress.restorable(url) else { return }
        var snapshot = tab.snapshot
        // Reopening is an explicit request to load the URL. Do not replay state that
        // crash recovery deliberately withheld, or carry its resume blocker into a new row.
        if snapshot.needsRecovery { snapshot.state = nil; snapshot.needsRecovery = false }
        lastID += 1
        stack = (stack + [Entry(url: url, profileID: tab.profileID, snapshot: snapshot, id: lastID)]).suffix(32)
    }
    /// The last page closed in `profileID`'s windows, or in any when nil: a page closed in
    /// Work does not come back in Personal.
    package static func pop(profileID: UUID? = nil) -> Entry? {
        guard let profileID else { return stack.popLast() }
        return stack.lastIndex { $0.profileID == profileID }.map { stack.remove(at: $0) }
    }
    package static func take(_ id: Int) -> Entry? { stack.firstIndex { $0.id == id }.map { stack.remove(at: $0) } }
    /// Those closed since `since`, or all of them.
    package static func forget(profileID: UUID, since: Date = .distantPast) {
        stack.removeAll { $0.profileID == profileID && $0.closed >= since }
    }
    /// Those on one of `pages`, addresses as the history keeps them.
    static func forget(profileID: UUID, pages: Set<String>) {
        let left = stack.filter { $0.profileID != profileID || !pages.contains(($0.url.withoutSignIn ?? $0.url).absoluteString) }
        if left.count < stack.count { stack = left }
    }
}
