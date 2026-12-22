import AppKit
import os
import ScreenCaptureKit
import WebKit
import vane

/// The picture of one window of Vane's own, cropped to the shared page: ScreenCaptureKit
/// through `SCShareableContent.currentProcess`, which needs no Screen Recording permission.
/// The window server composites it, so a heavy page costs the page nothing, unlike a
/// snapshot, which draws it again.
///
/// Only frames known to be the page and nothing else come out: see `take`.
@MainActor final class TabShareCapture {
    /// What a frame is of. `rect` is in the window, in points from its top left.
    struct Target: Equatable {
        var window: CGWindowID
        var rect: CGRect
        var width: Int, height: Int
        var fps: Int
        var cursor: Bool

        /// The same picture of the same place, whatever its rate and pointer.
        func shows(_ other: Target) -> Bool {
            window == other.window && rect == other.rect && width == other.width && height == other.height
        }
    }

    struct Frame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        /// When the window server showed it, in host seconds.
        let shown: Double
        var target: Target
    }

    private(set) var stream: SCStream?
    private var sink: Sink?
    /// The target the stream has, and since when: a frame shown before that may be of the last
    /// one's window or crop, so of something else altogether.
    private(set) var applied: (target: Target, since: Double)?
    private var wanted: Target?
    private var working = false
    /// Goes up with each `stop`: work that waited across one is of a stream that has gone.
    private var run = 0
    private let onFrame: @MainActor (Frame) -> Void
    private let onGap: @MainActor () -> Void
    private let onEnd: @MainActor (_ byUser: Bool) -> Void

    /// `onGap`: the page may have changed with no frame to show for it — one was dropped, or the
    /// stream was being changed — and a page that is still from then on sends no other.
    init(onFrame: @escaping @MainActor (Frame) -> Void, onGap: @escaping @MainActor () -> Void = {},
         onEnd: @escaping @MainActor (Bool) -> Void) {
        self.onFrame = onFrame; self.onGap = onGap; self.onEnd = onEnd
    }

    func show(_ target: Target) {
        guard target != wanted else { return }
        wanted = target
        guard !working else { return }
        working = true
        let run = run
        Task {
            while run == self.run, let next = wanted, next != applied?.target {
                do { try await apply(next, run) } catch {
                    if run == self.run { end(error) }
                    return
                }
            }
            if run == self.run { working = false }
        }
    }

    private func apply(_ next: Target, _ run: Int) async throws {
        let last = applied
        // A new rate or pointer leaves the frames what they were: those of a page that moves on
        // meanwhile still count.
        if last?.target.shows(next) != true { applied = nil }
        // A new stream's first frame is the page as it is: only a change to one can miss some.
        if stream != nil { onGap() }
        var filter: SCContentFilter?
        if next.window != last?.target.window || stream == nil {
            let content = try await SCShareableContent.currentProcess
            guard run == self.run else { return }
            guard let window = content.windows.first(where: { $0.windowID == next.window }) else { throw CocoaError(.fileNoSuchFile) }
            filter = SCContentFilter(desktopIndependentWindow: window)
        }
        let config = Self.configuration(next)
        if let stream {
            if let filter {
                try await stream.updateContentFilter(filter)
                guard run == self.run else { return }
            }
            try await stream.updateConfiguration(config)
            guard run == self.run else { return }
        } else if let filter {
            let sink = Sink(self)
            let stream = SCStream(filter: filter, configuration: config, delegate: sink)
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "com.vane.tabshare.capture", qos: .userInteractive))
            // Its first frame can come before this returns, and of a still page is the only one.
            applied = (next, 0)
            self.stream = stream; self.sink = sink
            try await stream.startCapture()
            // Stopped before it had started, which the stop itself may have come too early for.
            if run != self.run { try? await stream.stopCapture() }
            return
        }
        applied = (next, applied?.since ?? CACurrentMediaTime())
        onGap()
    }

    /// The window server has gone silent, with not even word that nothing changed: a display
    /// unplugged, a sleep, a service that died without saying so. Its first word may take longer.
    var stalled: Bool {
        guard let heard = sink?.heard else { return false }
        return CACurrentMediaTime() - heard.last > (heard.any ? 2 : 10)
    }

    /// The window has looked the same for a second.
    var still: Bool { sink.map { CACurrentMediaTime() - $0.heard.changed > 1 } ?? false }

    private static func configuration(_ target: Target) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = target.width; config.height = target.height
        config.sourceRect = target.rect
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(target.fps))
        config.queueDepth = 8
        config.showsCursor = target.cursor
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.includeChildWindows = false
        return config
    }

    func stop() {
        run += 1; working = false
        wanted = nil; applied = nil
        sink?.owner = nil
        stream?.stopCapture { _ in }
        stream = nil; sink = nil
    }

    #if DEBUG
    /// Why the window server last refused or stopped, and every frame it sent, whatever it was of.
    private(set) var trouble = "none", delivered = 0
    /// Tests: the window server goes silent without a word.
    func silenceForTesting() {
        guard let stream, let sink else { return }
        try? stream.removeStreamOutput(sink, type: .screen)
    }
    #endif

    private func end(_ error: any Error) {
        #if DEBUG
        trouble = "\(error)"
        #endif
        stop()
        onEnd((error as? SCStreamError)?.code == .userStopped)
    }

    private func arrived(_ buffer: CVPixelBuffer, shown: Double) {
        #if DEBUG
        delivered += 1
        #endif
        guard let applied, shown > applied.since,
              CVPixelBufferGetWidth(buffer) == applied.target.width, CVPixelBufferGetHeight(buffer) == applied.target.height else { onGap(); return }
        onFrame(Frame(buffer: buffer, shown: shown, target: applied.target))
    }

    private final class Sink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        /// Read and written on the main thread only.
        weak var owner: TabShareCapture?
        /// When it last heard from the window server at all, and of a change. Kept here, as it
        /// comes: a main thread held up has not heard yet, but the window server spoke.
        private let times: OSAllocatedUnfairLock<(last: Double, changed: Double, any: Bool)>
        var heard: (last: Double, changed: Double, any: Bool) { times.withLock { $0 } }
        init(_ owner: TabShareCapture) {
            self.owner = owner
            let now = CACurrentMediaTime()
            times = OSAllocatedUnfairLock(initialState: (now, now, false))
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first ?? [:]
            let status = (info[.status] as? Int).flatMap(SCFrameStatus.init), now = CACurrentMediaTime()
            // `started` marks the first frame after a start: a picture too, when it has one.
            let changed = (status == .complete || status == .started) && sample.imageBuffer != nil
            times.withLock { $0 = (now, changed ? now : $0.changed, true) }
            guard changed, let buffer = sample.imageBuffer else { return }
            let shown = (info[.displayTime] as? UInt64).map { CMClockMakeHostTimeFromSystemUnits($0).seconds } ?? sample.presentationTimeStamp.seconds
            struct Held: @unchecked Sendable { let buffer: CVPixelBuffer }
            let held = Held(buffer: buffer)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.arrived(held.buffer, shown: shown) } }
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.end(error) } }
        }
    }
}

