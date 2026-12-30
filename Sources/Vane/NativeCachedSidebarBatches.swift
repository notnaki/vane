import AppKit
import Combine
import SwiftUI

/// Keep row controls in stable native owners, with a diagnostic legacy opt-out.
@MainActor enum NativeCachedSidebarBatchesExperiment {
    static var enabled: Bool {
        // Sidebar bodies ask on every update. `ProcessInfo.environment` copies the whole
        // environment into a dictionary each time; this reads the one live variable.
        guard let value = getenv("VANE_EXPERIMENT_NATIVE_ROW_BATCH_CACHE") else { return true }
        return strcmp(value, "0") != 0
    }
}
private struct NativeCachedSidebarBatchesKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var nativeCachedSidebarBatches: Bool {
        get { self[NativeCachedSidebarBatchesKey.self] }
        set { self[NativeCachedSidebarBatchesKey.self] = newValue }
    }
}

struct NativeCachedSidebarBatchCounts: Sendable {
    var coldGraphCreates = 0
    var warmGraphReattachments = 0
    var graphDetaches = 0
    var graphEvictions = 0
    var rootUpdates = 0
    /// Owners an update left as they were: their root would have captured the same.
    var keptRoots = 0
    /// Section updates SwiftUI delivered; each one resubmits every cached owner's root.
    var configures = 0
    /// Of those, updates with the same structural revision: only the environment changed.
    var environmentConfigures = 0
    var rangeChanges = 0
    var protectionOwnerTreeScans = 0
    var detachedProtectionOwnerTreeScans = 0
    var inactiveScopeHits = 0
    var inactiveScopeMisses = 0
    var inactiveScopeEvictions = 0
}

/// A row never changes hosting owner while its structural model identity exists.
/// Absolute positions are independent of that owner, including cross-chunk moves.
private struct NativeSidebarOwnedSlot: Identifiable {
    let row: SidebarRows.Row
    let index: Int
    var rollout: SidebarFolderRolloutGeometry?
    /// A row a collapse hid, kept mounted but drawn nowhere, so unfolding it again updates
    /// its views instead of building them afresh. See `NativeCachedSidebarBatchesView.parked`.
    var parked = false
    /// Not drawn before this update. A warm row comes from its parked place at the section's
    /// top, which is no place to slide from: it takes its slot at once, as a new row does.
    var arriving = false
    var id: String { row.id }
}

/// One revision per structural input. A section that cannot name its inputs gets a new
/// one on every pass, which reconfigures the native owners.
@MainActor final class NativeSidebarStructuralRevision {
    private var key: NativeSidebarStructuralKey?
    private var revision = UUID()
    func revision(for key: NativeSidebarStructuralKey?) -> UUID {
        guard let key else { self.key = nil; return UUID() }
        if key != self.key { self.key = key; revision = UUID() }
        return revision
    }
}

/// A section's promise that its rows draw the same thing for as long as this value is
/// equal: the rows come from `source`, and everything else its row builder reads that the
/// rows do not observe for themselves is in `pullRequests`. Selecting a tab republishes the
/// sidebar without changing either, and must not rebuild every native owner.
struct NativeSidebarContentStability: Equatable {
    /// Retained, so a later snapshot can never reuse a compared address.
    let source: AnyObject
    var pullRequests: [GitHub.Row?] = []
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source === rhs.source && lhs.pullRequests == rhs.pullRequests
    }
}

struct NativeSidebarStructuralKey: Equatable {
    let content: NativeSidebarContentStability
    let rowCount: Int
    let protectedRows: Set<String>
    let readinessSection: String?
    let owner: ObjectIdentifier?
}

/// Independent native owners must start one folder strip in one transaction.
/// Waiting for its admitted controls is a mount barrier, not a readiness delay.
@MainActor final class NativeSidebarRolloutStart {
    private struct Request {
        let apply: () -> Void
        let completed: () -> Void
    }
    private let animation: Animation
    private var expected: Set<UUID>?
    private var pending: [UUID: Request] = [:]
    private var withdrawn: Set<UUID> = []
    private var scheduled = false
    private var started = false
    private var lastEnqueue = 0
    /// How long the barrier waits after the last row enqueued before starting with the rows
    /// that came. A row that never enqueued (its owner hidden, not removed, so it never
    /// withdrew) otherwise held the whole strip folded beneath its header, its slots empty,
    /// until the next fold. Counted from each enqueue, so owners still mounting on a busy
    /// main thread keep the strip together. Rows enqueued after the start land at rest, as a
    /// late owner already does.
    static var deadline: Duration = .milliseconds(200)
    init(animation: Animation) { self.animation = animation }
    func admit(_ ids: Set<UUID>) {
        guard !started else { return }
        // Only the first admission arms it: every reconcile admits again, and a busy
        // section reconciling within each deadline would otherwise postpone it for good.
        let first = expected == nil
        expected = ids.subtracting(withdrawn)
        if first && !pending.isEmpty { armDeadline() }
        scheduleIfReady()
    }
    private func armDeadline() {
        lastEnqueue &+= 1
        let mark = lastEnqueue
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.deadline)
            guard let self, mark == self.lastEnqueue, !self.started, self.expected != nil,
                  !self.pending.isEmpty else { return }
            self.start()
        }
    }
    func enqueue(_ id: UUID, apply: @escaping () -> Void, completed: @escaping () -> Void) {
        guard !started else {
            // An owner attached after the cohort started cannot replay an old
            // disclosure independently. Detached rows already use this endpoint.
            Motion.instant(apply)
            completed()
            return
        }
        withdrawn.remove(id)
        pending[id] = Request(apply: apply, completed: completed)
        armDeadline()
        scheduleIfReady()
    }
    func withdraw(_ id: UUID) {
        withdrawn.insert(id)
        pending.removeValue(forKey: id)
        expected?.remove(id)
        scheduleIfReady()
    }
    private func scheduleIfReady() {
        guard !started, !scheduled, let expected, !expected.isEmpty,
              expected.isSubset(of: Set(pending.keys)) else { return }
        scheduled = true
        Task { @MainActor in
            await Task.yield()
            self.scheduled = false
            guard !self.started, let expected = self.expected, !expected.isEmpty,
                  expected.isSubset(of: Set(self.pending.keys)) else { return }
            self.start()
        }
    }
    private func start() {
        started = true
        let requests = Array(pending.values)
        pending.removeAll()
        withAnimation(animation, completionCriteria: .removed) {
            requests.forEach { $0.apply() }
        } completion: {
            requests.forEach { $0.completed() }
        }
    }
}

private struct SidebarFolderRolloutGeometry {
    let id = UUID()
    let distance: CGFloat
    let headerID: String
    let animation: Animation
    let clipTop: CGFloat
    let start: NativeSidebarRolloutStart
    var closing = false
    /// Core Animation carries this strip on its owner's layer; the row itself stays at rest.
    var native = false
}

/// Folder contents roll as one strip beneath their header, keeping row spacing.
/// Translation and clipping leave row height, controls and native owners intact.
private struct SidebarFolderRollout: AnimatableModifier {
    var progress: CGFloat
    let geometry: SidebarFolderRolloutGeometry?
    let reduced: Bool
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        if let geometry {
            content
                .offset(y: reduced ? 0 : -geometry.distance * (1 - min(1, max(0, progress))))
                .clipShape(SidebarFolderRolloutClip(top: geometry.clipTop))
        } else { content }
    }
}

private struct SidebarFolderRolloutClip: Shape {
    let top: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: top, width: rect.width, height: max(0, rect.maxY - top)))
    }
}

private struct SidebarFolderRolloutRow<Content: View>: View {
    @State private var geometry: SidebarFolderRolloutGeometry?
    @State private var progress: CGFloat = 1
    @State private var attached = false
    @State private var requestID: UUID?
    @State private var suppressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var saver = BatterySaver.shared
    let requested: SidebarFolderRolloutGeometry?
    /// Whether the row is folding away, whoever plays it.
    let closing: Bool
    let content: Content
    let finished: (UUID) -> Void
    package init(geometry: SidebarFolderRolloutGeometry?, closing: Bool, finished: @escaping (UUID) -> Void,
         @ViewBuilder content: () -> Content) {
        _geometry = State(initialValue: geometry)
        requested = geometry
        self.closing = closing
        self.finished = finished
        self.content = content()
    }
    var body: some View {
        content.modifier(SidebarFolderRollout(progress: progress,
            geometry: geometry, reduced: suppressed || reduceMotion || saver.isActive))
            .onAppear {
                guard requested != nil else { return }
                attached = true; begin()
            }
            .onDisappear {
                guard geometry != nil else { return }
                attached = false
                if let geometry { geometry.start.withdraw(geometry.id) }
                // A cancelled yielded start must not leave a cached row folded
                // forever, or replay that old disclosure when it returns.
                Motion.instant { suppressed = true; progress = 1 }
                if let geometry, geometry.closing { finished(geometry.id) }
            }
            .onChange(of: requested?.id) {
                // A content-only refresh may omit a new rollout request while
                // this row's existing strip is still moving. Its stored request
                // continues; disappearance/replacement withdraws queued work.
                guard requested != nil else { return }
                attached = true; begin()
            }
            .onChange(of: closing) {
                // A row whose close is over, or was called off, is parked or drawn at rest
                // from now on. Left folded, it stayed hidden when Core Animation, which asks
                // nothing of this row, was the one to unfold it.
                guard !closing, requested == nil, let geometry, geometry.closing else { return }
                geometry.start.withdraw(geometry.id)
                // The geometry stays: dropping it would rebuild the row a park keeps warm.
                Motion.instant { requestID = nil; progress = 1 }
            }
            .onChange(of: reduceMotion || saver.isActive) { _, reduced in
                if reduced {
                    suppressed = true
                    if let geometry, geometry.closing { finished(geometry.id) }
                }
            }
    }
    private func begin() {
        guard attached, let requested, requested.id != requestID else { return }
        let reduced = reduceMotion || saver.isActive
        // The surrounding list reverses from its current interpolated pose.
        // Keep this strip's progress too, rather than resetting it underneath
        // New Tab when an opening is interrupted by another disclosure.
        let continuesRollout = geometry.map {
            $0.headerID == requested.headerID && $0.distance == requested.distance
                && $0.clipTop == requested.clipTop
        } == true && requestID != nil && !suppressed
        if let geometry, requestID != nil, geometry.id != requested.id {
            geometry.start.withdraw(geometry.id)
        }
        Motion.instant {
            geometry = requested
            requestID = requested.id
            suppressed = reduced
            if !continuesRollout { progress = reduced || requested.closing ? 1 : 0 }
        }
        if reduced {
            Motion.instant { progress = requested.closing ? 0 : 1 }
            if requested.closing { finished(requested.id) }
            return
        }
        requested.start.enqueue(requested.id, apply: {
            guard attached, requestID == requested.id else { return }
            progress = requested.closing ? 0 : 1
        }, completed: {
            if requested.closing { finished(requested.id) }
        })
    }
}

@MainActor protocol NativeSidebarInteractionRetaining: AnyObject, Sendable {
    func setInteraction(_ active: Bool, row: String, token: UUID)
}
struct NativeSidebarInteraction: Sendable {
    let row: String
    weak var owner: (any NativeSidebarInteractionRetaining)?
    @MainActor func set(_ active: Bool, token: UUID) { owner?.setInteraction(active, row: row, token: token) }
}
private struct NativeSidebarInteractionKey: EnvironmentKey {
    static let defaultValue: NativeSidebarInteraction? = nil
}
extension EnvironmentValues {
    var nativeSidebarInteraction: NativeSidebarInteraction? {
        get { self[NativeSidebarInteractionKey.self] }
        set { self[NativeSidebarInteractionKey.self] = newValue }
    }
}
private struct NativeSidebarPresentationLifetime: ViewModifier {
    let active: Bool
    @Environment(\.nativeSidebarInteraction) private var interaction
    @State private var token = UUID()
    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, active in interaction?.set(active, token: token) }
            .onDisappear { interaction?.set(false, token: token) }
    }
}
extension View {
    /// The binding's real presentation lifetime protects the original row root,
    /// including presentations opened through keyboard or accessibility actions.
    func nativeSidebarPresented(_ active: Bool) -> some View {
        modifier(NativeSidebarPresentationLifetime(active: active))
    }
}

