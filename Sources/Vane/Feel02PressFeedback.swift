import AppKit
import SwiftUI

private protocol Feel02PressHostingContainer: AnyObject {}
extension NSHostingView: Feel02PressHostingContainer {}

/// One passive monitor for all mounted row targets. It returns every native event
/// unchanged: tap, double-click, scrolling, context menus and drag initiation retain
/// their existing recognizers and activation timing.
@MainActor final class Feel02PressMonitor {
    static let shared = Feel02PressMonitor()
    private let anchors = NSHashTable<Feel02PressAnchorView>.weakObjects()
    private final class Container {
        weak var view: NSView?
        weak var window: NSWindow?
        let anchors = NSHashTable<Feel02PressAnchorView>.weakObjects()
        init(view: NSView, window: NSWindow) { self.view = view; self.window = window }
    }
    private var containers: [ObjectIdentifier: Container] = [:]
    /// Opt-in fixture evidence, counted once per admitted bucket, not per node.
    var recordsCandidateVisits = false
    private(set) var candidateVisits = 0
    private weak var pressed: Feel02PressAnchorView?
    private weak var hovered: Feel02PressAnchorView?
    private var origin = CGPoint.zero
    private var pointerPosition: CGPoint?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    func register(_ anchor: Feel02PressAnchorView) {
        anchors.add(anchor)
        anchor.pressMonitor = self
        placementChanged(anchor)
        anchor.feedbackScope?.track(self)
        guard monitor == nil else { return }
        pointerPosition = NSEvent.mouseLocation
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved, .mouseExited, .scrollWheel]) {
            [weak self] event in self?.handle(event) ?? event
        }
        observers = [NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated {
                self?.release()
                self?.releaseHover()
            } },
            // Search opens over a still pointer by keyboard (⌘T, ⌘L): what it covers unlights.
            NotificationCenter.default.addObserver(forName: SearchCover.opened, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated {
                    self?.release(afterLayout: true)
                    self?.releaseHover(afterLayout: true)
                } }]
    }

    /// Modal entry can be keyboard-only, with no pointer event to clear decoration.
    static func quitDialogDidOpen() {
        shared.revokeForQuitDialog()
        PaletteHoverInput.shared.revokeForQuitDialog()
    }

    private func revokeForQuitDialog() {
        pointerPosition = NSEvent.mouseLocation
        release()
        releaseHover()
    }

    func remove(_ anchor: Feel02PressAnchorView) {
        if pressed === anchor { release() }
        if hovered === anchor { releaseHover(afterLayout: true) }
        anchors.remove(anchor)
        removePlacement(anchor)
        anchor.pressMonitor = nil
        guard anchors.allObjects.isEmpty else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func removePlacement(_ anchor: Feel02PressAnchorView) {
        if let key = anchor.feedbackContainerID {
            containers[key]?.anchors.remove(anchor)
            if containers[key]?.anchors.allObjects.isEmpty == true { containers[key] = nil }
        }
        anchor.feedbackContainerID = nil
    }

    func placementChanged(_ anchor: Feel02PressAnchorView) {
        removePlacement(anchor)
        guard let window = anchor.window, let container = nativeContainer(from: anchor.superview, in: window) else { return }
        let key = ObjectIdentifier(container)
        let bucket: Container
        if let existing = containers[key], existing.view === container, existing.window === window { bucket = existing }
        else { bucket = Container(view: container, window: window); containers[key] = bucket }
        bucket.anchors.add(anchor)
        anchor.feedbackContainerID = key
    }

    private func nativeContainer(from view: NSView?, in window: NSWindow) -> NSView? {
        var current = view
        while let node = current {
            if node is NSScrollView || node is any Feel02PressHostingContainer { return node }
            current = node.superview
        }
        return window.contentView
    }

    private func candidates(for event: NSEvent) -> [Feel02PressAnchorView] {
        guard let window = event.window, let content = window.contentView else { return [] }
        // hitTest takes a point in its superview's coordinates. Resolve the real
        // front route once; web content, another scroll container, and an overlay
        // outside a row host must never search the underlying row owners.
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(point) else { return [] }
        var result: [Feel02PressAnchorView] = []
        var current: NSView? = hit
        while let node = current {
            if let bucket = containers[ObjectIdentifier(node)], bucket.view === node, bucket.window === window {
                result.append(contentsOf: bucket.anchors.allObjects)
            }
            if node === content { break }
            current = node.superview
        }
        // A native child may introduce its own scroll/hosting boundary without
        // feedback targets. Keep its actual ancestor control eligible as well;
        // bounds and smallest-target arbitration still choose the real control.
        if recordsCandidateVisits { candidateVisits += result.count }
        return result
    }

    func cancel(for anchor: Feel02PressAnchorView) {
        if pressed === anchor { release() }
        if hovered === anchor { releaseHover(afterLayout: true) }
    }

    func cancelHover(for anchor: Feel02PressAnchorView) {
        if hovered === anchor { releaseHover(afterLayout: true) }
    }

    func release(afterLayout: Bool = false) {
        let previous = pressed
        pressed = nil
        guard afterLayout else { previous?.changed?(false); return }
        // Hold the callback, not just the view: a dismantled anchor (a row turning
        // non-interactive, as for an inline rename) must still clear its decoration.
        let notify = previous?.changed
        DispatchQueue.main.async { [weak self, weak previous] in
            if let previous, self?.pressed === previous { return }
            notify?(false)
        }
    }

    /// Geometry may revoke decoration but must never admit a stationary target.
    func feedbackOcclusionChanged(_ scope: FeedbackOcclusionScope) {
        guard let position = pointerPosition else { return }
        func covered(_ anchor: Feel02PressAnchorView?) -> Bool {
            guard let anchor, anchor.feedbackScope === scope, let window = anchor.window else { return false }
            return scope.contains(window.convertPoint(fromScreen: position), in: window)
        }
        if covered(pressed) { release(afterLayout: true) }
        if covered(hovered) { releaseHover(afterLayout: true) }
    }

    private func releaseHover(afterLayout: Bool = false) {
        let previous = hovered
        hovered = nil
        guard afterLayout else { previous?.hoverChanged?(false); return }
        // Representable updates and AppKit layout can revoke a target while SwiftUI
        // is rendering. Revoke input now, then clear decoration after that update.
        // As in `release`: an anchor gone before this runs still unlights its row.
        let notify = previous?.hoverChanged
        DispatchQueue.main.async { [weak self, weak previous] in
            if let previous, self?.hovered === previous { return }
            notify?(false)
        }
    }

    private func contains(_ event: NSEvent, in anchor: Feel02PressAnchorView) -> Bool {
        guard anchor.enabled, let window = event.window, anchor.window === window,
              !anchor.isHiddenOrHasHiddenAncestor else { return false }
        guard anchor.feedbackScope?.contains(event.locationInWindow, in: window) != true else { return false }
        let point = anchor.convert(event.locationInWindow, from: nil)
        // SwiftUI can expose a representable's ancestor clip as its visibleRect,
        // extending beyond this row. Both bounds and clipping must admit input.
        return anchor.bounds.contains(point) && anchor.visibleRect.contains(point)
    }

    private func updateHover(_ event: NSEvent) {
        guard let window = event.window else { releaseHover(); return }
        let position = window.convertPoint(toScreen: event.locationInWindow)
        defer { pointerPosition = position }
        // Tracking updates can replay a stationary pointer after disclosure, scroll
        // or window movement. Only a changed screen position admits a new hover.
        guard position != pointerPosition else {
            if let hovered, !contains(event, in: hovered) { releaseHover() }
            return
        }
        let next = candidates(for: event).filter {
            $0.hoverChanged != nil && contains(event, in: $0)
        }.min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        if hovered !== next { releaseHover(); hovered = next }
        // Geometry may already have cleared the SwiftUI decoration. Actual movement
        // within the same native target must be able to restore it.
        next?.hoverChanged?(true)
    }

    func handle(_ event: NSEvent) -> NSEvent {
        if QuitDialog.isUp {
            // Track the real modal pointer without admitting feedback behind the card.
            // Its dismissal must not turn a stationary replay into a fresh hover.
            if let window = event.window {
                pointerPosition = window.convertPoint(toScreen: event.locationInWindow)
            }
            release()
            releaseHover()
            return event
        }
        switch event.type {
        case .leftMouseDown:
            release()
            guard let window = event.window else { return event }
            pointerPosition = window.convertPoint(toScreen: event.locationInWindow)
            if let hovered, !contains(event, in: hovered) { releaseHover() }
            let targets = candidates(for: event).filter { anchor in
                contains(event, in: anchor)
            }
            pressed = targets.min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
            origin = event.locationInWindow
            pressed?.changed?(true)
        case .leftMouseDragged:
            if event.window !== pressed?.window || hypot(event.locationInWindow.x - origin.x,
                                                        event.locationInWindow.y - origin.y) > 4 { release() }
            updateHover(event)
        case .mouseMoved, .rightMouseDragged, .otherMouseDragged:
            updateHover(event)
        case .mouseExited:
            if let hovered, !contains(event, in: hovered) { releaseHover() }
        case .scrollWheel:
            if event.window == nil || event.window === hovered?.window { releaseHover() }
        case .leftMouseUp: release()
        default: break
        }
        return event
    }
}