// MARK: - Where the page is, and what lies over it

/// Where the shared page is in its window, when a capture of that part of the window would
/// show the page and nothing else.
@MainActor enum SharedPageView {
    /// The page's rectangle in its window, in points from the top left; nil while the page is
    /// moving, fading, cut off by its card, or under anything Vane draws over a page — the
    /// find bar, a password list, the sidebar peeking in, the command bar. The shared picture
    /// is the page's own, as Chrome's is, so those frames are taken from the page instead.
    ///
    /// Vane puts a few things in the web view itself (the swipe's arrow, the easel's capture
    /// overlay, a window's last frame as it comes back from the Dock): the same goes for those,
    /// on a stage too. WebKit's own subviews are the page.
    static func rect(of page: WKWebView) -> CGRect? {
        guard let window = page.window, let layer = page.layer else { return nil }
        for view in page.subviews where isVanes(view) {
            if let overlay = view.layer, draws(overlay, over: layer.bounds, in: layer) { return nil }
        }
        let height = window.frame.height
        func inWindow(_ rect: NSRect) -> CGRect { CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height) }
        let rect = page.convert(page.bounds, to: nil)
        guard rect.width >= 2, rect.height >= 2 else { return nil }
        if window is ShareStage { return inWindow(rect) }
        var root = layer, onScreen = layer.presentation() ?? layer
        // Up from the page to the window's root layer: at each step, the clip, the fade and
        // whatever is in front.
        while let parent = root.superlayer {
            guard !root.isHidden, onScreen.opacity > 0.99 else { return nil }
            let above = parent.presentation() ?? parent
            let area = layer.convert(layer.bounds, to: parent)
            if parent.masksToBounds, !parent.bounds.insetBy(dx: -0.5, dy: -0.5).contains(area) { return nil }
            var passed = false
            for sibling in parent.sublayers ?? [] {
                if sibling === root { passed = true; continue }
                guard passed && sibling.zPosition >= root.zPosition || sibling.zPosition > root.zPosition else { continue }
                if draws(sibling, over: area, in: parent) { return nil }
            }
            root = parent; onScreen = above
        }
        // Mid-animation, what is on screen is not what the views say.
        let shown = (layer.presentation() ?? layer).convert(layer.bounds, to: onScreen)
        let model = layer.convert(layer.bounds, to: root)
        guard abs(shown.minX - model.minX) < 0.5, abs(shown.minY - model.minY) < 0.5,
              abs(shown.width - model.width) < 0.5, abs(shown.height - model.height) < 0.5 else { return nil }
        return inWindow(rect)
    }

    /// A view of a class of Vane's, not WebKit's or AppKit's: by the binary it is from. (One KVO
    /// made while it is observed is from none: its superclass says.)
    private static func isVanes(_ view: NSView) -> Bool {
        let key = ObjectIdentifier(type(of: view))
        if let known = vanes[key] { return known }
        var type: AnyClass? = type(of: view)
        while let made = type, class_getImageName(made) == nil { type = class_getSuperclass(made) }
        let ours = class_getImageName(type).map { String(cString: $0) } == class_getImageName(TabShareCapture.self).map { String(cString: $0) }
        vanes[key] = ours
        return ours
    }
    private static var vanes: [ObjectIdentifier: Bool] = [:]

    /// Whether `layer` or anything in it puts a pixel over `area` (in `space`'s coordinates).
    private static func draws(_ layer: CALayer, over area: CGRect, in space: CALayer) -> Bool {
        guard !layer.isHidden, max(layer.opacity, layer.presentation()?.opacity ?? 0) > 0.01 else { return false }
        let frame = layer.convert(layer.bounds, to: space)
        let meets = frame.intersects(area)
        if meets, inks(layer) || edges(layer, over: area, in: space) {
            #if DEBUG
            covering = "\(type(of: layer)) \(frame) \(layer.delegate.map { "\(type(of: $0))" } ?? "")"
            #endif
            return true
        }
        if layer.masksToBounds, !meets { return false }
        return layer.sublayers?.contains { draws($0, over: area, in: space) } == true
    }

    /// A border covers only its own edge: the card's hairline runs outside the shared page.
    private static func edges(_ layer: CALayer, over area: CGRect, in space: CALayer) -> Bool {
        layer.borderWidth > 0 && (layer.borderColor?.alpha ?? 0) > 0
            && !layer.convert(layer.bounds.insetBy(dx: layer.borderWidth, dy: layer.borderWidth), to: space).contains(area)
    }

    #if DEBUG
    /// What last lay over a page.
    static var covering = ""
    #endif

    /// Whether a layer has anything of its own to show. A kind of layer this does not know
    /// (a blur, glass, a portal, a video) is taken to.
    private static func inks(_ layer: CALayer) -> Bool {
        if layer.contents != nil || layer.shadowOpacity > 0
            || (layer.backgroundColor?.alpha ?? 0) > 0 || layer.backgroundFilters?.isEmpty == false { return true }
        if let shape = layer as? CAShapeLayer {
            return shape.path != nil && ((shape.fillColor?.alpha ?? 0) > 0 || (shape.strokeColor?.alpha ?? 0) > 0)
        }
        return plain[ObjectIdentifier(type(of: layer))] ?? {
            // CALayer itself, and the subclasses views are backed by, only hold others.
            let name = NSStringFromClass(type(of: layer))
            let holds = type(of: layer) == CALayer.self || layer is CATransformLayer || name.contains("BackingLayer") || name.contains("ViewLayer")
            plain[ObjectIdentifier(type(of: layer))] = !holds
            return !holds
        }()
    }
    private static var plain: [ObjectIdentifier: Bool] = [:]
}