/// A committed native row layout, also available to native AX/order bridges.
@MainActor final class NativeSidebarRowLayoutView: NSView {
    var rowID = ""
    var generation: UInt64 = 0
    private(set) var committedGeneration: UInt64?
    private var committedBounds: NSRect?
    private weak var committedWindow: NSWindow?
    var hasCommittedCurrentBounds: Bool { committedBounds == bounds && committedWindow === window && window != nil }
    var committed: ((NativeSidebarRowLayoutView) -> Void)?
    private var callbackScheduled = false
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); setAccessibilityElement(false) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func configure(row: String, generation: UInt64, committed: @escaping (NativeSidebarRowLayoutView) -> Void) {
        self.rowID = row
        self.committed = committed
        // A kept root still carries the generation it was set with; `reissue` moved past it.
        let generation = max(generation, self.generation)
        if self.generation != generation || committedGeneration == nil {
            self.generation = generation
            committedGeneration = nil
            needsLayout = true
        }
    }
    /// The owner kept this row's root through an update; its layout commits the new one.
    func reissue(_ generation: UInt64) {
        self.generation = generation
        committedGeneration = nil
        needsLayout = true
    }
    override func layout() {
        super.layout()
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        committedGeneration = generation
        committedBounds = bounds
        committedWindow = window
        guard !callbackScheduled else { return }
        callbackScheduled = true
        // The native layout callback has committed; report outside SwiftUI layout.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.callbackScheduled = false
            self.committed?(self)
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        committedGeneration = nil
        committedBounds = nil
        committedWindow = nil
        needsLayout = true
    }
    override func setFrameSize(_ size: NSSize) {
        let changed = frame.size != size
        super.setFrameSize(size)
        if changed { committedGeneration = nil; committedBounds = nil; needsLayout = true }
    }
}
private struct NativeSidebarRowLayoutAnchor: NSViewRepresentable {
    let row: String
    let generation: UInt64
    let committed: (NativeSidebarRowLayoutView) -> Void
    func makeNSView(context: Context) -> NativeSidebarRowLayoutView { NativeSidebarRowLayoutView(frame: .zero) }
    func updateNSView(_ view: NativeSidebarRowLayoutView, context: Context) {
        view.configure(row: row, generation: generation, committed: committed)
    }
}

private struct NativeSidebarPlacedSlot<Content: View>: View {
    let slot: NativeSidebarOwnedSlot
    /// Core Animation carries the owner whole: its rows land at their new places at once,
    /// while rows that come or go still fade where they are.
    let carried: Bool
    let placement: Animation?
    let finished: (UUID) -> Void
    let content: Content
    var body: some View {
        let inert = slot.parked || slot.rollout?.closing == true
        let still = carried || slot.parked || slot.arriving
        // A strip Core Animation carries is drawn at rest here; only an owner whose rows
        // move unequally still rolls its strip in SwiftUI.
        SidebarFolderRolloutRow(geometry: slot.rollout?.native == true ? nil : slot.rollout,
                                closing: slot.rollout?.closing == true, finished: finished) { content }
            // Modifiers, never a branch: a parked row must keep its identity to stay warm.
            // It goes at once: a row a fold hides without rolling was out of view, and fading
            // on its way to its rest it was drawn over the rows of the rolling strip.
            .animation(slot.parked ? nil : placement) { $0.opacity(slot.parked ? 0 : 1) }
            // Not `.disabled`: flipping it re-merged every environment writer in the row,
            // about 12 ms of each folder toggle. Keys refuse a parked row instead: it is never
            // among its navigation's rows (`NativeSidebarNavigation.admits`).
            .allowsHitTesting(!inert)
            .accessibilityHidden(inert)
            // Parked rows rest beneath the section's first row, inert under the live row there.
            // Core Animation already carries this owner's layer from where it was drawn; a
            // SwiftUI slide of the same offset on top doubled every reorder's travel. The
            // offset refuses to interpolate, and is not animated at all: an animation it
            // ignored still updated every row of the owner each frame, about 300 ms of main
            // thread per folder toggle. An unscoped transaction would also stop the fades.
            .animation(still ? nil : placement) {
                $0.modifier(NativeSidebarSlotOffset(y: slot.parked ? 0 : CGFloat(slot.index) * (Look.rowHeight + Look.rowGap),
                                                    animates: !still))
            }
    }
}

/// A slot's place in its owner, which slides only when SwiftUI is the one moving it.
private struct NativeSidebarSlotOffset: GeometryEffect {
    var y: CGFloat
    let animates: Bool
    nonisolated var animatableData: CGFloat {
        get { y }
        set { if animates { y = newValue } }
    }
    nonisolated func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 0, y: y))
    }
}

/// The section's inherited environment, shared by every cached root it owns. A change
/// that is only environment (the command bar disabling the sidebar, a theme) reaches the
/// rows through this, without replacing a root or rebuilding its rows.
@MainActor @Observable final class NativeSidebarInheritedEnvironment {
    // Copied value by value (see `NativeSidebarRowEnvironment`): a stored live
    // EnvironmentValues already answers with the new appearance, so compare against
    // what was actually sent.
    var values = NativeSidebarRowEnvironment()

    func matches(_ next: NativeSidebarRowEnvironment) -> Bool {
        values.isEnabled == next.isEnabled && NativeSidebarPublicEnvironment.sameRowValues(next, values)
    }
}

/// The one reader of the shared environment, so a change to it re-evaluates no row builder.
private struct NativeSidebarInheritedEnvironmentReader: ViewModifier {
    let inherited: NativeSidebarInheritedEnvironment
    func body(content: Content) -> some View { content.nativeSidebarPublicEnvironment(inherited.values) }
}

private struct NativeSidebarBatchRoot<Content: View>: View {
    let slots: [NativeSidebarOwnedSlot]
    /// Rows hidden by a collapse, kept warm; never placed, sized, hit or announced.
    var parked: [NativeSidebarOwnedSlot] = []
    let total: Int
    let generation: UInt64
    let inherited: NativeSidebarInheritedEnvironment
    /// How SwiftUI animates this owner's rows as they change slots, arrive and leave: nil
    /// when the update is immediate. Captured per structural update.
    let placement: Animation?
    /// Whether Core Animation carries the owner whole, so SwiftUI only fades its rows.
    var carried = false
    let viewport: SidebarRowsViewport
    let navigation: NativeSidebarNavigation
    weak var interactionOwner: (any NativeSidebarInteractionRetaining)?
    let committed: (NativeSidebarRowLayoutView) -> Void
    let finishedClosing: (String, UUID) -> Void
    let content: (SidebarRows.Row, Int, Int) -> Content
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(slots + parked) { slot in
                NativeSidebarPlacedSlot(slot: slot, carried: carried, placement: placement, finished: { finishedClosing(slot.id, $0) },
                                        content: slotContent(slot))
                    .environment(\.bufferedSidebarFocus, BufferedSidebarFocus(row: slot.id, viewport: viewport))
                    .environment(\.nativeSidebarNavigationRow, NativeSidebarNavigationRow(row: slot.id, navigation: navigation))
                    .environment(\.nativeSidebarInteraction, NativeSidebarInteraction(row: slot.id, owner: interactionOwner))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(NativeSidebarInheritedEnvironmentReader(inherited: inherited))
        // Apply the incoming structural transaction only when placement changes.
        // Replaying it on every later descendant update would impose stale motion
        // policy on hover, disclosure and control feedback inside the cached root.
        .animation(placement, value: slots.map(\.id))
        .animation(placement, value: slots.map(\.index))
        .drawnActive()
    }
    private func slotContent(_ slot: NativeSidebarOwnedSlot) -> some View {
        content(slot.row, slot.index, total)
            .frame(maxWidth: .infinity)
            .frame(height: Look.rowHeight)
            .background(NativeSidebarRowLayoutAnchor(row: slot.id, generation: generation, committed: committed))
            // A slot only ever moves and clips its row whole. As one group that is one
            // placement, instead of every view and control inside the row placed again.
            // The slot's clip then bounds the row's native views as well, so the part
            // of a row still masked beneath its header takes no hits.
            .geometryGroup()
    }
}

/// Scroll views live-scrolling. Each scroll tick re-renders SwiftUI's scroll
/// view, and every row host then relaid out and re-ran its hover hit test: most of each
/// frame. A host already drawn at its size holds that until the scroll ends, as browsers
/// leave hover where it was; a host given new rows or reattached still draws at once.
@MainActor enum NativeSidebarLiveScroll {
    private final class Weak { weak var scroll: NSScrollView?; init(_ scroll: NSScrollView) { self.scroll = scroll } }
    /// Weak: a window closed mid-momentum never posts the end.
    private static var scrolling: [Weak] = []
    private static var observers: [NSObjectProtocol] = []
    static func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for (name, on) in [(NSScrollView.willStartLiveScrollNotification, true), (NSScrollView.didEndLiveScrollNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { note in
                nonisolated(unsafe) let object = note.object  // posted on the main thread
                MainActor.assumeIsolated {
                    guard let scroll = object as? NSScrollView else { return }
                    scrolling.removeAll { $0.scroll == nil || $0.scroll === scroll }
                    if on { scrolling.append(Weak(scroll)) } else { release() }
                }
            })
        }
    }

    private final class Held { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
    private static var held: [Held] = []
    /// True when `view`'s relayout waits for the scroll to end.
    // ponytail: a row whose title, selection or state changes mid-scroll shows it when the
    // scroll ends, as does a fresh root's second layout pass; release on input if that shows.
    static func hold(_ view: NSView, laidOut: Bool) -> Bool {
        guard laidOut, scrolls(view) else { return false }
        if !held.contains(where: { $0.view === view }) { held.append(Held(view)) }
        return true
    }
    static func scrolls(_ view: NSView) -> Bool {
        guard !scrolling.isEmpty, let scroll = view.enclosingScrollView, scroll.window != nil else { return false }
        return scrolling.contains { $0.scroll === scroll }
    }
    /// Windows whose drag area waits for a scroll to end.
    private static let heldDragMargins = NSHashTable<VaneWindow>.weakObjects()
    /// True when `window`'s drag area waits for the list scrolling in it. Asked every frame.
    static func holdDragMargins(of window: VaneWindow) -> Bool {
        guard !scrolling.isEmpty, scrolling.contains(where: { $0.scroll?.window === window }) else { return false }
        heldDragMargins.add(window)
        return true
    }
    /// Hover hit tests while the list moves under the pointer; never a click or drag.
    static func skipsHitTest(_ view: NSView) -> Bool {
        // A held button is a click or a drag, whose drop target must stay.
        guard scrolls(view), NSEvent.pressedMouseButtons == 0 else { return false }
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
             .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .pressure: return false
        default: return true
        }
    }
    /// A scroll view leaving its window mid-momentum may never post the end.
    static func forget(_ scroll: NSScrollView) {
        guard scrolling.contains(where: { $0.scroll === scroll }) else { return }
        scrolling.removeAll { $0.scroll == nil || $0.scroll === scroll }
        release()
    }
    /// A Space or Library swipe that claims a gesture the list had already begun swallows the
    /// rest of it, so the list never posts its end: hover stayed off until something else did.
    static func end(in window: NSWindow?) {
        guard let window, scrolling.contains(where: { $0.scroll?.window === window }) else { return }
        scrolling.removeAll { $0.scroll == nil || $0.scroll?.window === window }
        release()
    }
    private static func release() {
        let views = held.compactMap(\.view)
        held.removeAll()
        views.forEach { $0.needsLayout = true }
        guard heldDragMargins.count > 0 else { return }
        let windows = heldDragMargins.allObjects
        heldDragMargins.removeAllObjects()
        // After this turn: a scroll view may be leaving its window right now. A window still
        // scrolling another list is held again.
        DispatchQueue.main.async { windows.forEach { $0.resetDragMarginsIfNeeded() } }
    }
}