final class Feel02PressAnchorView: NSView {
    private var exitTracking: NSTrackingArea?
    var enabled = true {
        didSet { if !enabled { pressMonitor?.cancel(for: self) } }
    }
    var changed: ((Bool) -> Void)?
    var hoverChanged: ((Bool) -> Void)? {
        didSet {
            requestPointerMotion()
            updateExitTracking()
        }
    }
    weak var pressMonitor: Feel02PressMonitor?
    fileprivate var feedbackContainerID: ObjectIdentifier?
    weak var feedbackScope: FeedbackOcclusionScope? {
        didSet { feedbackScope?.track(pressMonitor) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateExitTracking()
    }
    private func updateExitTracking() {
        guard hoverChanged != nil else {
            if let exitTracking { removeTrackingArea(exitTracking) }
            exitTracking = nil
            return
        }
        guard exitTracking == nil else { return }
        // Native motion also admits non-key windows. Exit observation must cover
        // the same windows, while entry remains governed by actual pointer motion.
        let area = NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        exitTracking = area
    }
    override func mouseExited(with event: NSEvent) {
        // Tracking can exit during layout. Revoke hover now and defer decoration;
        // native mouse-up and drag handling keep ownership of an ongoing press.
        pressMonitor?.cancelHover(for: self)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pressMonitor?.placementChanged(self)
        requestPointerMotion()
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        pressMonitor?.placementChanged(self)
    }
    private func requestPointerMotion() {
        // Rows also appear in app-owned sheets, not only VaneWindow. Request input
        // for the window's lifetime without undoing another component's request.
        if hoverChanged != nil, let window, !window.acceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = true
        }
    }
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        if frame.origin != newOrigin { pressMonitor?.cancel(for: self) }
        super.setFrameOrigin(newOrigin)
    }
    override func setFrameSize(_ newSize: NSSize) {
        if frame.size != newSize { pressMonitor?.cancel(for: self) }
        super.setFrameSize(newSize)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { pressMonitor?.cancel(for: self) }
        super.viewWillMove(toWindow: newWindow)
    }
}

