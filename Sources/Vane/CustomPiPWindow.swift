import AppKit
import Combine
import QuartzCore

@_silgen_name("_CGSDefaultConnection") private func cgsDefaultConnection() -> Int32
@_silgen_name("CGSSetConnectionProperty")
private func cgsSetConnectionProperty(_ connection: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32

/// Owns placement and input while WebKit continues decoding the original video.
@MainActor final class CustomPiPWindow: NSPanel {
    let videoView: NSView
    let controlsView: NSView
    private var screenChanges: AnyCancellable?
    private var hasBeenShown = false
    private let sourceFrame: NSRect
    private var entryDestination: NSRect?
    private var applyingEntryFrame = false
    private var entryMinimumSize: NSSize?
    private var returnPlacement: NSRect?
    private var returnMinimumSize: NSSize?
    private var returnOrigin: NSRect = .zero
    private var returnDestination: NSRect = .zero
    private var returnStarted: CFTimeInterval = 0
    private var returnLink: CADisplayLink?
    private var returnCompletion: (@MainActor () -> Void)?
    private enum Flight { case entry }
    private var flight: Flight?
    private var flightGeneration = 0
    private var flightIgnoredMouse = false
    private var flightCorners: [(CALayer, CGFloat, Bool)] = []
    private static let flightKey = "vane.pip.flight"
    private(set) var isInteracting = false
    private var isDragging = false
    static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || BatterySaver.shared.isActive
    }
    static let placementKey = "customPiPFrame"
    /// The panel never activates Vane, and WindowServer ignores NSCursor.set()
    /// from an inactive app, so resize cursors need background cursor rights.
    private static let allowBackgroundCursor: Void = {
        let connection = cgsDefaultConnection()
        _ = cgsSetConnectionProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }()

    init(frame: NSRect, sourceFrame: NSRect? = nil, videoView: NSView, controlsView: NSView) {
        self.videoView = videoView
        self.controlsView = controlsView
        self.sourceFrame = sourceFrame ?? frame
        let saved = UserDefaults.vane.string(forKey: Self.placementKey).map(NSRectFromString)
        let initialFrame = Self.initialFrame(frame, saved: saved, screens: NSScreen.screens.map(\.visibleFrame))
        Self.allowBackgroundCursor
        super.init(contentRect: initialFrame, styleMask: [.borderless, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        animationBehavior = .none
        identifier = NSUserInterfaceItemIdentifier("vane.pip.window")
        title = "Picture in Picture"
        isExcludedFromWindowsMenu = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentAspectRatio = frame.size
        let aspect = frame.width / frame.height
        contentMinSize = NSSize(width: min(initialFrame.width, max(280, 160 * aspect)),
                                height: min(initialFrame.height, max(160, 280 / aspect)))
        // Input routing below chooses controls, corner resize, or native window drag.
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        let content = VideoContent(frame: NSRect(origin: .zero, size: initialFrame.size), video: videoView, controls: controlsView)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.layer?.cornerRadius = 12
        content.layer?.masksToBounds = true
        contentView = content
        videoView.frame = content.bounds
        videoView.autoresizingMask = [.width, .height]
        content.addSubview(videoView)
        controlsView.frame = content.bounds
        controlsView.autoresizingMask = [.width, .height]
        content.addSubview(controlsView)
        NSApp.addWindowsItem(self, title: title, filename: false)
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.setFrame(Self.recoverFrame(self.entryDestination ?? self.frame, screens: NSScreen.screens.map(\.visibleFrame)), display: true)
                }
            }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func close() {
        finishReturn()
        stopEntry(keepDestination: true)
        rememberPlacement()
        NSApp.removeWindowsItem(self)
        screenChanges = nil
        super.close()
    }

    static func initialFrame(_ proposed: NSRect, saved: NSRect?, screens: [NSRect]) -> NSRect {
        guard proposed.width > 0, proposed.height > 0 else { return proposed }
        let validSaved = saved.flatMap { rect -> NSRect? in
            guard [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite),
                  rect.width > 0, rect.height > 0 else { return nil }
            return rect
        }
        let placement = validSaved ?? proposed
        let aspect = proposed.width / proposed.height
        let width = max(placement.width, 280, 160 * aspect)
        let height = width / aspect
        let wanted = NSRect(x: placement.minX, y: placement.maxY - height, width: width, height: height)
        return recoverFrame(wanted, screens: screens)
    }

    private func rememberPlacement() {
        guard hasBeenShown else { return }
        UserDefaults.vane.set(NSStringFromRect(returnPlacement ?? entryDestination ?? frame), forKey: Self.placementKey)
    }

    static func recoverFrame(_ frame: NSRect, screens: [NSRect]) -> NSRect {
        guard let first = screens.first, frame.width > 0, frame.height > 0 else { return frame }
        let visible = screens.filter {
            let intersection = $0.intersection(frame)
            return intersection.width >= 80 && intersection.height >= 50
        }
        let screen = visible.max {
            let left = $0.intersection(frame), right = $1.intersection(frame)
            return left.width * left.height < right.width * right.height
        } ?? first
        let scale = min(1, screen.width / frame.width, screen.height / frame.height)
        if scale < 1 {
            // A remembered landscape width can otherwise put portrait controls below
            // the display. Fit size before accepting any partial-screen placement.
            let size = NSSize(width: frame.width * scale, height: frame.height * scale)
            return NSRect(x: min(max(frame.minX, screen.minX), screen.maxX - size.width),
                          y: min(max(frame.maxY - size.height, screen.minY), screen.maxY - size.height),
                          width: size.width, height: size.height)
        }
        if !visible.isEmpty { return frame }
        return NSRect(x: screen.midX - frame.width / 2, y: screen.midY - frame.height / 2,
                      width: frame.width, height: frame.height)
    }

    func show() {
        hasBeenShown = true
        stopEntry(keepDestination: false)
        let destination = frame
        if Self.reducesMotion {
            alphaValue = 1
            orderFrontRegardless()
            return
        }
        // The live video was just on screen inline. Fading the host in would blank it.
        alphaValue = 1
        guard sourceFrame != destination,
              NSScreen.screens.contains(where: { $0.frame.intersects(sourceFrame) }),
              fly(.entry, from: Self.fitted(destination.size, in: sourceFrame), to: destination, rest: destination,
                  corners: (0, 12), controls: ([0, 0, 1], [0, 0.7, 1]),
                  landed: { [weak self] in self?.stopEntry(keepDestination: false) }) else {
            alphaValue = 0
            orderFrontRegardless()
            WindowMotion.animate(self, alpha: 1, duration: 0.12)
            return
        }
        entryDestination = destination
        entryMinimumSize = contentMinSize
        contentMinSize = .zero
        // WebKit sized the video for its inline box. Give it the panel's size once, now.
        if let content = contentView, videoView.superview === content {
            videoView.resize(withOldSuperviewSize: content.bounds.size)
        }
        orderFrontRegardless()
    }

    /// The largest `size`-shaped rectangle centred in `box`: where an aspect-fit video's
    /// picture actually is, so one uniform scale flies it without distortion.
    static func fitted(_ size: NSSize, in box: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else { return box }
        let scale = min(box.width / size.width, box.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return NSRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
    }

    /// Flies the video and its controls from `start` to `end` on the render server. The
    /// panel spans the whole path once and the video keeps the size it has at `rest`, so
    /// neither the main thread nor WebKit does per-frame work: no window reshapes, no
    /// synchronous displays, no video resizes. `landed` runs when the animation ends.
    private func fly(_ kind: Flight, from start: NSRect, to end: NSRect, rest: NSRect,
                     corners: (CGFloat, CGFloat), controls: ([CGFloat], [NSNumber]),
                     landed: @escaping @MainActor () -> Void) -> Bool {
        let span = start.union(end).union(rest)
        // With separate Spaces per display, a window across two displays shows on one only.
        guard flight == nil, let content = contentView as? VideoContent,
              let videoLayer = videoView.layer, let controlsLayer = controlsView.layer,
              [start, end, rest].allSatisfy({ $0.width > 0 && $0.height > 0 }),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(span) }) else { return false }
        flight = kind
        flightGeneration += 1
        let generation = flightGeneration
        flightIgnoredMouse = ignoresMouseEvents
        // The transparent span must not take clicks or cast a shadow over the browser.
        ignoresMouseEvents = true
        hasShadow = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.flightGeneration == generation, self.flight == kind else { return }
                landed()
            }
        }
        content.layer?.backgroundColor = NSColor.clear.cgColor
        content.layer?.cornerRadius = 0
        let local = { (rect: NSRect) in rect.offsetBy(dx: -span.minX, dy: -span.minY) }
        let frame = local(rest)
        content.flightRect = frame
        applyEntryFrame(span)
        content.place()
        let timing = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)
        flightCorners = [videoLayer, controlsLayer].map { ($0, $0.cornerRadius, $0.masksToBounds) }
        for layer in [videoLayer, controlsLayer] {
            layer.masksToBounds = true
            layer.cornerRadius = corners.1
            let move = CABasicAnimation(keyPath: "transform")
            move.fromValue = Self.transform(of: layer, at: frame, to: local(start))
            move.toValue = Self.transform(of: layer, at: frame, to: local(end))
            move.timingFunction = timing
            let round = CABasicAnimation(keyPath: "cornerRadius")
            round.fromValue = corners.0
            round.toValue = corners.1
            round.timingFunction = timing
            var parts: [CAAnimation] = [move, round]
            if layer === controlsLayer {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = controls.0.map { Float($0) }
                fade.keyTimes = controls.1
                parts.append(fade)
            }
            let group = CAAnimationGroup()
            group.animations = parts
            group.duration = 0.28
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
            group.pinToDisplayRate(of: screen)
            layer.add(group, forKey: Self.flightKey)
        }
        controlsView.alphaValue = controls.0.last ?? 1
        CATransaction.commit()
        // A panel ordered out mid flight may never report completion; land it anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28 + 0.5) { [weak self] in
            guard let self, self.flightGeneration == generation, self.flight == kind else { return }
            landed()
        }
        return true
    }

    /// Maps a layer laid out at `frame` onto `rect` with one uniform scale about its anchor.
    static func transform(of layer: CALayer, at frame: NSRect, to rect: NSRect) -> CATransform3D {
        let scale = rect.width / frame.width
        let anchor = CGPoint(x: frame.minX + layer.anchorPoint.x * frame.width,
                             y: frame.minY + layer.anchorPoint.y * frame.height)
        return CATransform3DConcat(CATransform3DMakeScale(scale, scale, 1), CATransform3DMakeTranslation(
            rect.minX - anchor.x - scale * (frame.minX - anchor.x),
            rect.minY - anchor.y - scale * (frame.minY - anchor.y), 0))
    }

    /// Ends a flight. `placing` snaps the panel to that frame with the video filling it.
    private func endFlight(placing rect: NSRect?) {
        guard flight != nil, let content = contentView as? VideoContent else { return }
        flight = nil
        flightGeneration += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect {
            // The video already has this size; only its origin and the panel change.
            content.flightRect = NSRect(origin: .zero, size: rect.size)
            applyEntryFrame(rect)
        }
        content.flightRect = nil
        for (layer, radius, masks) in flightCorners {
            layer.removeAnimation(forKey: Self.flightKey)
            layer.cornerRadius = radius
            layer.masksToBounds = masks
        }
        flightCorners = []
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.layer?.cornerRadius = 12
        content.needsLayout = true
        CATransaction.commit()
        hasShadow = true
        ignoresMouseEvents = flightIgnoredMouse
    }

    private func applyEntryFrame(_ rect: NSRect) {
        applyingEntryFrame = true
        defer { applyingEntryFrame = false }
        super.setFrame(rect, display: true)
    }

    private func stopEntry(keepDestination: Bool) {
        guard flight == .entry || entryDestination != nil else { return }
        // A flight stopped early lands at once: the transparent span cannot stay up.
        if flight == .entry { endFlight(placing: entryDestination) }
        controlsView.alphaValue = 1
        if let minimum = entryMinimumSize,
           !keepDestination || (frame.width >= minimum.width && frame.height >= minimum.height) {
            entryMinimumSize = nil
            applyingEntryFrame = true
            contentMinSize = minimum
            applyingEntryFrame = false
        }
        if !keepDestination {
            entryDestination = nil
            alphaValue = 1
        }
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        // A drag, resize, or display recovery owns placement as soon as it begins.
        if !applyingEntryFrame {
            finishReturn()
            stopEntry(keepDestination: false)
        }
        super.setFrame(frameRect, display: flag)
    }

    func fadeOut(completion: @escaping @MainActor () -> Void) {
        stopEntry(keepDestination: true)
        rememberPlacement()
        if Self.reducesMotion {
            alphaValue = 0
            orderOut(nil)
            completion()
            return
        }
        WindowMotion.animate(self, alpha: 0, duration: 0.16) {
            self.orderOut(nil)
            completion()
        }
    }

    /// Freeze the live host while WebKit obtains the current inline destination.
    func prepareReturn() {
        returnPlacement = entryDestination ?? frame
        stopEntry(keepDestination: true)
        rememberPlacement()
        ignoresMouseEvents = true
    }

    func animateReturn(to destination: NSRect?, completion: @escaping @MainActor () -> Void) {
        guard let destination,
              [destination.minX, destination.minY, destination.width, destination.height].allSatisfy(\.isFinite),
              destination.width > 0, destination.height > 0,
              !Self.reducesMotion,
              let display = NSScreen.screens.first(where: { $0.frame.intersects(frame) }),
              NSScreen.screens.contains(where: { $0.frame.intersects(destination) }) else {
            fadeOut(completion: completion)
            return
        }
        returnMinimumSize = entryMinimumSize ?? contentMinSize
        entryMinimumSize = nil
        entryDestination = nil
        contentMinSize = .zero
        returnOrigin = frame
        returnDestination = destination
        returnCompletion = completion
        returnStarted = CACurrentMediaTime()
        alphaValue = 1
        // The return resizes the panel each frame: WebKit resizes the video for the page
        // as it exits, so a layer-scaled flight (as entry uses) drew it zoomed twice over.
        let link = display.displayLink(target: self, selector: #selector(advanceReturn(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        returnLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceReturn(_ link: CADisplayLink) {
        guard returnLink === link else { return }
        let time = min(1, max(0, (CACurrentMediaTime() - returnStarted) / 0.28))
        let progress = CGFloat(1 - pow(1 - time, 3))
        applyEntryFrame(NSRect(
            x: returnOrigin.minX + (returnDestination.minX - returnOrigin.minX) * progress,
            y: returnOrigin.minY + (returnDestination.minY - returnOrigin.minY) * progress,
            width: returnOrigin.width + (returnDestination.width - returnOrigin.width) * progress,
            height: returnOrigin.height + (returnDestination.height - returnOrigin.height) * progress))
        controlsView.alphaValue = max(0, 1 - time / 0.3)
        // Keep the video visible throughout the flight, then hand it back inline.
        if time >= 1 { finishReturn() }
    }

    private func finishReturn() {
        returnLink?.invalidate()
        returnLink = nil
        let completion = returnCompletion
        returnCompletion = nil
        completion?()
    }

    func resumeAfterReturn() {
        finishReturn()
        if let returnPlacement { applyEntryFrame(returnPlacement) }
        if let returnMinimumSize { contentMinSize = returnMinimumSize }
        returnPlacement = nil
        returnMinimumSize = nil
        stopEntry(keepDestination: false)
        ignoresMouseEvents = false
        controlsView.alphaValue = 1
        alphaValue = 1
    }

    enum ResizeCorner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var isLeft: Bool { self == .topLeft || self == .bottomLeft }
        var isTop: Bool { self == .topLeft || self == .topRight }
        var cursor: NSCursor {
            switch self {
            case .topLeft: .frameResize(position: .topLeft, directions: .all)
            case .topRight: .frameResize(position: .topRight, directions: .all)
            case .bottomLeft: .frameResize(position: .bottomLeft, directions: .all)
            case .bottomRight: .frameResize(position: .bottomRight, directions: .all)
            }
        }
    }

    private static let cornerTargetSize: CGFloat = 24

    static func resizeCorner(at point: NSPoint, in bounds: NSRect) -> ResizeCorner? {
        guard bounds.contains(point) else { return nil }
        return ResizeCorner.allCases.first { cornerRect($0, in: bounds).contains(point) }
    }

    func resizeCorner(at point: NSPoint) -> ResizeCorner? {
        guard let contentView, Self.interactiveControl(at: point, in: contentView) == nil else { return nil }
        return Self.resizeCorner(at: point, in: contentView.bounds)
    }

    private static func interactiveControl(at point: NSPoint, in content: NSView) -> NSControl? {
        var target = content.hitTest(point)
        while let view = target {
            if let control = view as? NSControl { return control }
            target = view.superview
        }
        return nil
    }

    private static func cornerRect(_ corner: ResizeCorner, in bounds: NSRect) -> NSRect {
        NSRect(x: corner.isLeft ? bounds.minX : bounds.maxX - cornerTargetSize,
               y: corner.isTop ? bounds.maxY - cornerTargetSize : bounds.minY,
               width: cornerTargetSize, height: cornerTargetSize)
    }

    static func resizedFrame(_ original: NSRect, corner: ResizeCorner, delta: NSSize,
                             aspect: CGFloat, minimum: NSSize) -> NSRect {
        let width = original.width + (corner.isLeft ? -delta.width : delta.width)
        let height = original.height + (corner.isTop ? delta.height : -delta.height)
        // Project the pointer's two axes onto one aspect-preserving diagonal.
        let wantedHeight = (width * aspect + height) / (aspect * aspect + 1)
        let size = NSSize(width: max(minimum.height, minimum.width / aspect, wantedHeight) * aspect,
                          height: max(minimum.height, minimum.width / aspect, wantedHeight))
        return NSRect(x: corner.isLeft ? original.maxX - size.width : original.minX,
                      y: corner.isTop ? original.minY : original.maxY - size.height,
                      width: size.width, height: size.height)
    }

    private func resize(from event: NSEvent, corner: ResizeCorner) {
        isInteracting = true
        defer { isInteracting = false }
        let original = frame
        let start = convertPoint(toScreen: event.locationInWindow)
        let aspect = contentAspectRatio.width / contentAspectRatio.height
        let minimum = contentMinSize
        corner.cursor.push()
        defer { NSCursor.pop(); rememberPlacement() }
        while let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                   inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp { break }
            let point = convertPoint(toScreen: next.locationInWindow)
            setFrame(Self.resizedFrame(original, corner: corner,
                                      delta: NSSize(width: point.x - start.x, height: point.y - start.y),
                                      aspect: aspect, minimum: minimum), display: true)
        }
    }

    func updateInteraction() {
        // performDrag hands off to WindowServer and returns immediately; it may
        // consume mouseUp. The existing playback timer observes release instead.
        if isDragging && NSEvent.pressedMouseButtons & 1 == 0 { finishDrag() }
    }

    private func finishDrag() {
        isDragging = false
        isInteracting = false
        rememberPlacement()
    }

    override func sendEvent(_ event: NSEvent) {
        if isDragging && (event.type == .leftMouseDown || event.type == .leftMouseUp) { finishDrag() }
        updateInteraction()
        var settleTinyInteraction = false
        defer {
            // Let the control receive its click at the original coordinates first.
            // A continuing interaction then needs the full usable player size.
            if settleTinyInteraction, isVisible, let destination = entryDestination {
                applyEntryFrame(destination)
                stopEntry(keepDestination: false)
            }
        }
        if event.type == .keyDown { (controlsView as? PiPPlaybackControls)?.showForKeyboard() }
        if event.type == .leftMouseDown, event.window === self, let contentView {
            let point = contentView.convert(event.locationInWindow, from: nil)
            if let corner = resizeCorner(at: point) {
                stopEntry(keepDestination: false)
                resize(from: event, corner: corner)
                return
            }
            let control = Self.interactiveControl(at: point, in: contentView)
            let interactive = control != nil
            let exitControl = ["vane.pip.restore", "vane.pip.minimize", "vane.pip.close"]
                .contains(control?.identifier?.rawValue ?? "")
            stopEntry(keepDestination: interactive)
            if interactive && !exitControl {
                alphaValue = 1
                settleTinyInteraction = entryMinimumSize != nil
            }
            // Keep the native resize border; all remaining video ground is a drag handle.
            if !interactive && contentView.bounds.insetBy(dx: 8, dy: 8).contains(point) {
                isDragging = true
                isInteracting = true
                performDrag(with: event)
                return
            }
        }
        super.sendEvent(event)
    }

    private final class VideoContent: NSView {
        let video: NSView
        let controls: NSView
        private var tracking: NSTrackingArea?

        init(frame: NSRect, video: NSView, controls: NSView) {
            self.video = video
            self.controls = controls
            super.init(frame: frame)
        }

        required init?(coder: NSCoder) { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            // cursorUpdate is only supported for active windows. This panel also
            // needs resize feedback when the browser (or another app) is active.
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            tracking = area
            addTrackingArea(area)
        }
        override func mouseMoved(with event: NSEvent) {
            guard let window = window as? CustomPiPWindow, !window.isInteracting else { return }
            let point = convert(event.locationInWindow, from: nil)
            (window.resizeCorner(at: point)?.cursor ?? .arrow).set()
        }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        // Outside the panel an inactive Vane must not stomp the front app's cursor.
        override func mouseExited(with event: NSEvent) { if NSApp.isActive { NSCursor.arrow.set() } }
        /// Where the video and controls sit while a flight spans a larger panel.
        var flightRect: NSRect?
        override func resizeSubviews(withOldSize oldSize: NSSize) {
            // Autoresizing would tell WebKit the span's size; a flight keeps the video's.
            if flightRect == nil { super.resizeSubviews(withOldSize: oldSize) }
            place()
        }
        override func layout() {
            place()
            super.layout()
        }
        func place() {
            let rect = flightRect ?? bounds
            // Once handed back inline, the video's frame belongs to its page again.
            if video.superview === self { video.frame = rect }
            controls.frame = rect
        }
    }
}