/// Immutable ownership can produce interleaved roots after a reorder. Empty
/// slots are not controls and must pass pointer/drop hits to the actual row root.
@MainActor private final class NativeSidebarBatchHostingView<Content: View>: NSHostingView<NativeSidebarBatchRoot<Content>> {
    private final class WeakRow {
        weak var view: NativeSidebarRowLayoutView?
        package init(_ view: NativeSidebarRowLayoutView) { self.view = view }
    }
    private var rowAnchors: [String: WeakRow] = [:]
    private var rollingHeaders: [String: String] = [:]
    private var occupiedRows: [String: NSRect] = [:]
    var revealEdge: ((String) -> CGFloat?)?
    /// No stale-size relayout inside a buffered window commit; see `BufferedResizeLayout`.
    override var needsLayout: Bool {
        get { super.needsLayout }
        set { if !newValue || !(BufferedResizeLayout.hold(self) || NativeSidebarLiveScroll.hold(self, laidOut: laidOutSize == bounds.size)) { super.needsLayout = newValue } }
    }
    private var laidOutSize: NSSize?
    /// New rows or a reattachment must draw even mid-scroll.
    func needsFreshLayout() { laidOutSize = nil; needsLayout = true }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); laidOutSize = nil }
    override func layout() {
        if BufferedResizeLayout.hold(self) || NativeSidebarLiveScroll.hold(self, laidOut: laidOutSize == bounds.size) { return }
        super.layout()
        laidOutSize = bounds.size
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A carrier back in view may hold changes it missed while detached.
        laidOutSize = nil
        if window == nil, let scroll = enclosingScrollView { NativeSidebarLiveScroll.forget(scroll) }
        if window != nil, NativeSidebarLiveScroll.scrolls(self) { needsLayout = true }
        NativeSidebarLiveScroll.install()
    }
    func reissue(_ generation: UInt64) {
        for row in rowAnchors.values { row.view?.reissue(generation) }
    }
    func record(_ anchor: NativeSidebarRowLayoutView) {
        guard occupiedRows[anchor.rowID] != nil else { return }
        rowAnchors[anchor.rowID] = WeakRow(anchor)
    }
    func occupy(_ slots: [NativeSidebarOwnedSlot], width: CGFloat) {
        occupiedRows = Dictionary(uniqueKeysWithValues: slots.filter { $0.rollout?.closing != true }.map {
            ($0.id, NSRect(x: 0, y: CGFloat($0.index) * (Look.rowHeight + Look.rowGap),
                          width: width, height: Look.rowHeight))
        })
        rowAnchors = rowAnchors.filter { occupiedRows[$0.key] != nil }
        rollingHeaders = rollingHeaders.filter { occupiedRows[$0.key] != nil }
        for slot in slots {
            if let rollout = slot.rollout { rollingHeaders[slot.id] = rollout.headerID }
        }
    }
    /// A disabled section has nothing to focus. Answer that from the environment the
    /// root already carries: asking SwiftUI makes it update this owner's whole graph,
    /// once per owner, for every responder change while the sidebar is covered.
    override var acceptsFirstResponder: Bool {
        // …and under an open Library or a hidden sidebar, which are not disabled.
        if !rootView.inherited.values.isEnabled || LibrarySidebarCover.hidesSidebar(in: window) { return false }
        return super.acceptsFirstResponder
    }
    /// Keyboard navigation hands a row its focus directly, without asking first.
    override func becomeFirstResponder() -> Bool {
        if LibrarySidebarCover.hidesSidebar(in: window) { return false }
        return super.becomeFirstResponder()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Under the Library the rows stay enabled (see `LibrarySidebarCover`); nothing
        // there may be hovered or hit. Nor hovered while
        // the list scrolls under the pointer.
        if LibrarySidebarCover.hidesSidebar(in: window) || NativeSidebarLiveScroll.skipsHitTest(self) { return nil }
        let local = convert(point, from: superview)
        // Destinations and reveal edges are the section's; during a disclosure the
        // carrier may present this owner some way from the section's origin.
        let placed = superview?.superview.map { convert(local, to: $0) } ?? local
        let travelled = placed.y - local.y
        // A rollout can carry a child across another eight-row owner's slots.
        // Read the cached native anchors, without scanning the hosting tree.
        let accepts = occupiedRows.contains { id, destination in
            guard let anchor = rowAnchors[id]?.view, anchor.window === window else {
                return rollingHeaders[id] == nil && destination.contains(placed)
            }
            let actual = convert(anchor.bounds.intersection(anchor.visibleRect), from: anchor)
            if let header = rollingHeaders[id] {
                if abs(actual.minY + travelled - destination.minY) < 0.5 {
                    rollingHeaders.removeValue(forKey: id)
                } else {
                    guard let edge = revealEdge?(header), placed.y >= edge else { return false }
                }
            }
            return actual.contains(local)
        }
        guard accepts else { return nil }
        return super.hitTest(point)
    }
}

/// Places one owner in the section without asking SwiftUI to place its rows again. The
/// frame is what the owner may paint and the bounds origin where the owner rests; Core
/// Animation carries the owner's own layer from where it was drawn to that rest.
@MainActor final class NativeSidebarBatchCarrier: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); setAccessibilityElement(false) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    // Owners overlap across the whole section. Only a row may accept a hit.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
    /// `offset` is the owner's origin and `edge` the reveal edge it is clipped at, both
    /// in the section. With neither, this is the owner's own resting frame.
    func place(_ owner: NSView, size: NSSize, offset: CGFloat = 0, edge: CGFloat? = nil) {
        let top = edge ?? offset
        // Below the edge nothing is cut: resting adornments may overhang the last slot.
        let height = edge == nil ? size.height : size.height + Look.rowHeight + max(0, offset - top)
        let target = NSRect(x: 0, y: top, width: size.width, height: height)
        if frame != target { frame = target }
        let origin = NSPoint(x: 0, y: top - offset)
        if bounds.origin != origin { setBoundsOrigin(origin) }
        if clipsToBounds != (edge != nil) { clipsToBounds = edge != nil }
        // The owner's height only bounds where its rows take hits: SwiftUI places them by
        // offset. A hosting view resized inside an animated update springs its root to the
        // new size, laying every row out again each frame, so it only grows, in steps.
        var hostSize = size
        hostSize.height = owner.frame.height >= size.height ? owner.frame.height
            : pow(2, (log2(max(size.height, 1024))).rounded(.up))
        if owner.frame.size != hostSize || owner.frame.origin != .zero { owner.frame = NSRect(origin: .zero, size: hostSize) }
        if owner.superview !== self { addSubview(owner) }
    }
}

@MainActor private final class NativeBatchClipObservation: NSObject {
    private let changed: () -> Void
    init(clip: NSClipView, changed: @escaping () -> Void) {
        self.changed = changed
        super.init()
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: clip)
    }
    @objc private func boundsChanged(_ note: Notification) { changed() }
    deinit { NotificationCenter.default.removeObserver(self) }
}

/// Own the local monitor independently of native dismantling. AppKit teardown
/// normally calls detach; a naturally released owner also removes its exact token.
private final class NativeBatchMouseObservation {
    private final class Token: @unchecked Sendable {
        let value: Any
        package init(_ value: Any) { self.value = value }
    }
    private var token: Token?
    @MainActor package init(changed: @escaping @MainActor (NSEvent) -> Void) {
        token = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                           .leftMouseUp, .rightMouseUp, .otherMouseUp]) { event in
            MainActor.assumeIsolated { changed(event) }
            return event
        }.map(Token.init)
    }
    @MainActor func detach() {
        if let token { NSEvent.removeMonitor(token.value) }
        token = nil
    }
    deinit {
        guard let token else { return }
        // A final reference can be released from outside the main actor. The
        // opaque token stays alive until AppKit removes it on the main queue.
        DispatchQueue.main.async { NSEvent.removeMonitor(token.value) }
    }
}

@MainActor private final class NativeBatchMenuObservation: NSObject {
    private let changed: (NSMenu, Bool) -> Void
    init(changed: @escaping (NSMenu, Bool) -> Void) {
        self.changed = changed
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(began), name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(ended), name: NSMenu.didEndTrackingNotification, object: nil)
    }
    @objc private func began(_ note: Notification) { if let menu = note.object as? NSMenu { changed(menu, true) } }
    @objc private func ended(_ note: Notification) { if let menu = note.object as? NSMenu { changed(menu, false) } }
    deinit { NotificationCenter.default.removeObserver(self) }
}