private struct Feel02PressAnchor: NSViewRepresentable {
    @Environment(\.feedbackOcclusionScope) private var feedbackScope
    let enabled: Bool
    let changed: (Bool) -> Void
    var hoverChanged: ((Bool) -> Void)?
    func makeNSView(context: Context) -> Feel02PressAnchorView {
        let view = Feel02PressAnchorView(frame: .zero)
        Feel02PressMonitor.shared.register(view)
        return view
    }
    func updateNSView(_ view: Feel02PressAnchorView, context: Context) {
        view.changed = changed
        view.hoverChanged = hoverChanged
        view.enabled = enabled
        view.feedbackScope = feedbackScope
    }
    static func dismantleNSView(_ view: Feel02PressAnchorView, coordinator: ()) {
        Feel02PressMonitor.shared.remove(view)
    }
}

private struct SidebarRetainsControlsKey: EnvironmentKey {
    static let defaultValue = false
}

private struct Feel02PressFeedbackEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// A small sidebar can disable a folded slot without discarding its press anchor.
    var sidebarRetainsControls: Bool {
        get { self[SidebarRetainsControlsKey.self] }
        set { self[SidebarRetainsControlsKey.self] = newValue }
    }

    /// Passive native monitors cannot infer SwiftUI's allowsHitTesting flag.
    /// Inert preview roots explicitly exclude all of their descendant anchors.
    var feel02PressFeedbackEnabled: Bool {
        get { self[Feel02PressFeedbackEnabledKey.self] }
        set { self[Feel02PressFeedbackEnabledKey.self] = newValue }
    }
}