// MARK: - The pump

/// The window server composites a window beyond the displays, or one behind others, only when
/// something on a display changes; with nothing moving, a stage's capture gets no frames at
/// all (measured). A window of one point, one hundredth opaque, whose colour the window
/// server itself animates, keeps it compositing for as long as a tab is shared: at the
/// capture's rate while the page moves, at `idle` while it does not, which is then how soon the
/// first change of a page out of sight is seen.
@MainActor final class SharePump {
    static let idle = 10
    private static var pumps: [ObjectIdentifier: Int] = [:]
    private static var window: NSPanel?
    private static var link: CADisplayLink?
    private static let beat = Beat()

    @MainActor private final class Beat: NSObject {
        weak var layer: CALayer?
        private var on = false
        @objc func tick() {
            on.toggle()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = CGColor(gray: on ? 0 : 0.02, alpha: 1)
            CATransaction.commit()
        }
    }

    /// `fps` for as long as `owner` wants it; nil when it no longer does.
    static func run(_ fps: Int?, for owner: AnyObject) {
        let key = ObjectIdentifier(owner)
        guard pumps[key] != fps else { return }
        let before = pumps.values.max()
        pumps[key] = fps
        guard let now = pumps.values.max() else {
            link?.invalidate(); link = nil
            window?.orderOut(nil); window?.close(); window = nil
            return
        }
        guard now != before || window == nil else { return }
        if window == nil { start() }
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(30, now)), maximum: Float(now), preferred: Float(now))
    }

    private static func start() {
        let panel = make()
        window = panel
        beat.layer = panel.contentView?.layer
        panel.orderFrontRegardless()
        // The window's own link, which goes with it to another display.
        link = panel.displayLink(target: beat, selector: #selector(Beat.tick))
        link?.add(to: .main, forMode: .common)
        guard screens == nil else { return }
        // Its display may be the one that has gone: all of it again, on one that is there.
        screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                         object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard window != nil, let range = link?.preferredFrameRateRange else { return }
                link?.invalidate()
                window?.orderOut(nil); window?.close()
                start()
                link?.preferredFrameRateRange = range
            }
        }
    }
    private static var screens: (any NSObjectProtocol)?

    private static func make() -> NSPanel {
        let corner = NSScreen.screens.first?.frame.origin ?? .zero
        let panel = NSPanel(contentRect: NSRect(origin: corner, size: NSSize(width: 1, height: 1)),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.hasShadow = false
        panel.isOpaque = false
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.alphaValue = 0.01
        panel.contentView?.wantsLayer = true
        panel.setAccessibilityElement(false)
        return panel
    }
}