@MainActor final class NativeCachedSidebarBatchesView<Content: View>: NSView, NativeSidebarInteractionRetaining, SidebarWarmOwnerRetaining {
    private typealias Root = NativeSidebarBatchRoot<Content>
    private final class Entry {
        let host: NativeSidebarBatchHostingView<Content>
        var generation: UInt64
        let carrier: NativeSidebarBatchCarrier
        /// Where the owner rests in the section: zero, or above its header while a folded
        /// strip waits to be released.
        var offset: CGFloat = 0
        /// The reveal edge its rolling strip is clipped at, in the section.
        var edge: CGFloat?
        /// The motion that last moved it, so a finished motion releases only its own clip.
        var motion: UInt64 = 0
        /// Its in-flight Core Animation keys, removed when the owner is reset.
        var animationKeys: [String] = []
        /// Whether Core Animation carries it, until that motion settles. Later updates in
        /// the meantime must not hand its rows back to a SwiftUI slide still running.
        var carried = false
        /// What its root captured, when a later update capturing the same may keep it.
        var kept: Kept?
        /// Slots its rows moved, all alike, since the root captured them. The carrier is
        /// offset by as much instead of setting the root again.
        var drift = 0
        let key: UUID
        package init(key: UUID, host: NativeSidebarBatchHostingView<Content>, generation: UInt64,
             carrier: NativeSidebarBatchCarrier) {
            self.key = key; self.host = host; self.generation = generation; self.carrier = carrier
        }
    }
    private final class WeakAnchor {
        weak var value: NativeSidebarRowLayoutView?
        package init(_ value: NativeSidebarRowLayoutView) { self.value = value }
    }
    // Bound inactive native graphs across sections.
    private struct InactiveOwners {
        let entries: [UUID: Entry]
        let ownership: [String: UUID]
        let budget: UUID
        /// What the kept roots captured, so a return finds them current and keeps them.
        let visit: Visit
    }
    private struct Visit {
        let id: UUID
        let lease: InteractionLease?
        let viewport: SidebarRowsViewport
        let navigation: NativeSidebarNavigation
        let environment: NativeSidebarInheritedEnvironment
    }
    /// What a root captures beyond its rows' places. Rows' builders read only their row
    /// and `contentKey`; see `NativeSidebarContentStability`.
    struct Kept: Equatable {
        package struct Slot: Equatable {
            let entry: Pins.Entry
            let depth: Int
            let tab: ObjectIdentifier?
            let index: Int
            let parked: Bool
        }
        let slots: [Slot]
        let parked: [String]
        let content: [GitHub.Row?]
        let visit: UUID
        /// How many slots every row moved to be `now`, when that is all that differs.
        func shift(to now: Kept) -> Int? {
            guard parked == now.parked, content == now.content, visit == now.visit,
                  slots.count == now.slots.count, let first = slots.first, let next = now.slots.first else {
                return slots.isEmpty && self == now ? 0 : nil
            }
            let shift = next.index - first.index
            for (old, new) in zip(slots, now.slots) {
                guard new.index - old.index == shift, old.entry == new.entry, old.depth == new.depth,
                      old.tab == new.tab, old.parked == new.parked else { return nil }
            }
            return shift
        }
    }
    /// Nil when the rows' builder reads more than its row: then every update sets the root.
    private var contentKey: [GitHub.Row?]?
    private weak var supplyingStore: TabStore?
    private var ownerObservations: [AnyCancellable] = []
    private var visitMayBeArchived = true
    private var ownerVisible = false
    private var inactiveOwners: [SidebarNativeReadinessScope: InactiveOwners] = [:]
    private var inactiveOrder: [SidebarNativeReadinessScope] = []
    private var activeScope: SidebarNativeReadinessScope?
    private var configuredScope = false
    private final class InteractionLease: NativeSidebarInteractionRetaining {
        weak var owner: NativeCachedSidebarBatchesView?
        let visit: UUID
        package init(owner: NativeCachedSidebarBatchesView, visit: UUID) { self.owner = owner; self.visit = visit }
        func setInteraction(_ active: Bool, row: String, token: UUID) {
            guard let owner, owner.visit == visit else { return }
            owner.setInteraction(active, row: row, token: token)
        }
    }
    private var visit = UUID()
    private var interactionLease: InteractionLease?
    private var cache: [UUID: Entry] = [:]
    private var mounted = Set<UUID>()
    private var ownership: [String: UUID] = [:]
    private var groups: [UUID: [NativeSidebarOwnedSlot]] = [:]
    /// Per owner, the rows a collapse hid from it. Opening a folder used to rebuild every
    /// row it showed from scratch, about 10–15 ms each on the main thread, which dropped the
    /// first frames of the unfold. Kept apart from `groups` so nothing that sizes, places,
    /// hits or counts an owner's rows ever sees them; see `parkHiddenRows`.
    private var parked: [UUID: [NativeSidebarOwnedSlot]] = [:]
    /// Rows under the section's collapsed folders, never yet shown. See `prewarmNext`.
    private var foldedRows: [SidebarRows.Row] = []
    private var prewarmScheduled = false
    private var rows: [SidebarRows.Row] = []
    private var authorizedRowIDs: Set<String> = []
    private var rowIndexByID: [String: Int] = [:]
    private var anchors: [String: WeakAnchor] = [:]
    private var content: ((SidebarRows.Row, Int, Int) -> Content)?
    private var inherited = NativeSidebarRowEnvironment()
    private var sharedEnvironment = NativeSidebarInheritedEnvironment()
    /// The list motion of the structural update being applied, or nil when it is immediate.
    private var motion: NativeSidebarFlip?
    /// Every list motion this section has played; the last one owns the section's clip.
    private var motionCount: UInt64 = 0
    private var maskedMotion: UInt64?
    /// The last motion whose end has been reached.
    private var settledMotion: UInt64 = 0
    /// How SwiftUI animates each owner's rows in the current update.
    private var placements: [UUID: Animation] = [:]
    /// Owners Core Animation carries whole in the current update.
    private var carriedOwners = Set<UUID>()
    /// Per fold in the current motion, by the header's new index: how much less the rows
    /// below travel than the rows it hides. Its strip only rolls the rows that were in
    /// view; what follows rises the same distance, so it stays joined to the strip.
    private var foldExcess: [(header: Int, excess: CGFloat)] = []
    /// When the latest running motion comes to rest, in `CACurrentMediaTime`.
    private var motionEnd: CFTimeInterval = 0
    private var rowWindow = NativeSidebarResidentWindow()
    private var generation: UInt64 = 0
    private var geometryRevision: UInt64 = 0
    private var readiness: SidebarNativeReadinessCoordinator.Ticket?
    private var readinessSection: String?
    private var readinessRowIDs: [String] = []
    private var needsReconcile = true
    private var reconciling = false
    private var reconcileAgain = false
    private var previousWidth: CGFloat = -1
    private var previousVisible: CGRect?
    private var sampledGeometryRevision: UInt64?
    private weak var clip: NSClipView?
    private var observation: NativeBatchClipObservation?
    private var focusObservation: AnyCancellable?
    private var viewport = SidebarRowsViewport()
    private var navigation = NativeSidebarNavigation()
    private let pendingNavigationToken = UUID()
    private(set) var focusedRows: Set<String> = []
    private var requestedProtection: Set<String> = []
    /// Model rows behind an authentication folder, from the current shape. A hidden
    /// row's own copy carries the parent it had when last shown, so it cannot tell.
    private var lockedRowIDs: Set<String> = []
    private var interactions: [UUID: String] = [:]
    private var pressedRows: Set<String> = []
    private var menuRows: [ObjectIdentifier: Set<String>] = [:]
    private var menuObservation: NativeBatchMenuObservation?
    private var mouseObservation: NativeBatchMouseObservation?
    /// Injectable population boundary for adversarial readiness tests.
    var geometryScheduler: (@escaping @MainActor () -> Void) -> Void = { work in
        DispatchQueue.main.async { work() }
    }
    private var scheduled = false
    private var disposed = false
    private(set) var accessibilityRowsExpanded = false
    fileprivate(set) var batchCounts = NativeCachedSidebarBatchCounts()
    // Opt-in owner-level diagnostics; no per-node instrumentation in shipping.
    var recordsProtectionTreeScans = false
    private var pitch: CGFloat { Look.rowHeight + Look.rowGap }
    private var sectionHeight: CGFloat { max(0, CGFloat(rows.count) * pitch - Look.rowGap) }
    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { navigation.accessibilityChildren() }
    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        navigation.accessibilityChildrenInNavigationOrder()
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: sectionHeight) }

    /// Every source is intersected with current authorized visible rows. A stale
    /// interaction never resurrects a locked, collapsed or deleted control.
    var protectedRows: Set<String> {
        var result = requestedProtection.union(focusedRows).union(interactions.values).union(pressedRows)
        for source in menuRows.values { result.formUnion(source) }
        if let responder = window?.firstResponder {
            for group in mounted {
                guard let entry = cache[group], entry.host.window === window else { continue }
                recordProtectionScan(group, entry: entry)
                if Self.containsResponder(entry.host, responder: responder) {
                    result.formUnion(groups[group, default: []].map(\.id))
                }
            }
        }
        for group in mounted {
            guard let entry = cache[group], entry.host.window === window else { continue }
            recordProtectionScan(group, entry: entry)
            if Self.containsHighlightedControl(entry.host) {
                result.formUnion(groups[group, default: []].map(\.id))
            }
        }
        if !rows.isEmpty { result.formUnion([rows[0].id, rows[rows.count - 1].id]) }
        for row in focusedRows {
            guard let index = rowIndexByID[row] else { continue }
            if index > 0 { result.insert(rows[index - 1].id) }
            if index + 1 < rows.count { result.insert(rows[index + 1].id) }
        }
        return result.intersection(authorizedRowIDs)
    }
    private func recordProtectionScan(_ group: UUID, entry: Entry) {
        guard recordsProtectionTreeScans else { return }
        batchCounts.protectionOwnerTreeScans += 1
        if !mounted.contains(group) || entry.host.window !== window {
            batchCounts.detachedProtectionOwnerTreeScans += 1
        }
    }
    private static func containsHighlightedControl(_ view: NSView) -> Bool {
        if let control = view as? NSControl, control.cell?.isHighlighted == true { return true }
        return view.subviews.contains(where: containsHighlightedControl)
    }
    private static func containsResponder(_ view: NSView, responder: NSResponder) -> Bool {
        if view === responder { return true }
        if let field = view as? NSTextField, field.currentEditor() === responder { return true }
        return view.subviews.contains { containsResponder($0, responder: responder) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        observeViewport()
        menuObservation = NativeBatchMenuObservation { [weak self] menu, active in
            guard let self else { return }
            let key = ObjectIdentifier(menu)
            if active {
                var source = self.pressedRows
                for ancestor in self.menuRows.values { source.formUnion(ancestor) }
                self.menuRows[key] = source
            } else { self.menuRows.removeValue(forKey: key) }
            self.needsReconcile = true
            self.scheduleGeometry()
        }
        mouseObservation = NativeBatchMouseObservation { [weak self] event in self?.receiveMouse(event) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func observeViewport() {
        focusObservation = viewport.$focusedRows.sink { [weak self] value in
            guard let self else { return }
            self.focusedRows = value
            self.needsReconcile = true
            self.reconcileLastGeometry()
        }
    }

    private func observeOwner(_ store: TabStore?) {
        guard supplyingStore !== store else { return }
        revokeInactiveOwners()
        ownerObservations.removeAll()
        supplyingStore = store
        ownerVisible = store?.profileVisible == true
        // A different owner cannot inherit any authority from the previous visit.
        visitMayBeArchived = false
        guard let store else { return }
        ownerObservations = [
            store.sidebarRowsProtectionRevoked.sink { [weak self] in self?.revokeInactiveOwners() },
            store.$profileVisible.dropFirst().sink { [weak self] visible in
                guard let self else { return }
                self.ownerVisible = visible
                if !visible { self.revokeInactiveOwners() }
            }
        ]
    }

    func discardInactiveOwners(in scope: SidebarNativeReadinessScope) {
        if let retained = inactiveOwners.removeValue(forKey: scope) {
            for entry in retained.entries.values { entry.carrier.removeFromSuperview() }
            retained.visit.navigation.detach()
            SidebarWarmOwnerBudget.release(retained.budget)
            batchCounts.inactiveScopeEvictions += 1
        }
        inactiveOrder.removeAll { $0 == scope }
    }

    func revokeInactiveOwners() {
        visitMayBeArchived = false
        for retained in inactiveOwners.values {
            for entry in retained.entries.values { entry.carrier.removeFromSuperview() }
            retained.visit.navigation.detach()
            SidebarWarmOwnerBudget.release(retained.budget)
        }
        inactiveOwners.removeAll()
        inactiveOrder.removeAll()
        // Authentication can change beneath an already-collapsed outer folder
        // without changing the section's visible IDs. Revoke its old visuals at
        // the protection signal, before another configure can carry them forward.
        // That includes every parked row: a locked folder's rows stay unbuilt.
        let hadParked = Set(parked.keys)
        parked.removeAll()
        for key in Set(groups.keys).union(hadParked) {
            let slots = groups[key] ?? []
            guard hadParked.contains(key) || slots.contains(where: { $0.rollout?.closing == true }) else { continue }
            let remaining = slots.filter { $0.rollout?.closing != true }
            groups[key] = remaining
            if let entry = cache[key] {
                resetMotion(entry)
                setRoot(entry, slots: remaining, animate: false)
            }
            needsReconcile = true
        }
        reconcileLastGeometry()
    }

    private func mayRetain(_ scope: SidebarNativeReadinessScope?) -> Bool {
        guard let store = supplyingStore, let scope else { return false }
        return ownerVisible && store.profileVisible && scope.storeID == ObjectIdentifier(store)
            && scope.surfaceID == nil && scope.spaceID != nil && !SidebarWarmOwnerBudget.underPressure
    }

    private func changeScope(_ next: SidebarNativeReadinessScope?) {
        if !configuredScope {
            visitMayBeArchived = mayRetain(next)
            interactionLease = InteractionLease(owner: self, visit: visit)
        }
        defer { activeScope = next; configuredScope = true }
        guard configuredScope, activeScope != next else { return }
        // Consume the destination before reserving outgoing capacity. Otherwise
        // the outgoing visit can evict the graph this very configure will reuse.
        let arriving: InactiveOwners?
        if let next, mayRetain(next), let retained = inactiveOwners.removeValue(forKey: next) {
            arriving = retained
            SidebarWarmOwnerBudget.release(retained.budget)
            inactiveOrder.removeAll { $0 == next }
        } else { arriving = nil }
        SidebarNativeReadinessCoordinator.shared.unregister(readiness)
        readiness = nil
        sampledGeometryRevision = nil
        var retainedKeys: Set<UUID> = []
        if visitMayBeArchived, let previous = activeScope, mayRetain(previous) {
            // Retain only mounted owners, never every graph visited while scrolling.
            // Five eight-row roots per Space, three inactive Spaces per section.
            let keep = Set(mounted.sorted {
                (groups[$0]?.first?.index ?? .max) < (groups[$1]?.first?.index ?? .max)
            }.prefix(5))
            let entries = cache.filter { keep.contains($0.key) }
            if let store = supplyingStore,
               let budget = SidebarWarmOwnerBudget.retain(self, scope: previous, graphs: entries.count, store: store) {
                inactiveOwners[previous] = InactiveOwners(entries: entries,
                    ownership: ownership.filter { entries[$0.value] != nil }, budget: budget,
                    visit: Visit(id: visit, lease: interactionLease, viewport: viewport,
                                 navigation: navigation, environment: sharedEnvironment))
                retainedKeys = Set(entries.keys)
                inactiveOrder.removeAll { $0 == previous }
                inactiveOrder.append(previous)
            }
        }
        // Kept owners stay in the window, hidden: taking them out and back rebuilt every
        // row's anchors, about 30 ms of each return to the Space. Moving them to a still
        // parking view instead cost about as much again on each move.
        if let window, let responder = window.firstResponder as? NSView,
           retainedKeys.contains(where: { cache[$0].map { responder.isDescendant(of: $0.carrier) } ?? false }) {
            window.makeFirstResponder(nil)
        }
        for entry in cache.values {
            if retainedKeys.contains(entry.key) { entry.carrier.isHidden = true } else { entry.carrier.removeFromSuperview() }
        }
        // A visit is never left, or found, mid-motion.
        for entry in cache.values { resetMotion(entry) }
        releaseMask()
        motionEnd = 0
        NativeSidebarFlipFollowers.cancel(around: self)
        cache.removeAll(); mounted.removeAll(); groups.removeAll(); parked.removeAll(); ownership.removeAll(); anchors.removeAll()
        interactions.removeAll(); pressedRows.removeAll(); menuRows.removeAll(); requestedProtection.removeAll()
        focusObservation = nil
        // A kept visit's navigation keeps its rows' controls for when it is back.
        if retainedKeys.isEmpty { navigation.detach() } else { navigation.suspend() }
        if let back = arriving?.visit {
            // The kept roots captured these; restoring them lets an unchanged root stay.
            visit = back.id
            interactionLease = back.lease
            viewport = back.viewport
            navigation = back.navigation
            sharedEnvironment = back.environment
            // `configure` then writes the box only if the rows' environment moved on since.
            inherited = back.environment.values
        } else {
            // Parked roots keep the old box, frozen; a drag or theme change here must not
            // invalidate other Spaces' rows.
            let fresh = NativeSidebarInheritedEnvironment()
            fresh.values = sharedEnvironment.values
            sharedEnvironment = fresh
            visit = UUID()
            interactionLease = InteractionLease(owner: self, visit: visit)
            navigation = NativeSidebarNavigation()
            viewport = SidebarRowsViewport()
        }
        focusedRows.removeAll()
        accessibilityRowsExpanded = false
        observeViewport()
        visitMayBeArchived = mayRetain(next)
        if let next, mayRetain(next) {
            if let retained = arriving {
                cache = retained.entries
                for entry in cache.values { resetMotion(entry) }
                ownership = retained.ownership
                batchCounts.inactiveScopeHits += 1
            } else { batchCounts.inactiveScopeMisses += 1 }
        }
        while inactiveOrder.count > 3 {
            discardInactiveOwners(in: inactiveOrder[0])
        }
    }

    /// How a row travels in the update being applied, in rows: an existing row's change of
    /// place, or the folder whose strip it rolls out with. Rows of one owner must share it
    /// for Core Animation to carry the owner whole.
    private enum Travel: Equatable {
        case shift(Int)
        case roll(String)
    }

    func configure(rows supplied: [SidebarRows.Row], modelIDs: Set<String>, environment: NativeSidebarRowEnvironment,
                   lockedRows: Set<String> = [], folded: [SidebarRows.Row] = [],
                   protectedRows: Set<String> = [], readinessSection: String? = nil, transaction: Transaction = Transaction(),
                   owner: TabStore? = nil, contentKey: [GitHub.Row?]? = nil,
                   content: @escaping (SidebarRows.Row, Int, Int) -> Content) {
        guard !disposed else { return }
        self.contentKey = contentKey
        batchCounts.configures += 1
        let oldHeight = sectionHeight
        let sameScope = activeScope == environment.sidebarNativeReadinessScope
        let previousOrder = rows
        let previousGroups = groups
        let previousRows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previousIndex = rowIndexByID
        observeOwner(owner)
        changeScope(environment.sidebarNativeReadinessScope)
        rows = supplied.filter { modelIDs.contains($0.id) }
        authorizedRowIDs = Set(rows.map(\.id))
        rowIndexByID = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        requestedProtection = protectedRows
        lockedRowIDs = lockedRows
        self.readinessSection = readinessSection
        readinessRowIDs = rows.map(\.id)
        // As in `refreshEnvironment`: a box write invalidates every cached root, about 7 ms
        // per folder toggle, so only a change the rows read is written.
        let rowsSeeSame = self.content != nil && sharedEnvironment.matches(environment)
        self.content = content
        inherited = environment
        if !rowsSeeSame { withTransaction(\.animation, nil) { sharedEnvironment.values = environment } }
        let reduced = environment.accessibilityReduceMotion || Motion.reduced
        let reorderedOnly = previousOrder.count == rows.count && Set(previousOrder.map(\.id)) == authorizedRowIDs
            && previousOrder.map(\.id) != rows.map(\.id)
        // The update itself is always immediate: SwiftUI lays every row out once, where it
        // ends. The list's motion is then played by Core Animation, from where each owner
        // was drawn to that rest. A reorder that names no animation still glides quickly, and
        // so does a row that a closed folder starts or stops showing.
        let named = transaction.nativeSidebarFlip ?? transaction.animation.map(NativeSidebarFlip.init(approximating:))
        let glides = named == nil && sameScope
            && (reorderedOnly || SidebarRows.movedUnderClosedFolders(from: previousOrder, to: rows))
        motion = !sameScope || transaction.disablesAnimations || reduced || window == nil ? nil
            : named ?? (glides ? NativeSidebarFlip(approximating: Look.quick) : nil)
        let animatesDisclosure = motion != nil
        generation &+= 1
        needsReconcile = true
        ownership = ownership.filter { modelIDs.contains($0.key) }
        let disclosureViewport = clip.map { convert($0.bounds, from: $0) } ?? previousVisible ?? bounds

        // Rows arriving under a folder that opens roll out beneath its header as one strip.
        var rollouts: [Int: SidebarFolderRolloutGeometry] = [:]
        // `edge`: the first index below the folder's rows that were already showing — its
        // header, or a collapsed live folder's arrivals. The strip rolls out from under it.
        var folderAncestors: [(depth: Int, index: Int, id: String, distance: CGFloat, start: NativeSidebarRolloutStart, edge: Int)] = []
        for (index, row) in rows.enumerated() {
            folderAncestors.removeAll { $0.depth >= row.visible.depth }
            let ancestor = folderAncestors.last { $0.distance > 0 }
            // A row the strip carries through the viewport rolls with it, even one that rests
            // below it: main drew every row of the strip wherever its slide passed.
            if let motion, previousRows[row.id] == nil, let ancestor,
               disclosureViewport.intersects(CGRect(x: 0, y: CGFloat(index) * pitch - ancestor.distance,
                                                    width: bounds.width, height: Look.rowHeight + ancestor.distance)) {
                rollouts[index] = SidebarFolderRolloutGeometry(distance: ancestor.distance,
                    headerID: ancestor.id, animation: motion.animation,
                    clipTop: CGFloat(ancestor.edge - index) * pitch, start: ancestor.start)
            }
            // Clipped at the header alone, the strip rolled down over the arrivals.
            if previousRows[row.id] != nil {
                for i in folderAncestors.indices { folderAncestors[i].edge = index + 1 }
            }
            if let folder = row.visible.entry.folder {
                let opening = animatesDisclosure && !folder.collapsed
                    && previousRows[row.id]?.visible.entry.folder?.collapsed == true
                let end = opening ? rows[(index + 1)...].firstIndex {
                    $0.visible.depth <= row.visible.depth
                } ?? rows.endIndex : index + 1
                let revealedCount = rows[(index + 1)..<end].filter { previousRows[$0.id] == nil }.count
                // Hundreds of offscreen children must not keep the viewport
                // empty while the whole document rolls past the reveal edge.
                let visibleTravel = max(pitch, disclosureViewport.maxY - CGFloat(index + 1) * pitch)
                folderAncestors.append((row.visible.depth, index, row.id,
                    min(CGFloat(revealedCount) * pitch, visibleTravel),
                    NativeSidebarRolloutStart(animation: motion?.animation ?? Look.quick), index + 1))
            }
        }
        func travel(_ index: Int) -> Travel {
            guard animatesDisclosure else { return .shift(0) }
            if let rollout = rollouts[index] { return .roll(rollout.headerID) }
            return .shift(previousIndex[rows[index].id].map { $0 - index } ?? 0)
        }
        // Existing members never migrate to a new root. A new member joins an adjacent
        // non-full owner whose rows always move with it: the same parent, never past a
        // folder (a fold moves only what follows it), and the same travel right now.
        // Otherwise it starts a local owner of its own.
        var sizes: [UUID: Int] = [:]
        var travels: [UUID: Travel?] = [:]
        for group in ownership.values { sizes[group, default: 0] += 1 }
        for index in rows.indices {
            guard let group = ownership[rows[index].id] else { continue }
            let own = travel(index)
            if let known = travels[group] { if known != own { travels[group] = .some(nil) } }
            else { travels[group] = own }
        }
        func together(_ first: Int, _ second: Int) -> Bool {
            let lead = rows[first].visible.entry
            return lead.folder == nil && lead.parent == rows[second].visible.entry.parent
        }
        for index in rows.indices where ownership[rows[index].id] == nil {
            let own = travel(index)
            func joinable(_ group: UUID?) -> UUID? {
                guard let group, sizes[group, default: 0] < SidebarRowWindow.batch else { return nil }
                if let known = travels[group], known != own { return nil }
                return group
            }
            let before = index > 0 && together(index - 1, index) ? joinable(ownership[rows[index - 1].id]) : nil
            let after = index + 1 < rows.count && together(index, index + 1)
                ? joinable(ownership[rows[index + 1].id]) : nil
            let owner = before ?? after ?? UUID()
            ownership[rows[index].id] = owner
            sizes[owner, default: 0] += 1
            if travels[owner] == nil { travels[owner] = own }
        }
        groups.removeAll(keepingCapacity: true)
        for (index, row) in rows.enumerated() {
            if let owner = ownership[row.id] {
                groups[owner, default: []].append(NativeSidebarOwnedSlot(row: row, index: index, rollout: rollouts[index],
                                                                         arriving: previousRows[row.id] == nil
                        // Still folding away, it is drawn, and slides on from there.
                        && previousGroups[owner]?.contains { $0.id == row.id } != true))
            }
        }
        foldExcess.removeAll()
        if let motion {
            // Rows a fold hides roll up beneath their header before they go.
            // `edge` as above, seen the other way round: rows roll up under the last row above
            // them that stays, which is the header or a tab the closed folder keeps showing.
            var closingFolders: [(depth: Int, index: Int, id: String, distance: CGFloat, start: NativeSidebarRolloutStart, edge: Int)] = []
            for (index, row) in previousOrder.enumerated() {
                closingFolders.removeAll { $0.depth >= row.visible.depth }
                if let ancestor = closingFolders.last, !authorizedRowIDs.contains(row.id), modelIDs.contains(row.id),
                   let owner = ownership[row.id], mounted.contains(owner),
                   let previous = previousGroups[owner]?.first(where: { $0.id == row.id }),
                   previous.rollout?.closing != true,
                   // A row still unfolding is drawn on its slide, wherever it rests.
                   previous.rollout?.native == true
                    || disclosureViewport.intersects(CGRect(x: 0, y: CGFloat(index) * pitch,
                                                            width: bounds.width, height: Look.rowHeight)) {
                    let geometry = SidebarFolderRolloutGeometry(distance: ancestor.distance,
                        headerID: ancestor.id, animation: motion.animation,
                        clipTop: CGFloat(ancestor.edge - index) * pitch, start: ancestor.start, closing: true)
                    groups[owner, default: []].append(NativeSidebarOwnedSlot(row: row, index: index, rollout: geometry))
                }
                if authorizedRowIDs.contains(row.id) {
                    for i in closingFolders.indices { closingFolders[i].edge = index + 1 }
                }
                if let folder = row.visible.entry.folder, !folder.collapsed,
                   let current = rowIndexByID[row.id].map({ rows[$0] }),
                   let folded = current.visible.entry.folder, folded.collapsed,
                   folded.requiresAuthentication != true {
                    let end = previousOrder[(index + 1)...].firstIndex {
                        $0.visible.depth <= row.visible.depth
                    } ?? previousOrder.endIndex
                    let hiddenCount = previousOrder[(index + 1)..<end].filter { !authorizedRowIDs.contains($0.id) }.count
                    // Whole rows: every row the strip rolls (each one in view) ends above the
                    // reveal edge. A part of a row left below it was drawn over the row that
                    // moved up into its place, until the strip went.
                    let visibleRows = (max(pitch, disclosureViewport.maxY - CGFloat(index + 1) * pitch) / pitch).rounded(.up)
                    let distance = min(CGFloat(hiddenCount), visibleRows) * pitch
                    // Only from rest: rows still carried down by an unfold are drawn above
                    // where they were laid out, and starting them higher would lift them over
                    // the header. ponytail: an interrupted fold keeps the old overtaking.
                    if motionCount == settledMotion, let header = rowIndexByID[row.id] {
                        foldExcess.append((header, CGFloat(hiddenCount) * pitch - distance))
                    }
                    closingFolders.append((row.visible.depth, index, row.id, distance,
                        NativeSidebarRolloutStart(animation: motion.animation), index + 1))
                }
            }
        }
        // A content/environment refresh can arrive during a disclosure. Preserve the same
        // closing request while its visible layout and authority agree; a reopen,
        // deletion, lock, scope change or immediate transaction revokes it.
        let carriesMotion = sameScope && !transaction.disablesAnimations && !reduced
        if carriesMotion && motionCount != settledMotion {
            for (key, slots) in previousGroups where mounted.contains(key) {
                for slot in slots {
                    if let geometry = slot.rollout, !geometry.closing,
                       authorizedRowIDs.contains(slot.id),
                       let index = groups[key]?.firstIndex(where: { $0.id == slot.id }) {
                        groups[key]?[index].rollout = geometry
                        continue
                    }
                    guard let geometry = slot.rollout, geometry.closing, modelIDs.contains(slot.id),
                          let headerIndex = rowIndexByID[geometry.headerID],
                          let folder = rows[headerIndex].visible.entry.folder,
                          folder.collapsed, folder.requiresAuthentication != true,
                          groups[key]?.contains(where: { $0.id == slot.id }) != true else { continue }
                    groups[key, default: []].append(slot)
                }
            }
        }
        parkHiddenRows(from: previousGroups, modelIDs: modelIDs)
        foldedRows = folded
        schedulePrewarm()
        for key in Array(groups.keys) { groups[key]?.sort { $0.index < $1.index } }
        let currentOwners = Set(ownership.values)
        for key in Array(cache.keys) where !currentOwners.contains(key) {
            // As on main, an owner whose last row leaves goes at once.
            cache.removeValue(forKey: key)?.carrier.removeFromSuperview()
            parked.removeValue(forKey: key)
            mounted.remove(key)
            batchCounts.graphEvictions += 1
        }
        placements.removeAll()
        carriedOwners.removeAll()
        let moves = motion.map { plan($0, previousGroups: previousGroups) } ?? [:]
        if motion == nil && !carriesMotion {
            // An immediate update lands everything where it rests, mid-motion or not.
            for entry in cache.values { resetMotion(entry) }
            releaseMask()
            motionEnd = 0
            settledMotion = motionCount
        }
        interactions = interactions.filter { authorizedRowIDs.contains($0.value) }
        pressedRows.formIntersection(authorizedRowIDs)
        menuRows = menuRows.mapValues { $0.intersection(authorizedRowIDs) }
        anchors = anchors.filter { authorizedRowIDs.contains($0.key) }
        viewport.configure(rows: readinessRowIDs, anchor: self)
        registerReadiness(claimingCurrentSection: true)
        navigation.configure(rows: rows.map(\.id), container: self,
            prepareRow: { [weak self] row in self?.prepareNavigation(row) },
            nativeRows: { [weak self] in self?.nativeRowsInAuthoritativeOrder() ?? [] })
        // Submit authoritative membership/content updates now, including detached
        // cached roots. Only explicitly disabled closing visuals may outlive it.
        for (key, entry) in cache { update(entry, slots: groups[key, default: []], animate: mounted.contains(key)) }
        if oldHeight != sectionHeight { invalidateIntrinsicContentSize() }
        if rows.isEmpty { SidebarNativeReadinessCoordinator.shared.complete(readiness) }
        // Mounts the owners this update brings into view, so they join the motion too.
        reconcileLastGeometry()
        if let motion {
            play(motion, moves: moves, oldHeight: oldHeight, slidesFollowers: transaction.nativeSidebarFlip != nil || glides)
        }
        refreshClip()
    }

    /// How one owner travels in a list motion: carried whole from `from` points away to
    /// rest at `offset`, clipped at `edge`; or, when `uniform` is false, moved by SwiftUI.
    private struct Move {
        var uniform: Bool
        var from: CGFloat
        var offset: CGFloat
        var edge: CGFloat?
    }

    /// Decides one list motion for Core Animation. Every owner whose rows all travel alike
    /// is carried whole on its own layer, from where it was drawn to where SwiftUI is about
    /// to lay it out; a folding strip is clipped at its header's reveal edge. An owner whose
    /// rows travel unequally, or that moves while one of its rows leaves (which must fade
    /// where it was), moves them in SwiftUI instead. Either way SwiftUI fades the rows that
    /// come and go, on the same curve.
    private func plan(_ motion: NativeSidebarFlip, previousGroups: [UUID: [NativeSidebarOwnedSlot]]) -> [UUID: Move] {
        var moves: [UUID: Move] = [:]
        for (key, slots) in groups {
            let entry = cache[key]
            let previous = Dictionary((previousGroups[key] ?? []).map { ($0.id, $0.index) },
                                      uniquingKeysWith: { first, _ in first })
            let closing = slots.filter { $0.rollout?.closing == true }
            let live = slots.count - closing.count
            // A strip that only folds rests above its header, where nothing draws it.
            let offset = live == 0 ? -(closing.map { $0.rollout?.distance ?? 0 }.max() ?? 0) : 0
            var from: CGFloat?
            var edge: CGFloat?
            var uniform = closing.isEmpty || live == 0
            for slot in slots where uniform {
                let target = offset + CGFloat(slot.index) * pitch
                let start: CGFloat
                if let old = previous[slot.id] {
                    // Below a fold, from just under its strip rather than from every row it hid:
                    // rising from further, these rows overtook the strip and were drawn over it.
                    let excess = slot.rollout == nil ? foldExcess.reduce(0) { $0 + ($1.header < slot.index ? $1.excess : 0) } : 0
                    start = (entry?.offset ?? 0) + CGFloat(old) * pitch - excess
                }
                else if let rollout = slot.rollout, !rollout.closing { start = target - rollout.distance }
                else { start = target }
                let travel = start - target
                if let from, abs(from - travel) > 0.5 { uniform = false } else if from == nil { from = travel }
                if let rollout = slot.rollout {
                    let reveal = CGFloat(slot.index) * pitch + rollout.clipTop
                    if let edge, abs(edge - reveal) > 0.5 { uniform = false } else { edge = reveal }
                }
            }
            // The reveal edge clips the owner whole. A row resting above it that rolls with no
            // strip (a tab that shares its owner with a folder's row) would be cut away.
            if let edge, slots.contains(where: { $0.rollout == nil && CGFloat($0.index) * pitch < edge - 0.5 }) {
                uniform = false
            }
            if uniform, let from, abs(from) > 0.01 {
                let kept = Set(slots.map(\.id)).union((parked[key] ?? []).map(\.id))
                if previous.keys.contains(where: { !kept.contains($0) }) { uniform = false }
            }
            placements[key] = motion.animation
            entry?.carried = uniform
            if uniform {
                carriedOwners.insert(key)
                groups[key] = slots.map { var slot = $0; slot.rollout?.native = true; return slot }
                moves[key] = Move(uniform: true, from: from ?? 0, offset: offset, edge: edge)
            } else {
                // SwiftUI moves this owner's rows itself; only its carried offset is undone here.
                moves[key] = Move(uniform: false, from: entry?.offset ?? 0, offset: 0, edge: nil)
            }
        }
        return moves
    }

    /// Plays a planned list motion on the mounted owners' layers. The section is clipped to
    /// its own animated extent, and whatever the sidebar draws below it slides with it.
    private func play(_ motion: NativeSidebarFlip, moves: [UUID: Move], oldHeight: CGFloat,
                      slidesFollowers: Bool) {
        motionCount &+= 1
        let id = motionCount
        var anyRolling = false
        for (key, move) in moves {
            guard let entry = cache[key], let slots = groups[key] else { continue }
            guard mounted.contains(key) else {
                // Drawn nowhere: it rejoins at rest, never replaying this motion. It still
                // settles with it, so its rollouts are cleared.
                resetMotion(entry)
                entry.motion = id
                continue
            }
            anyRolling = anyRolling || move.edge != nil || (!move.uniform && slots.contains { $0.rollout != nil })
            let moving = entry.motion != settledMotion && !entry.animationKeys.isEmpty
            entry.offset = move.offset
            entry.edge = move.edge ?? (move.uniform && moving ? entry.edge : nil)
            entry.motion = id
            place(entry, slots: slots)
            if abs(move.from) > 0.01 { carry(entry, from: move.from, motion) }
            // A new owner draws its rows from its first frame, unfaded, as main's did: there,
            // every update that adds rows unsettles the section's disclosure sample, so even
            // an existing owner's root took no insertion animation.
        }
        let newHeight = sectionHeight
        if newHeight != oldHeight || anyRolling { maskExtent(from: oldHeight, motion, id: id) }
        if slidesFollowers, newHeight != oldHeight {
            // What follows the section rises with its last rows, not from every row a fold hid.
            let excess = foldExcess.reduce(0) { $0 + $1.excess }
            NativeSidebarFlipFollowers.slide(below: self, edge: oldHeight, from: oldHeight - newHeight,
                                             travel: oldHeight - newHeight - excess, motion)
        }
        // Settled when every motion still running has come to rest: a short one that lands
        // first must not release the clips a longer one still draws within.
        let now = CACurrentMediaTime()
        motionEnd = max(motionEnd, now + motion.duration)
        DispatchQueue.main.asyncAfter(deadline: .now() + (motionEnd - now)) { [weak self] in self?.settle(id) }
    }

    /// One owner's layer carried by Core Animation from `from` points away to its rest.
    /// Additive, so a motion that interrupts another adds to it: the owner continues from
    /// where it is drawn, at the speed it had.
    private func carry(_ entry: Entry, from: CGFloat, _ motion: NativeSidebarFlip) {
        entry.host.wantsLayer = true
        guard let layer = entry.host.layer else { return }
        let key = "vane.sidebarFlip.\(motionCount)"
        layer.add(motion.animation(keyPath: "position.y", from: from), forKey: key)
        entry.animationKeys.append(key)
    }

    /// Clips the section to its extent as that animates from `old` to the new height, so a
    /// strip capped at the viewport never paints over what follows the section.
    private func maskExtent(from old: CGFloat, _ motion: NativeSidebarFlip, id: UInt64) {
        wantsLayer = true
        guard let layer else { return }
        let mask: CALayer
        if let current = layer.mask, current.name == Self.maskName { mask = current } else {
            mask = CALayer()
            mask.name = Self.maskName
            mask.backgroundColor = NSColor.black.cgColor
            mask.anchorPoint = .zero
            let floor = CALayer()
            floor.backgroundColor = mask.backgroundColor
            floor.frame.size.height = old
            mask.addSublayer(floor)
            layer.mask = mask
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = CGRect(x: 0, y: 0, width: max(bounds.width, 1), height: sectionHeight)
        // A closing spring runs past its rest. The extent alone then cut the bottom off the
        // last row's highlight, so what shows both before and after is never clipped.
        // It only shrinks: a change that interrupts another starts from less than `old` drawn.
        if let floor = mask.sublayers?.first {
            floor.frame = CGRect(x: 0, y: 0, width: mask.frame.width, height: min(floor.frame.height, old, sectionHeight))
        }
        CATransaction.commit()
        mask.add(motion.animation(keyPath: "bounds.size.height", from: old - sectionHeight),
                 forKey: "vane.sidebarFlip.\(id)")
        maskedMotion = id
    }
    private static var maskName: String { "vane.sidebarFlip.extent" }
    private func releaseMask() {
        if layer?.mask?.name == Self.maskName { layer?.mask = nil }
        maskedMotion = nil
    }

    /// Drops an owner's carried motion: its rows are drawn at rest, unclipped, from now on.
    /// An owner with no live row keeps its folded strip hidden above its header: SwiftUI
    /// drops those rows on its next render, not this one.
    private func resetMotion(_ entry: Entry) {
        for key in entry.animationKeys { entry.host.layer?.removeAnimation(forKey: key) }
        entry.animationKeys.removeAll()
        guard entry.offset != 0 || entry.edge != nil,
              groups[entry.key]?.contains(where: { $0.rollout?.closing != true }) == true else { return }
        entry.offset = 0
        entry.edge = nil
        if let slots = groups[entry.key], mounted.contains(entry.key) { place(entry, slots: slots) }
    }

    /// The end of one list motion: folded strips go, and the reveal clips and the section's
    /// extent clip are released, unless a later motion has taken them over.
    private func settle(_ id: UInt64) {
        guard !disposed else { return }
        if id == motionCount { settledMotion = id }
        for (key, slots) in groups {
            guard let entry = cache[key], entry.motion == id else { continue }
            entry.animationKeys.removeAll()
            entry.carried = false
            let closing = slots.filter { $0.rollout?.closing == true && $0.rollout?.native == true }
            if !closing.isEmpty {
                let remaining = slots.filter { $0.rollout?.closing != true || $0.rollout?.native != true }
                groups[key] = remaining
                park(closing, in: key)
                setRoot(entry, slots: remaining, animate: false)
                // Its strip stays folded and clipped beneath the header until the next
                // motion: the root drops those rows on SwiftUI's next render, not this one.
                continue
            }
            if slots.contains(where: { $0.rollout?.native == true }) {
                groups[key] = slots.map { var slot = $0; if slot.rollout?.native == true { slot.rollout = nil }; return slot }
            }
            if entry.edge != nil {
                entry.edge = nil
                place(entry, slots: slots)
            }
        }
        // An owner created after `play` never joined this motion; once the latest
        // motion settles, its opening rollouts are stale and must not keep it mounted.
        if id == motionCount {
            for (key, slots) in groups where cache[key]?.motion != id && slots.contains(where: { $0.rollout?.native == true && $0.rollout?.closing != true }) {
                groups[key] = slots.map { var slot = $0; if slot.rollout?.native == true && slot.rollout?.closing != true { slot.rollout = nil }; return slot }
            }
        }
        if maskedMotion == id { releaseMask() }
        needsReconcile = true
        reconcileLastGeometry()
    }

    /// An update that changed only the inherited environment: hand it to every cached root
    /// through the shared box instead of replacing them. False when it must configure.
    func refreshEnvironment(_ environment: NativeSidebarRowEnvironment) -> Bool {
        guard !disposed, content != nil,
              environment.sidebarNativeReadinessScope == inherited.sidebarNativeReadinessScope,
              environment.sidebarNativeReadinessOwnerID == inherited.sidebarNativeReadinessOwnerID,
              environment.accessibilityReduceMotion == inherited.accessibilityReduceMotion else { return false }
        // Most updates here change nothing the rows read: a slide landing or a sibling's
        // state changes keys the rows never see. Handing every cached root such an
        // update cost 20–30 ms with a few hundred tabs.
        let unchanged = sharedEnvironment.matches(environment)
        inherited = environment
        if unchanged { return true }
        // As a replaced root took it: no animation of its own.
        withTransaction(\.animation, nil) { sharedEnvironment.values = environment }
        return true
    }
    func nativeRowsInAuthoritativeOrder() -> [(String, NSView)] {
        // An explicit native query may have just laid out newly expanded owners.
        // Read already-committed native anchors immediately; their coalesced
        // readiness callback need not have run yet. No layout is forced here.
        func collect(_ view: NSView) {
            if let anchor = view as? NativeSidebarRowLayoutView,
               anchor.window === window, anchor.committedGeneration == generation,
               anchor.hasCommittedCurrentBounds { anchors[anchor.rowID] = WeakAnchor(anchor) }
            for child in view.subviews { collect(child) }
        }
        for key in mounted { if let host = cache[key]?.host { collect(host) } }
        return rows.compactMap { row in
            guard let anchor = anchors[row.id]?.value, anchor.window === window,
                  anchor.committedGeneration == generation, anchor.hasCommittedCurrentBounds else { return nil }
            return (row.id, anchor)
        }
    }
    private func prepareNavigation(_ row: String?) {
        guard !disposed else { return }
        if let row, authorizedRowIDs.contains(row) {
            interactions[pendingNavigationToken] = row
        } else { interactions.removeValue(forKey: pendingNavigationToken) }
        needsReconcile = true
        // Keep the original destination root alive before a deferred FocusState
        // request. Navigation releases only after real focus acknowledgement.
        reconcileLastGeometry()
        scheduleGeometry()
    }
    func setInteraction(_ active: Bool, row: String, token: UUID) {
        guard !disposed else { return }
        if active { interactions[token] = row } else { interactions.removeValue(forKey: token) }
        needsReconcile = true
        // Presentation bindings can change during a SwiftUI transaction. Native
        // attachment is coalesced, but authoritative row content never is.
        scheduleGeometry()
    }
    private func receiveMouse(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard event.window === window else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), pitch > 0 else { return }
            let index = Int(floor(point.y / pitch))
            if rows.indices.contains(index), point.y - CGFloat(index) * pitch <= Look.rowHeight {
                pressedRows.insert(rows[index].id)
            }
        default:
            // Let the receiving native control finish its mouse-up action before
            // releasing its owner, including presentation bindings it may set.
            DispatchQueue.main.async { [weak self] in
                self?.pressedRows.removeAll()
                self?.needsReconcile = true
                self?.scheduleGeometry()
            }
        }
    }

    func reconcile(visible: CGRect) {
        guard !disposed, content != nil else { return }
        guard !reconciling else {
            reconcileAgain = true
            scheduleGeometry()
            return
        }
        reconciling = true
        defer {
            reconciling = false
            if reconcileAgain {
                reconcileAgain = false
                needsReconcile = true
                scheduleGeometry()
            }
        }
        previousVisible = visible
        sampledGeometryRevision = geometryRevision
        if let clip { viewport.receive(count: rows.count, visible: visible, clip: clip) }
        let changed = rowWindow.update(count: rows.count, visible: visible, pitch: pitch)
        guard changed || needsReconcile || previousWidth != bounds.width else { checkReadiness(); return }
        if changed { batchCounts.rangeChanges += 1 }
        let lower = min(rows.count, rowWindow.range.lowerBound)
        let range = lower..<min(rows.count, max(lower, rowWindow.range.upperBound))
        let protected = protectedRows
        var wanted = Set<UUID>()
        if accessibilityRowsExpanded {
            wanted = Set(groups.keys)
        } else {
            // Resident selection touches the viewport and explicit keepalives,
            // independent of the total cached/document population.
            for index in range {
                if let owner = ownership[rows[index].id] { wanted.insert(owner) }
            }
            for row in protected {
                if let owner = ownership[row] { wanted.insert(owner) }
            }
        }
        // Closing controls have lost model authority. Keep only their already
        // mounted owners until the visual strip has passed beneath its header.
        for key in mounted where groups[key]?.contains(where: { $0.rollout?.closing == true }) == true {
            wanted.insert(key)
        }
        // A strip still unfolding draws every row its slide carries through the viewport,
        // wherever those rows rest; settling drops their rollouts, and with them this.
        for (key, slots) in groups where slots.contains(where: { $0.rollout.map { $0.native && !$0.closing } == true }) {
            wanted.insert(key)
        }
        let wantedGroups = wanted.compactMap { key -> (key: UUID, value: [NativeSidebarOwnedSlot])? in
            guard let slots = groups[key], !slots.isEmpty else { return nil }
            return (key, slots)
        }.sorted { $0.value[0].index < $1.value[0].index }
        // Hidden, not removed: leaving the window flipped every row of the owner to
        // removed and back in SwiftUI, with an `onDisappear` and `onAppear` for each of its
        // controls — about 15 ms of each folder toggle that moved rows out of view.
        for key in mounted.subtracting(wanted) {
            cache[key]?.carrier.isHidden = true
            batchCounts.graphDetaches += 1
        }
        let oldMounted = mounted
        mounted = wanted
        var previousHost: NSView?
        for (key, slots) in wantedGroups {
            let entry: Entry
            if let existing = cache[key] {
                entry = existing
                if entry.generation != generation { update(entry, slots: slots) }
                if !oldMounted.contains(key) {
                    // A detached root missed the motion's start. It rejoins at rest
                    // instead of replaying a stale one.
                    resetMotion(entry)
                    if slots.contains(where: { $0.rollout != nil && $0.rollout?.native != true }) {
                        setRoot(entry, slots: slots, animate: false)
                    }
                    batchCounts.warmGraphReattachments += 1
                }
            } else {
                let host = NativeSidebarBatchHostingView(rootView: makeRoot(slots: slots, parked: parked[key] ?? []))
                host.sizingOptions = []
                // Rows take no safe area. A host that tracks the window's recomputes its
                // whole root each time a disclosure or slide moves it within the window.
                host.safeAreaRegions = []
                WindowActivation.ignore(in: host)
                entry = Entry(key: key, host: host, generation: generation, carrier: NativeSidebarBatchCarrier(frame: .zero))
                cache[key] = entry
                batchCounts.coldGraphCreates += 1
            }
            // Every permanent owner rests at the same document origin; only a strip
            // folded beneath its header rests above it.
            place(entry, slots: slots)
            entry.host.occupy(slots, width: bounds.width)
            entry.host.revealEdge = { [weak self] header in
                guard let self else { return nil }
                guard self.authorizedRowIDs.contains(header),
                      let anchor = self.anchors[header]?.value, anchor.window === self.window else { return nil }
                return self.convert(anchor.bounds, from: anchor).maxY + Look.rowGap
            }
            entry.carrier.isHidden = false
            // Re-added only when out of order: adding a subview again takes it out of the
            // window and back, which rebuilt its rows' state as a detach does.
            let ordered: Bool = {
                guard entry.carrier.superview === self, let mine = subviews.firstIndex(of: entry.carrier) else { return false }
                guard let previousHost else { return true }
                guard let theirs = subviews.firstIndex(of: previousHost) else { return false }
                return mine > theirs
            }()
            if !ordered {
                addSubview(entry.carrier, positioned: previousHost == nil ? .below : .above, relativeTo: previousHost)
            }
            previousHost = entry.carrier
        }
        // Strips SwiftUI rolls itself start together, once every owner holding one is mounted.
        var cohorts: [ObjectIdentifier: (NativeSidebarRolloutStart, Set<UUID>)] = [:]
        for (_, slots) in wantedGroups {
            for slot in slots {
                guard let rollout = slot.rollout, !rollout.native else { continue }
                let key = ObjectIdentifier(rollout.start)
                if cohorts[key] == nil { cohorts[key] = (rollout.start, []) }
                cohorts[key]?.1.insert(rollout.id)
            }
        }
        for (_, cohort) in cohorts { cohort.0.admit(cohort.1) }
        needsReconcile = false
        previousWidth = bounds.width
        checkReadiness()
        SidebarScrollTrace.recordRowWindow(range, count: rows.count, clip: clip)
    }
    private func batchSize(for slots: [NativeSidebarOwnedSlot]) -> NSSize {
        let closingHeight = slots.filter { $0.rollout?.closing == true }
            .map { CGFloat($0.index + 1) * pitch }.max() ?? 0
        return NSSize(width: bounds.width, height: max(sectionHeight, closingHeight))
    }
    /// Place an owner where it rests, clipped at its strip's reveal edge while it rolls.
    private func place(_ entry: Entry, slots: [NativeSidebarOwnedSlot]) {
        entry.carrier.place(entry.host, size: batchSize(for: slots),
                            offset: entry.offset + CGFloat(entry.drift) * pitch, edge: entry.edge)
    }
    /// Nil for a root that plays a motion or a rollout of its own: it is always set anew.
    private func kept(_ slots: [NativeSidebarOwnedSlot], parked: [NativeSidebarOwnedSlot]) -> Kept? {
        guard let contentKey, !slots.contains(where: { $0.rollout != nil }) else { return nil }
        return Kept(slots: slots.map {
            Kept.Slot(entry: $0.row.visible.entry, depth: $0.row.visible.depth,
                      tab: $0.row.tab.map(ObjectIdentifier.init), index: $0.index, parked: $0.parked)
        }, parked: parked.map(\.id), content: contentKey, visit: visit)
    }
    private func setRoot(_ entry: Entry, slots: [NativeSidebarOwnedSlot], animate: Bool = true) {
        let placement = animate ? placements[entry.key] : nil
        let carried = animate && (carriedOwners.contains(entry.key) || entry.carried)
        entry.kept = placement == nil && !carried ? kept(slots, parked: parked[entry.key] ?? []) : nil
        entry.drift = 0
        place(entry, slots: slots)
        entry.host.rootView = makeRoot(slots: slots, parked: parked[entry.key] ?? [],
                                       placement: placement, carried: carried)
        entry.host.needsFreshLayout()
        batchCounts.rootUpdates += 1
    }
    private func makeRoot(slots: [NativeSidebarOwnedSlot], parked: [NativeSidebarOwnedSlot],
                          placement: Animation? = nil, carried: Bool = false) -> Root {
        Root(slots: slots, parked: parked, total: rows.count, generation: generation,
             inherited: sharedEnvironment, placement: placement, carried: carried,
             viewport: viewport, navigation: navigation,
             interactionOwner: (interactionLease as (any NativeSidebarInteractionRetaining)?) ?? self,
             committed: { [weak self] anchor in self?.rowDidLayout(anchor) },
             finishedClosing: { [weak self] row, request in
                 // Finish outside SwiftUI's update/disappearance callbacks.
                 DispatchQueue.main.async { [weak self] in self?.finishClosing(row: row, request: request) }
             }, content: content!)
    }

    private func update(_ entry: Entry, slots: [NativeSidebarOwnedSlot], animate: Bool = true) {
        guard entry.generation != generation else { return }
        // A root that would capture what it already holds is kept: setting it again
        // re-evaluated every row it draws, most of a Space switch's sidebar cost. So is one
        // whose rows all moved alike, as a tab opened or closed above moves them: drawn at
        // rest and carried whole, it differs from the one it would get only by its offset.
        if let kept = entry.kept, placements[entry.key] == nil || carriedOwners.contains(entry.key),
           let now = self.kept(slots, parked: parked[entry.key] ?? []), let shift = kept.shift(to: now) {
            entry.drift = shift
            place(entry, slots: slots)
            entry.host.reissue(generation)
            entry.generation = generation
            batchCounts.keptRoots += 1
            return
        }
        setRoot(entry, slots: slots, animate: animate)
        entry.generation = generation
    }
    /// Carries every hidden row forward, in its owner, once a structural update has
    /// decided which rows are shown. Only rows still in the section's model, and only in
    /// an owner that is still cached.
    private func parkHiddenRows(from previousGroups: [UUID: [NativeSidebarOwnedSlot]], modelIDs: Set<String>) {
        var candidates = parked.values.flatMap { $0 }
        parked.removeAll()
        for slots in previousGroups.values { candidates.append(contentsOf: slots) }
        // The top of a folder first: it is what an unfold shows before anything else.
        for slot in candidates.sorted(by: { $0.index < $1.index }) {
            guard let key = ownership[slot.id], cache[key] != nil, modelIDs.contains(slot.id) else { continue }
            park([slot], in: key)
        }
    }

    /// A moment after the section settles, then an owner per tenth of a second.
    private func schedulePrewarm(after delay: TimeInterval = 0.3) {
        guard !prewarmScheduled, !foldedRows.isEmpty else { return }
        prewarmScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            prewarmScheduled = false
            prewarmNext()
        }
    }

    /// Builds the rows of a collapsed folder before its first unfold, an owner at a time on
    /// an idle turn, and parks them as a fold parks the rows it hides. Built on the unfold
    /// itself they took about 140 ms of its first frame. Only within `parkedLimit`, and
    /// never a row behind authentication.
    private func prewarmNext() {
        guard !disposed, window != nil, content != nil else { return }
        guard motionCount == settledMotion, CACurrentMediaTime() >= motionEnd else { schedulePrewarm(); return }
        var room = Self.parkedLimit - parked.values.reduce(0) { $0 + $1.count }
        var slots: [NativeSidebarOwnedSlot] = []
        var parent: UUID?
        for row in foldedRows where room > 0 && slots.count < SidebarRowWindow.batch {
            guard ownership[row.id] == nil, row.visible.entry.folder == nil,
                  !lockedRowIDs.contains(row.id), let folder = row.visible.entry.parent,
                  let header = rowIndexByID[folder.uuidString],
                  rows[header].visible.entry.folder?.collapsed == true,
                  !underAuthentication(row) else { continue }
            if parent == nil { parent = folder }
            guard folder == parent else { break }
            slots.append(NativeSidebarOwnedSlot(row: row, index: header + 1 + slots.count, rollout: nil, parked: true))
            room -= 1
        }
        guard !slots.isEmpty else { return }
        let key = UUID()
        for slot in slots { ownership[slot.id] = key }
        let host = NativeSidebarBatchHostingView(rootView: makeRoot(slots: [], parked: slots))
        host.sizingOptions = []
        host.safeAreaRegions = []
        WindowActivation.ignore(in: host)
        let entry = Entry(key: key, host: host, generation: generation, carrier: NativeSidebarBatchCarrier(frame: .zero))
        cache[key] = entry
        parked[key] = slots
        place(entry, slots: [])
        addSubview(entry.carrier, positioned: .below, relativeTo: nil)
        entry.carrier.layoutSubtreeIfNeeded()
        entry.carrier.isHidden = true
        batchCounts.coldGraphCreates += 1
        schedulePrewarm(after: 0.1)
    }

    /// ponytail: one cap for the whole section, topmost rows first. A huge folder's tail
    /// is rebuilt on unfold as before, but rolls in below the viewport where it costs no frame.
    static var parkedLimit: Int { 32 }

    private func park(_ slots: [NativeSidebarOwnedSlot], in owner: UUID) {
        var kept = parked[owner] ?? []
        let live = Set(groups[owner, default: []].map(\.id))
        var total = parked.values.reduce(0) { $0 + $1.count }
        for slot in slots where total < Self.parkedLimit && !authorizedRowIDs.contains(slot.id)
            && !live.contains(slot.id) && !kept.contains(where: { $0.id == slot.id })
            && !lockedRowIDs.contains(slot.id) && !underAuthentication(slot.row) {
            kept.append(NativeSidebarOwnedSlot(row: slot.row, index: slot.index, rollout: nil, parked: true))
            total += 1
        }
        parked[owner] = kept.isEmpty ? nil : kept
    }

    /// A row in a folder that asks for authentication is never kept built behind its lock.
    /// Fails closed: a folder this section is not showing cannot be checked, so its rows
    /// are not parked either.
    private func underAuthentication(_ row: SidebarRows.Row) -> Bool {
        var parent = row.visible.entry.parent
        while let id = parent {
            guard let index = rowIndexByID[id.uuidString] else { return true }
            let folder = rows[index].visible.entry
            if folder.folder?.requiresAuthentication == true { return true }
            parent = folder.parent
        }
        return false
    }

    private func finishClosing(row: String, request: UUID) {
        guard !disposed, let owner = ownership[row], let slots = groups[owner],
              slots.contains(where: { $0.id == row && $0.rollout?.id == request && $0.rollout?.closing == true }) else { return }
        let remaining = slots.filter { $0.id != row }
        groups[owner] = remaining
        if let closed = slots.first(where: { $0.id == row }) { park([closed], in: owner) }
        if let entry = cache[owner] {
            setRoot(entry, slots: remaining, animate: false)
        }
        needsReconcile = true
        reconcileLastGeometry()
    }
    private func rowDidLayout(_ anchor: NativeSidebarRowLayoutView) {
        guard !disposed, anchor.generation == generation, anchor.committedGeneration == generation,
              authorizedRowIDs.contains(anchor.rowID) else { return }
        anchors[anchor.rowID] = WeakAnchor(anchor)
        if let owner = ownership[anchor.rowID] { cache[owner]?.host.record(anchor) }
        navigation.layoutDidCommit()
        checkReadiness()
    }
    private func registerReadiness(claimingCurrentSection: Bool = false) {
        let coordinator = SidebarNativeReadinessCoordinator.shared
        // A delayed old layout, including an empty section, has no authority once
        // removed from its current window/document. Never register it afresh.
        guard !disposed, let window, let scroll = enclosingScrollView, scroll.window === window,
              let document = scroll.documentView, self === document || isDescendant(of: document) else {
            coordinator.unregister(readiness)
            readiness = nil
            return
        }
        if readiness?.scope != inherited.sidebarNativeReadinessScope { coordinator.unregister(readiness) }
        readiness = coordinator.register(scope: inherited.sidebarNativeReadinessScope,
            section: ObjectIdentifier(self), sectionKey: readinessSection, rowIDs: readinessRowIDs,
            generation: generation, geometryRevision: geometryRevision,
            claimingCurrentSection: claimingCurrentSection,
            populationOwnerID: inherited.sidebarNativeReadinessOwnerID)
        // Empty sections have no row layouts to await. Their zero-height
        // background may never receive layout(), so complete only after this
        // registration has verified actual attachment and current ownership.
        if rows.isEmpty { coordinator.complete(readiness) }
    }
    private func geometryChanged() {
        guard !disposed else { return }
        geometryRevision &+= 1
        sampledGeometryRevision = nil
        registerReadiness()
        scheduleGeometry()
    }
    private func checkReadiness() {
        guard !disposed else { return }
        // Even a nonnil ticket may have been withdrawn between configure and this
        // layout. Idempotent refresh reuses a valid nonce and replaces a stale one.
        // Passive callbacks cannot displace a different current section owner.
        registerReadiness()
        if rows.isEmpty { SidebarNativeReadinessCoordinator.shared.complete(readiness); return }
        guard sampledGeometryRevision == geometryRevision, let window, let visible = previousVisible,
              visible.height > 0, bounds.width > 0 else { return }
        guard visible.minY.isFinite, visible.maxY.isFinite else { return }
        let firstVisible = Int(min(CGFloat(rows.count), max(0, floor(visible.minY / pitch))))
        let endVisible = Int(min(CGFloat(rows.count), max(0, ceil(visible.maxY / pitch))))
        // A short section may be wholly above the scroll viewport. Its resident
        // range is then empty; no row layout is visible or required to commit.
        if firstVisible == endVisible {
            SidebarNativeReadinessCoordinator.shared.complete(readiness)
            return
        }
        // Fail closed if a stale resident range has not yet covered this exact
        // viewport; tall viewport fallback expands the range before readiness.
        let lower = min(rows.count, max(0, rowWindow.range.lowerBound))
        let upper = min(rows.count, max(lower, rowWindow.range.upperBound))
        guard lower <= firstVisible, upper >= endVisible else { return }
        for index in lower..<upper where CGRect(x: 0, y: CGFloat(index) * pitch,
            width: bounds.width, height: Look.rowHeight).intersects(visible) {
            let row = rows[index]
            guard let owner = ownership[row.id], mounted.contains(owner),
                  let entry = cache[owner], entry.generation == generation, entry.host.window === window,
                  let anchor = anchors[row.id]?.value, anchor.window === window,
                  anchor.committedGeneration == generation, anchor.hasCommittedCurrentBounds else { return }
            let actual = anchor.convert(anchor.bounds, to: self)
            guard abs(actual.minY - CGFloat(index) * pitch) < 1, abs(actual.height - Look.rowHeight) < 1,
                  abs(actual.width - bounds.width) < 1 else { return }
        }
        SidebarNativeReadinessCoordinator.shared.complete(readiness)
    }
    private func reconcileLastGeometry() {
        if sampledGeometryRevision == geometryRevision, let visible = previousVisible { reconcile(visible: visible) }
    }
    private func refreshClip() {
        guard !disposed else { return }
        let next = window == nil ? nil : enclosingScrollView?.contentView
        if next !== clip {
            observation = nil
            clip = next
            if let next { observation = NativeBatchClipObservation(clip: next) { [weak self] in self?.geometryChanged() } }
            geometryChanged()
        }
        scheduleGeometry()
    }
    private func scheduleGeometry() {
        guard !disposed, !scheduled, clip != nil else { return }
        scheduled = true
        geometryScheduler { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard !self.disposed, let clip = self.clip, clip.bounds.height > 0, self.bounds.width > 0 else { return }
            self.reconcile(visible: self.convert(clip.bounds, from: clip))
        }
    }
    override func layout() { super.layout(); refreshClip(); checkReadiness() }
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        let changed = frame.origin != newOrigin
        super.setFrameOrigin(newOrigin)
        if changed { geometryChanged() }
    }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { geometryChanged() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Representable configure commonly precedes attachment. Actual window
        // attachment is authoritative; subsequent geometry/layout retries are not.
        if window != nil { registerReadiness(claimingCurrentSection: true) }
        refreshClip()
    }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); refreshClip() }
    func detach() {
        disposed = true
        SidebarNativeReadinessCoordinator.shared.unregister(readiness)
        readiness = nil
        observation = nil; clip = nil
        focusObservation = nil
        navigation.detach()
        menuObservation = nil
        menuRows.removeAll()
        mouseObservation?.detach()
        mouseObservation = nil
        for entry in cache.values { entry.carrier.removeFromSuperview() }
        cache.removeAll(); mounted.removeAll(); groups.removeAll(); parked.removeAll(); ownership.removeAll(); rows.removeAll(); anchors.removeAll()
        revokeInactiveOwners(); activeScope = nil
        ownerObservations.removeAll(); supplyingStore = nil
        visit = UUID(); interactionLease = nil
        interactions.removeAll(); pressedRows.removeAll(); requestedProtection.removeAll()
        readinessRowIDs.removeAll(); authorizedRowIDs.removeAll(); rowIndexByID.removeAll()
        releaseMask()
        motionEnd = 0
        motion = nil; placements.removeAll(); carriedOwners.removeAll()
        content = nil; inherited = NativeSidebarRowEnvironment()
    }
}