/// Feedback changes decoration immediately; text and hit rectangles never scale.
struct Feel02PressFeedback: ViewModifier {
    var enabled = true
    var cornerRadius = Look.pillRadius
    var hoverChanged: ((Bool) -> Void)?
    @Environment(\.sidebarRetainsControls) private var retainsControls
    @Environment(\.isEnabled) private var controlEnabled
    @Environment(\.feel02PressFeedbackEnabled) private var surfaceEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var pressed = false
    private var interactive: Bool { enabled && controlEnabled && surfaceEnabled }
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Look.inkPrimary.opacity(pressed && interactive ? 0.055 : 0))
                    .animation(pressed || reduced || !interactive ? nil : Look.feedback, value: pressed)
                    // Cancel paint alone: the native target and inline editor keep their
                    // identity when a release is interrupted by policy or disablement.
                    .id(reduced || !interactive)
                    .transaction {
                        if pressed || reduced || !interactive {
                            $0.animation = nil
                            $0.disablesAnimations = true
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background {
                // Preview/held surfaces are inert. Mounting one native view per row
                // still adds layout work even when its monitor target is disabled.
                if interactive || (retainsControls && enabled && surfaceEnabled) {
                    Feel02PressAnchor(enabled: interactive, changed: { next in
                        if next { Motion.instant { pressed = true } }
                        else { pressed = false }
                    }, hoverChanged: hoverChanged)
                }
            }
    }
}

/// Palette rows arbitrate independently of smaller controls behind their modal surface.
/// The monitor's passive event and stationary-pointer rules are shared, not its targets.
@MainActor private enum PaletteHoverInput {
    static let shared = Feel02PressMonitor()
}

private struct PaletteHoverAnchor: NSViewRepresentable {
    let hoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> Feel02PressAnchorView {
        let view = Feel02PressAnchorView(frame: .zero)
        PaletteHoverInput.shared.register(view)
        return view
    }

    func updateNSView(_ view: Feel02PressAnchorView, context: Context) {
        view.changed = nil
        view.hoverChanged = hoverChanged
        view.enabled = true
    }

    static func dismantleNSView(_ view: Feel02PressAnchorView, coordinator: ()) {
        PaletteHoverInput.shared.remove(view)
    }
}

/// Hover decoration only: native hit testing and keyboard activation stay with the row.
/// Scroll clears pointer feedback until actual pointer movement; selected rows remain lit.
struct Feel02HoverFeedback: ViewModifier {
    let hoverChanged: (Bool) -> Void
    @Environment(\.isEnabled) private var controlEnabled
    @Environment(\.feel02PressFeedbackEnabled) private var surfaceEnabled

    private var interactive: Bool { controlEnabled && surfaceEnabled }

    func body(content: Content) -> some View {
        content.background {
            if interactive {
                PaletteHoverAnchor(hoverChanged: hoverChanged)
            }
        }
        .onChange(of: interactive) { _, enabled in
            if !enabled { hoverChanged(false) }
        }
    }
}