private struct NativeCachedSidebarBatchesBridge<Content: View>: NSViewRepresentable, Equatable {
    /// The revision stands for every structural input. Environment changes still
    /// reach `updateNSView` on their own.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.scope == rhs.scope && lhs.readinessOwnerID == rhs.readinessOwnerID
    }
    /// The Space's readiness keys, handed over directly rather than through the environment:
    /// every cached root inherits this view's environment, and a key that changes with each
    /// Space pushed a new one into every row of every retained owner on each switch.
    let scope: SidebarNativeReadinessScope?
    let readinessOwnerID: UUID?
    let rows: [SidebarRows.Row]
    let modelIDs: Set<String>
    let revision: UUID
    var lockedRows: Set<String> = []
    var folded: [SidebarRows.Row] = []
    var protectedRows: Set<String> = []
    var readinessSection: String? = nil
    var owner: TabStore? = nil
    /// What the builder reads beyond its row, when that is all; see `NativeSidebarContentStability`.
    var contentKey: [GitHub.Row?]? = nil
    let content: (SidebarRows.Row, Int, Int) -> Content
    final class Coordinator {
        var revision: UUID?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NativeCachedSidebarBatchesView<Content> { NativeCachedSidebarBatchesView(frame: .zero) }
    func updateNSView(_ view: NativeCachedSidebarBatchesView<Content>, context: Context) {
        var environment = NativeSidebarRowEnvironment(context.environment)
        environment.sidebarNativeReadinessScope = scope
        environment.sidebarNativeReadinessOwnerID = readinessOwnerID
        if context.coordinator.revision == revision {
            view.batchCounts.environmentConfigures += 1
            if view.refreshEnvironment(environment) { return }
        }
        context.coordinator.revision = revision
        view.configure(rows: rows, modelIDs: modelIDs, environment: environment, lockedRows: lockedRows,
                       folded: folded, protectedRows: protectedRows, readinessSection: readinessSection,
                       transaction: context.transaction, owner: owner, contentKey: contentKey, content: content)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeCachedSidebarBatchesView<Content>, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0,
               height: proposal.height ?? max(0, CGFloat(rows.count) * (Look.rowHeight + Look.rowGap) - Look.rowGap))
    }
    static func dismantleNSView(_ view: NativeCachedSidebarBatchesView<Content>, coordinator: Coordinator) { view.detach() }
}

/// A section's rows in native owners. The section takes its new height at once, and its
/// native view plays the list's motion in Core Animation; see `NativeSidebarFlip`.
struct NativeCachedSidebarBatchSectionRows<Content: View>: View {
    @State private var revisions = NativeSidebarStructuralRevision()
    @Environment(\.sidebarNativeReadinessOwnerID) private var readinessOwnerID
    let rows: [SidebarRows.Row]
    let modelIDs: Set<String>
    var lockedRows: Set<String> = []
    var folded: [SidebarRows.Row] = []
    var protectedRows: Set<String> = []
    var readinessSection: String? = nil
    var scope: SidebarNativeReadinessScope? = nil
    var owner: TabStore? = nil
    /// Nil reconfigures on every pass, as a caller with an arbitrary row builder needs.
    var stability: NativeSidebarContentStability? = nil
    let content: (SidebarRows.Row, Int, Int) -> Content
    var body: some View {
        let revision = revisions.revision(for: stability.map {
            NativeSidebarStructuralKey(content: $0, rowCount: rows.count, protectedRows: protectedRows,
                readinessSection: readinessSection, owner: owner.map(ObjectIdentifier.init))
        })
        return NativeCachedSidebarBatchesBridge(scope: scope, readinessOwnerID: readinessOwnerID,
            rows: rows, modelIDs: modelIDs, revision: revision,
            lockedRows: lockedRows, folded: folded, protectedRows: protectedRows, readinessSection: readinessSection, owner: owner,
            contentKey: stability?.pullRequests, content: content)
            .equatable()
            // Only the native section caches positions and hit regions at a fixed pitch.
            // Replace those caches on density changes, not the scroll view or browser. The
            // pitch differs in every interface style, Mac included.
            .id(Look.rowHeight)
            .frame(height: max(0, CGFloat(rows.count) * (Look.rowHeight + Look.rowGap) - Look.rowGap))
            .vaneMotionPolicy()
    }
}
