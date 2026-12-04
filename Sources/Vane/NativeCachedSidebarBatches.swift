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
    static let provenance = "native-row-batch-stable-owners-v2"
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
    /// Section updates SwiftUI delivered; each one resubmits every cached owner's root.
    var configures = 0
    /// Of those, updates with the same structural revision and disclosure sample:
    /// only the environment changed.
    var environmentConfigures = 0
    var rangeChanges = 0
    var protectionOwnerTreeScans = 0
    var detachedProtectionOwnerTreeScans = 0
    var inactiveScopeHits = 0
    var inactiveScopeMisses = 0
    var inactiveScopeEvictions = 0
    /// Disclosure frames an owner's rows were placed again by SwiftUI, and frames its
    /// carrier presented instead.
    var disclosureRowPlacements = 0
    var disclosureCarrierMoves = 0
    /// Interpolated disclosure samples presented, however many owners each reached.
    var disclosureUpdates = 0
}
@MainActor protocol NativeCachedSidebarBatchesReporting: AnyObject {
    var usesThreeBatchBudget: Bool { get }
    var requestedMaxGraphBudget: Int { get }
    var visibleCoverageExceedsBudget: Bool { get }
    var residentRowRange: Range<Int> { get }
    var stagingEnabled: Bool { get }
    var attachedLogicalRows: Int { get }
    var cachedLogicalRows: Int { get }
    var attachedGraphCount: Int { get }
    /// Nominal viewport plus two endpoint owners; interaction keepalives,
    /// tall viewports, AX expansion and reordered sparse owners may exceed it.
    var nominalAttachedGraphBudget: Int { get }
    var attachedGraphBudgetExceeded: Bool { get }
    var cachedGraphCount: Int { get }
    var inactiveGraphCount: Int { get }
    var batchCacheProvenance: String { get }
    var batchCounts: NativeCachedSidebarBatchCounts { get }
    /// What every cached root of the section now inherits.
    var inheritedIsEnabled: Bool { get }
    var recordsProtectionTreeScans: Bool { get set }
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
    var id: String { row.id }
}

/// Only rows whose visibility differs from the section's resting baseline enter
/// the animation vector. A large unchanged outline adds no per-frame arithmetic.
struct NativeSidebarDisclosureVisibility: VectorArithmetic {
    var rowCount: CGFloat = 0
    var changes: [String: CGFloat] = [:]
    static let zero = Self()
    func change(for row: String) -> CGFloat { changes[row, default: 0] }
    // SwiftUI runs this arithmetic several times for every animation frame. A disclosure
    // from rest has one empty operand, and the rest is done in place with one hash per row.
    static func + (lhs: Self, rhs: Self) -> Self {
        var result = lhs
        result += rhs
        return result
    }
    static func - (lhs: Self, rhs: Self) -> Self {
        var result = lhs
        result -= rhs
        return result
    }
    static func += (lhs: inout Self, rhs: Self) {
        lhs.rowCount += rhs.rowCount
        lhs.combine(rhs.changes) { $0 + $1 }
    }
    static func -= (lhs: inout Self, rhs: Self) {
        // The same IEEE results as adding the operand scaled by -1.
        lhs.rowCount -= rhs.rowCount
        lhs.combine(rhs.changes) { $0 - $1 }
    }
    /// A sum of exactly zero leaves the sparse vector, as does a zero that was never in it.
    private mutating func combine(_ other: [String: CGFloat], _ operation: (CGFloat, CGFloat) -> CGFloat) {
        guard !other.isEmpty else { return }
        // Interpolation combines a vector with a scaled copy of itself: the same rows in
        // the same storage order. Checking that is a walk; then no row is hashed at all.
        if changes.count == other.count, changes.keys.elementsEqual(other.keys) {
            var cancelled = false
            var index = changes.values.startIndex
            for delta in other.values {
                let value = operation(changes.values[index], delta)
                changes.values[index] = value
                if value == 0 { cancelled = true }
                changes.values.formIndex(after: &index)
            }
            if cancelled { changes = changes.filter { $0.value != 0 } }
            return
        }
        for (row, delta) in other {
            if let index = changes.index(forKey: row) {
                let value = operation(changes.values[index], delta)
                if value == 0 { changes.remove(at: index) }
                else { changes.values[index] = value }
            } else {
                let value = operation(0, delta)
                if value != 0 { changes[row] = value }
            }
        }
    }
    mutating func scale(by rhs: Double) {
        rowCount *= CGFloat(rhs)
        var index = changes.values.startIndex
        while index != changes.values.endIndex {
            changes.values[index] *= CGFloat(rhs)
            changes.values.formIndex(after: &index)
        }
    }
    var magnitudeSquared: Double {
        Double(rowCount * rowCount + changes.values.reduce(0) { $0 + $1 * $1 })
    }
}

struct NativeSidebarDisclosureSample: Equatable {
    let baseline: Set<String>
    let visibility: NativeSidebarDisclosureVisibility
    let isSettled: Bool
    init(baseline: Set<String>, visibility: NativeSidebarDisclosureVisibility, isSettled: Bool) {
        self.baseline = baseline
        self.isSettled = isSettled
        // SwiftUI can still supply the interrupted modifier's interpolated data
        // after an explicit immediate settlement rebased its nonanimated state.
        // A settled basis is authoritative; that old curve cannot expand it again.
        self.visibility = isSettled ? .init(rowCount: CGFloat(baseline.count)) : visibility
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.visibility == rhs.visibility && lhs.baseline == rhs.baseline && lhs.isSettled == rhs.isSettled
    }
    func progress(for row: String) -> CGFloat {
        min(1, max(0, (baseline.contains(row) ? 1 : 0) + visibility.change(for: row)))
    }
    func starting(from previous: Self?, transaction: Transaction, sameScope: Bool,
                  membershipUnchanged: Bool, reducedMotion: Bool) -> Self {
        guard sameScope, !isSettled, !transaction.disablesAnimations, !reducedMotion,
              transaction.animation != nil || membershipUnchanged,
              let previous, previous.baseline == baseline else { return self }
        // Structural layout probes carry the destination before the outer
        // extent presents its first interpolated frame. Keep the last visible
        // pose until presentDisclosure delivers that frame, but adopt the new
        // unsettled lifecycle so closing rows remain retained during motion.
        return Self(baseline: baseline, visibility: previous.visibility, isSettled: isSettled)
    }
}

private struct NativeSidebarDisclosureSampleKey: EnvironmentKey {
    static let defaultValue: NativeSidebarDisclosureSample? = nil
}
private extension EnvironmentValues {
    var nativeSidebarDisclosureSample: NativeSidebarDisclosureSample? {
        get { self[NativeSidebarDisclosureSampleKey.self] }
        set { self[NativeSidebarDisclosureSampleKey.self] = newValue }
    }
}

/// Keep the baseline stable across ordinary renders and interruptible disclosure.
/// Scope changes already cross the native bridge as immediate handoffs.
@MainActor final class NativeSidebarDisclosureBaseline: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var scope: SidebarNativeReadinessScope?
    private var captured = false
    private var target = Set<String>()
    private var scheduledRevision: UUID?
    private var completionRevision: UUID?
    private(set) var rows = Set<String>()
    private(set) var revision = UUID()
    private var needsCompletion = false
    var isSettled: Bool { !needsCompletion }
    private var targetCaptured = false
    private(set) var visibility = NativeSidebarDisclosureVisibility.zero
    func capture(_ ids: Set<String>, scope: SidebarNativeReadinessScope?) {
        if !captured || self.scope != scope {
            captured = true
            self.scope = scope
            rows = ids
            targetCaptured = false
            needsCompletion = false
            revision = UUID(); scheduledRevision = nil; completionRevision = nil
        }
        if target != ids {
            needsCompletion = targetCaptured
            revision = UUID(); target = ids; scheduledRevision = nil; completionRevision = nil
        }
        targetCaptured = true
        let changes = Dictionary(uniqueKeysWithValues: rows.symmetricDifference(target).map {
            ($0, target.contains($0) ? CGFloat(1) : CGFloat(-1))
        })
        visibility = NativeSidebarDisclosureVisibility(rowCount: CGFloat(target.count), changes: changes)
    }
    func registerCompletion(in transaction: inout Transaction) {
        guard needsCompletion else { return }
        let value = visibility
        let revision = revision
        if transaction.disablesAnimations {
            // An explicit immediate update cancels this disclosure. Its endpoint
            // does not own an animation completion, and a removed callback from
            // the interrupted curve may remain pending for that curve's lifetime.
            // Rebase outside the update, guarded by this exact target revision.
            finished(value, revision: revision)
            return
        }
        guard completionRevision != revision else { return }
        completionRevision = revision
        transaction.addAnimationCompletion(criteria: .removed) { [weak self] in
            self?.finished(value, revision: revision)
        }
    }
    private func finished(_ value: NativeSidebarDisclosureVisibility, revision: UUID) {
        guard self.revision == revision, needsCompletion, value == visibility,
              scheduledRevision != revision else { return }
        scheduledRevision = revision
        // Updating the basis during native/SwiftUI update is unsafe. At rest,
        // replace it outside that callback, with no animation and identical pose.
        DispatchQueue.main.async { [weak self] in
            _ = self?.commitSettledVisibility(value, revision: revision)
        }
    }
    private var structuralKey: NativeSidebarStructuralKey?
    private var structuralRevision = UUID()
    /// One revision per structural input. A section that cannot name its inputs
    /// gets a new one on every pass, which reconfigures the native owners.
    func structuralRevision(for key: NativeSidebarStructuralKey?) -> UUID {
        guard let key else { structuralKey = nil; return UUID() }
        if key != structuralKey { structuralKey = key; structuralRevision = UUID() }
        return structuralRevision
    }
    @discardableResult func commitSettledVisibility(_ value: NativeSidebarDisclosureVisibility, revision: UUID) -> Bool {
        guard self.revision == revision, value == visibility, needsCompletion else { return false }
        Motion.instant {
            objectWillChange.send()
            rows = target
            visibility = NativeSidebarDisclosureVisibility(rowCount: CGFloat(target.count), changes: [:])
            needsCompletion = false
            scheduledRevision = nil
        }
        return true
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

/// Prefixes are captured once per structural update. Per-frame placement touches
/// only the sparse visibility changes and the bounded set of mounted owners.
struct NativeSidebarDisclosureLayout {
    private struct Position {
        let index: Int
        let parent: String?
        let shownInBaseline: Bool
    }
    let order: [String]
    private var positions: [String: Position] = [:]
    private var baselinePrefix: [CGFloat] = [0]
    private var subtreeEnds: [String: Int] = [:]
    private var representatives: [String: String] = [:]
    let travelLimits: [String: CGFloat]
    init(order: [String], baseline: Set<String>, groups: [String: String],
         parents: [String: String] = [:], travelLimits: [String: CGFloat] = [:]) {
        self.order = order
        self.travelLimits = travelLimits
        let parents = parents.merging(groups) { actual, _ in actual }
        let ids = Set(order)
        for (index, row) in order.enumerated() {
            let parent = parents[row].flatMap { ids.contains($0) ? $0 : nil }
            positions[row] = Position(index: index, parent: parent, shownInBaseline: baseline.contains(row))
            baselinePrefix.append(baselinePrefix.last! + (baseline.contains(row) ? 1 : 0))
            if let parent {
                if representatives[parent] == nil ||
                    (baseline.contains(row) && !baseline.contains(representatives[parent]!)) {
                    representatives[parent] = row
                }
            }
            var ancestor = parent
            var visited = Set<String>()
            while let folder = ancestor, visited.insert(folder).inserted {
                subtreeEnds[folder] = index + 1
                ancestor = parents[folder]
            }
        }
    }
    func frame(visibility: NativeSidebarDisclosureVisibility) -> Frame { Frame(layout: self, visibility: visibility) }
    /// One sparse index and geometry cache is shared by every native owner for
    /// this sample. Prefix queries never rescan the changing descendant set.
    final class Frame {
        private let layout: NativeSidebarDisclosureLayout
        private let visibility: NativeSidebarDisclosureVisibility
        private let changedIndices: [Int]
        private let changedPrefix: [CGFloat]
        private var origins: [String: CGFloat] = [:]
        private var edges: [String: CGFloat] = [:]
        private var clips: [String: CGFloat] = [:]
        private(set) var indexProbes = 0
        var indexedContributionCount: Int { changedIndices.count }
        init(layout: NativeSidebarDisclosureLayout, visibility: NativeSidebarDisclosureVisibility) {
            self.layout = layout
            self.visibility = visibility
            let changes = visibility.changes.compactMap { row, delta -> (Int, CGFloat)? in
                layout.positions[row].map { ($0.index, delta) }
            }.sorted { $0.0 < $1.0 }
            changedIndices = changes.map(\.0)
            var prefix: [CGFloat] = [0]
            for (_, delta) in changes { prefix.append(prefix.last! + delta) }
            changedPrefix = prefix
        }
        private func changedPrefix(before bound: Int) -> CGFloat {
            guard bound > 0 else { return 0 }
            var lower = 0
            var upper = changedIndices.count
            while lower < upper {
                indexProbes += 1
                let middle = (lower + upper) / 2
                if changedIndices[middle] < bound { lower = middle + 1 }
                else { upper = middle }
            }
            return changedPrefix[lower]
        }
        private func sum(_ range: Range<Int>) -> CGFloat {
            layout.baselinePrefix[range.upperBound] - layout.baselinePrefix[range.lowerBound]
                + changedPrefix(before: range.upperBound) - changedPrefix(before: range.lowerBound)
        }
        private func progress(_ row: String) -> CGFloat {
            min(1, max(0, (layout.positions[row]?.shownInBaseline == true ? 1 : 0) + visibility.change(for: row)))
        }
        func position(for row: String) -> CGFloat? {
            origin(for: row, depth: 0)
        }
        private func origin(for row: String, depth: Int) -> CGFloat? {
            if let cached = origins[row] { return cached }
            guard let position = layout.positions[row], depth < 64 else { return nil }
            guard let parent = position.parent, let header = layout.positions[parent],
                  header.index < position.index,
                  let headerY = origin(for: parent, depth: depth + 1),
                  let representative = layout.representatives[parent] else {
                let value = sum(0..<position.index)
                origins[row] = value
                return value
            }
            let end = layout.subtreeEnds[parent, default: header.index + 1]
            let revealed = min(progress(parent), progress(representative))
            let headerVisibility = progress(parent)
            let fraction = headerVisibility > 0 ? revealed / headerVisibility : 0
            let prefix: CGFloat
            let extent: CGFloat
            if revealed > 0 {
                prefix = sum((header.index + 1)..<position.index) / revealed
                extent = max(0, sum((header.index + 1)..<end) / revealed)
            } else {
                // A completely folded group is masked. Its full-spacing hidden pose
                // remains defined even when both visibility factors are zero.
                prefix = CGFloat(position.index - header.index - 1)
                extent = CGFloat(end - header.index - 1)
            }
            let value = headerY + 1 + prefix - min(extent, layout.travelLimits[parent] ?? extent) * (1 - fraction)
            origins[row] = value
            return value
        }
        func revealEdge(for header: String) -> CGFloat? {
            if let cached = edges[header] { return cached }
            guard let y = position(for: header) else { return nil }
            var edge = y + 1
            var ancestor = layout.positions[header]?.parent
            var visited = Set<String>()
            while let parent = ancestor, visited.insert(parent).inserted {
                if let y = position(for: parent) { edge = max(edge, y + 1) }
                ancestor = layout.positions[parent]?.parent
            }
            edges[header] = edge
            return edge
        }
        func clipTop(for row: String) -> CGFloat? {
            if let cached = clips[row] { return cached }
            guard let parent = layout.positions[row]?.parent,
                  let edge = revealEdge(for: parent),
                  let y = position(for: row) else { return nil }
            let value = edge - y
            clips[row] = value
            return value
        }
        /// Moving an owner whole by `offset` and clipping it above `edge`, both in points.
        typealias CarrierMove = (offset: CGFloat, edge: CGFloat?)
        /// The one move that turns `rows` laid out at `rest` into this frame's pose, or nil
        /// when there is none. It exists when every row is displaced equally, every clip
        /// that differs from the resting one is at a single shared edge the resting clip
        /// already lies above, and nothing else of the owner paints above that edge.
        func carrierMove(of rows: [String], from rest: Frame, pitch: CGFloat, rowHeight: CGFloat) -> CarrierMove? {
            // A hundredth of a point: far inside a pixel, well outside float error.
            let tolerance: CGFloat = 0.01
            var offset: CGFloat?
            var edge: CGFloat?
            var highest = CGFloat.infinity
            for row in rows {
                guard let y = position(for: row), let resting = rest.position(for: row) else { return nil }
                let travel = (y - resting) * pitch
                if let offset { guard abs(offset - travel) <= tolerance else { return nil } } else { offset = travel }
                switch (clipTop(for: row), rest.clipTop(for: row)) {
                // Unclipped rows keep their adornments up to a row height outside their slot.
                case (nil, nil): highest = min(highest, y * pitch - rowHeight)
                case let (clip?, restClip?):
                    let revealed = (y + clip) * pitch
                    if abs(clip - restClip) * pitch <= tolerance { highest = min(highest, revealed) }
                    else if restClip > clip { return nil }
                    else if let edge { guard abs(edge - revealed) <= tolerance else { return nil } }
                    else { edge = revealed }
                default: return nil
                }
            }
            guard let offset else { return nil }
            if let edge, highest < edge - tolerance { return nil }
            return (offset, edge)
        }
    }
}

/// This is the sole interpolation for both the outer extent and native strips.
/// Per-row components also cover equal-height close/open swaps between folders.
///
/// Each interpolated sample is handed to the native bridge as its own value. Writing it
/// into the environment instead makes AppKit pass a changed environment to every hosting
/// root under the bridge, and every row and native control in them adopts it again on
/// every frame of the disclosure.
private struct NativeSidebarDisclosureExtent<Content: View>: View, Animatable {
    let baseline: Set<String>
    let isSettled: Bool
    var visibility: NativeSidebarDisclosureVisibility
    let content: (NativeSidebarDisclosureSample) -> Content
    nonisolated var animatableData: NativeSidebarDisclosureVisibility {
        get { visibility }
        set { visibility = newValue }
    }
    var body: some View {
        let sample = NativeSidebarDisclosureSample(baseline: baseline, visibility: visibility, isSettled: isSettled)
        return content(sample)
            .frame(height: max(0, sample.visibility.rowCount * (Look.rowHeight + Look.rowGap) - Look.rowGap))
    }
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
    init(animation: Animation) { self.animation = animation }
    func admit(_ ids: Set<UUID>) {
        guard !started else { return }
        expected = ids.subtracting(withdrawn)
        scheduleIfReady()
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
            self.started = true
            let requests = Array(self.pending.values)
            self.pending.removeAll()
            withAnimation(self.animation, completionCriteria: .removed) {
                requests.forEach { $0.apply() }
            } completion: {
                requests.forEach { $0.completed() }
            }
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

private struct SidebarSharedFolderRollout: ViewModifier {
    let clipTop: CGFloat?
    func body(content: Content) -> some View {
        content.clipShape(SidebarSharedFolderRolloutClip(top: clipTop))
    }
}
private struct SidebarSharedFolderRolloutClip: Shape {
    let top: CGFloat?
    func path(in rect: CGRect) -> Path {
        guard let top else {
            // With no rollout, leave normal row adornments outside its bounds.
            return Path(rect.insetBy(dx: -Look.rowHeight, dy: -Look.rowHeight))
        }
        return Path(CGRect(x: rect.minX, y: top, width: rect.width, height: max(0, rect.maxY - top)))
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
    let sharedProgress: CGFloat?
    let sharedClipTop: CGFloat?
    let content: Content
    let finished: (UUID) -> Void
    init(geometry: SidebarFolderRolloutGeometry?, sharedProgress: CGFloat?, sharedClipTop: CGFloat?, finished: @escaping (UUID) -> Void,
         @ViewBuilder content: () -> Content) {
        _geometry = State(initialValue: geometry)
        requested = geometry
        self.sharedProgress = sharedProgress
        self.sharedClipTop = sharedClipTop
        self.finished = finished
        self.content = content()
    }
    var body: some View {
        if let sharedProgress {
            content.modifier(SidebarSharedFolderRollout(clipTop: sharedClipTop))
                // Each sample is already interpolated by the outer section.
                // A second native-root animation would separate drawing and hits.
                .animation(nil, value: sharedProgress)
                .onChange(of: reduceMotion || saver.isActive) { _, reduced in
                    if reduced, let requested, requested.closing { finished(requested.id) }
                }
        } else {
            independentRollout
        }
    }
    private var independentRollout: some View {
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
        if self.generation != generation || committedGeneration == nil {
            self.generation = generation
            committedGeneration = nil
            needsLayout = true
        }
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

/// A native hosting boundary must honor both the caller's transaction and the
/// two motion policies before assigning its structural placement animation.
@MainActor enum NativeSidebarPlacementMotion {
    static func animation(transaction: Transaction, reduceMotion: Bool, reducedByPolicy: Bool) -> Animation? {
        transaction.disablesAnimations || reduceMotion || reducedByPolicy ? nil : (transaction.animation ?? Look.quick)
    }
}

/// The section's interpolated disclosure sample and shared frame. Each slot reads its
/// own placement here, so a frame of the curve updates only the placement of rows,
/// never their owners' roots, environments or row content.
@MainActor @Observable final class NativeSidebarDisclosurePose {
    private(set) var sample: NativeSidebarDisclosureSample?
    private(set) var frame: NativeSidebarDisclosureLayout.Frame?
    /// Changes exactly when the sampled visibility does.
    private(set) var revision = 0
    // The bridge presents from updateNSView, where SwiftUI tracks observed reads.
    // Comparing against these copies keeps it from depending on its own writes.
    @ObservationIgnored private var presentedSample: NativeSidebarDisclosureSample?
    @ObservationIgnored private var presentedFrame: NativeSidebarDisclosureLayout.Frame?
    @ObservationIgnored private var presentedRevision = 0
    /// Whether any slot has a different placement to render.
    @discardableResult func present(sample: NativeSidebarDisclosureSample?, frame: NativeSidebarDisclosureLayout.Frame?) -> Bool {
        var changed = false
        if sample?.visibility != presentedSample?.visibility {
            presentedRevision &+= 1
            revision = presentedRevision
            changed = true
        }
        if sample != presentedSample { presentedSample = sample; self.sample = sample; changed = true }
        if frame !== presentedFrame { presentedFrame = frame; self.frame = frame; changed = true }
        return changed
    }
}

private struct NativeSidebarPlacedSlot<Content: View>: View {
    let slot: NativeSidebarOwnedSlot
    let pose: NativeSidebarDisclosurePose
    let finished: (UUID) -> Void
    let content: Content
    var body: some View {
        let sample = pose.sample
        let frame = pose.frame
        let pitch = Look.rowHeight + Look.rowGap
        let inert = slot.parked || slot.rollout?.closing == true
        SidebarFolderRolloutRow(geometry: slot.rollout, sharedProgress: sample.map { $0.progress(for: slot.id) },
            sharedClipTop: frame?.clipTop(for: slot.id).map { $0 * pitch }, finished: finished) { content }
            // Modifiers, never a branch: a parked row must keep its identity to stay warm.
            .opacity(slot.parked ? 0 : 1)
            .allowsHitTesting(!inert)
            .disabled(inert)
            .accessibilityHidden(inert)
            // Parked rows rest where a fully folded closing strip does: beneath the
            // section's first row, inside its extent, inert under the live row there.
            .offset(y: slot.parked ? 0 : (frame?.position(for: slot.id) ?? CGFloat(slot.index)) * pitch)
            // This sample already owns the interpolation. Suppress the inherited
            // transaction around placement itself, not merely around the row
            // content inside the offset modifier.
            .animation(nil, value: frame == nil ? nil : pose.revision)
    }
}

/// The section's inherited environment, shared by every cached root it owns. A change
/// that is only environment (the command bar disabling the sidebar, a theme) reaches the
/// rows through this, without replacing a root or rebuilding its rows.
@MainActor @Observable final class NativeSidebarInheritedEnvironment {
    var values = EnvironmentValues()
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
    /// Captured per structural update; a change to it always takes a full configure.
    let reduceMotion: Bool
    let transaction: Transaction
    let pose: NativeSidebarDisclosurePose
    /// Whether the section's shared frame owns placement; fixed per structural update.
    let framed: Bool
    let viewport: SidebarRowsViewport
    let navigation: NativeSidebarNavigation
    weak var interactionOwner: (any NativeSidebarInteractionRetaining)?
    let committed: (NativeSidebarRowLayoutView) -> Void
    let finishedClosing: (String, UUID) -> Void
    let content: (SidebarRows.Row, Int, Int) -> Content
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(slots + parked) { slot in
                NativeSidebarPlacedSlot(slot: slot, pose: pose, finished: { finishedClosing(slot.id, $0) },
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
        .animation(placementAnimation, value: slots.map(\.id))
        .animation(placementAnimation, value: slots.map(\.index))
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
    private var placementAnimation: Animation? {
        if framed { return nil }
        return NativeSidebarPlacementMotion.animation(transaction: transaction,
            reduceMotion: reduceMotion, reducedByPolicy: Motion.reduced)
    }
}

#if DEBUG
/// What SwiftUI itself answers for a row host, for the test that holds its shortcut to it.
@MainActor protocol NativeSidebarRowHostFocusProbe { var hostedAcceptsFirstResponder: Bool { get } }
extension NativeSidebarBatchHostingView: NativeSidebarRowHostFocusProbe {
    var hostedAcceptsFirstResponder: Bool { hostedAnswer }
}
#endif
/// Immutable ownership can produce interleaved roots after a reorder. Empty
/// slots are not controls and must pass pointer/drop hits to the actual row root.
@MainActor private final class NativeSidebarBatchHostingView<Content: View>: NSHostingView<NativeSidebarBatchRoot<Content>> {
    private final class WeakRow {
        weak var view: NativeSidebarRowLayoutView?
        init(_ view: NativeSidebarRowLayoutView) { self.view = view }
    }
    private var rowAnchors: [String: WeakRow] = [:]
    private var rollingHeaders: [String: String] = [:]
    private var occupiedRows: [String: NSRect] = [:]
    var revealEdge: ((String) -> CGFloat?)?
    /// No stale-size relayout inside a buffered window commit; see `BufferedResizeLayout`.
    override var needsLayout: Bool {
        get { super.needsLayout }
        set { if !newValue || !BufferedResizeLayout.hold(self) { super.needsLayout = newValue } }
    }
    override func layout() { if !BufferedResizeLayout.hold(self) { super.layout() } }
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
        // …and under a Library still sliding over it, before that disable is applied.
        if !rootView.inherited.values.isEnabled || LibrarySidebarCover.hidesSidebar(in: window) { return false }
        return super.acceptsFirstResponder
    }
    fileprivate var hostedAnswer: Bool { super.acceptsFirstResponder }
    /// Keyboard navigation hands a row its focus directly, without asking first.
    override func becomeFirstResponder() -> Bool {
        if LibrarySidebarCover.hidesSidebar(in: window) { return false }
        return super.becomeFirstResponder()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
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

/// Presents one owner at the section's disclosure pose without asking SwiftUI to place
/// its rows again. The frame is what the owner may paint and the bounds origin how far
/// it has travelled, so one frame of the curve moves an origin and resizes nothing.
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
        if owner.frame.size != size || owner.frame.origin != .zero { owner.frame = NSRect(origin: .zero, size: size) }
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
        init(_ value: Any) { self.value = value }
    }
    private var token: Token?
    @MainActor init(changed: @escaping @MainActor (NSEvent) -> Void) {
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

@MainActor final class NativeCachedSidebarBatchesView<Content: View>: NSView, NativeCachedSidebarBatchesReporting, NativeSidebarInteractionRetaining, SidebarWarmOwnerRetaining {
    private typealias Root = NativeSidebarBatchRoot<Content>
    private final class Entry {
        let host: NativeSidebarBatchHostingView<Content>
        var generation: UInt64
        /// The disclosure placement its slots read. Only mounted owners follow the curve.
        let pose: NativeSidebarDisclosurePose
        let carrier: NativeSidebarBatchCarrier
        /// Frames for which the pointer keeps this owner's rows placed by SwiftUI.
        var pointerFrames = 0
        let key: UUID
        init(key: UUID, host: NativeSidebarBatchHostingView<Content>, generation: UInt64, pose: NativeSidebarDisclosurePose,
             carrier: NativeSidebarBatchCarrier) {
            self.key = key; self.host = host; self.generation = generation; self.pose = pose; self.carrier = carrier
        }
    }
    private final class WeakAnchor {
        weak var value: NativeSidebarRowLayoutView?
        init(_ value: NativeSidebarRowLayoutView) { self.value = value }
    }
    // Bound inactive native graphs across sections; keep a diagnostic opt-out.
    private let retainsInactiveOwners = ProcessInfo.processInfo.environment["VANE_RETAIN_INACTIVE_SPACE_ROW_OWNERS"] != "0"
    private struct InactiveOwners {
        let entries: [UUID: Entry]
        let ownership: [String: UUID]
        let budget: UUID
    }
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
        init(owner: NativeCachedSidebarBatchesView, visit: UUID) { self.owner = owner; self.visit = visit }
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
    private var rows: [SidebarRows.Row] = []
    private var authorizedRowIDs: Set<String> = []
    private var rowIndexByID: [String: Int] = [:]
    private var anchors: [String: WeakAnchor] = [:]
    private var content: ((SidebarRows.Row, Int, Int) -> Content)?
    private var inherited = EnvironmentValues()
    private var sharedEnvironment = NativeSidebarInheritedEnvironment()
    private var transaction = Transaction()
    private var disclosureSample: NativeSidebarDisclosureSample?
    private var disclosureLayout: NativeSidebarDisclosureLayout?
    private var disclosureFrame: NativeSidebarDisclosureLayout.Frame?
    /// Every row of the disclosure fully shown: the one pose SwiftUI lays an owner out
    /// at while its carrier moves and clips it through the curve.
    private var disclosureRest: NativeSidebarDisclosureLayout.Frame?
    private var disclosureRestSample: NativeSidebarDisclosureSample?
    // Diagnostic opt-out: every owner's rows placed by SwiftUI on every frame, as before carriers.
    private let movesOwnersNatively = getenv("VANE_DIAG_SWIFTUI_DISCLOSURE_PLACEMENT") == nil
    private var disclosureKnownRows: [String: SidebarRows.Row] = [:]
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
    var usesThreeBatchBudget: Bool { rowWindow.usesThreeBatchBudget }
    var requestedMaxGraphBudget: Int { rowWindow.requestedMaxGraphBudget }
    var visibleCoverageExceedsBudget: Bool { rowWindow.visibleCoverageExceedsBudget }
    var residentRowRange: Range<Int> { rowWindow.range }
    var stagingEnabled: Bool { false }
    var attachedLogicalRows: Int { mounted.reduce(0) { $0 + (groups[$1]?.count ?? 0) } }
    var cachedLogicalRows: Int { cache.keys.reduce(0) { $0 + (groups[$1]?.count ?? 0) } }
    /// Hidden rows kept warm; never counted among an owner's logical rows.
    var parkedRows: Int { parked.values.reduce(0) { $0 + $1.count } }
    var attachedGraphCount: Int { mounted.count }
    var nominalAttachedGraphBudget: Int { usesThreeBatchBudget ? requestedMaxGraphBudget + 2 : 0 }
    var attachedGraphBudgetExceeded: Bool {
        nominalAttachedGraphBudget > 0 && attachedGraphCount > nominalAttachedGraphBudget
    }
    var cachedGraphCount: Int { cache.count }
    var inactiveGraphCount: Int { inactiveOwners.values.reduce(0) { $0 + $1.entries.count } }
    var batchCacheProvenance: String { NativeCachedSidebarBatchesExperiment.provenance }
    var inheritedIsEnabled: Bool { sharedEnvironment.values.isEnabled }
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
            SidebarWarmOwnerBudget.release(retained.budget)
            batchCounts.inactiveScopeEvictions += 1
        }
        inactiveOrder.removeAll { $0 == scope }
    }

    func revokeInactiveOwners() {
        visitMayBeArchived = false
        for retained in inactiveOwners.values { SidebarWarmOwnerBudget.release(retained.budget) }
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
        guard retainsInactiveOwners else { return }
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
        for entry in cache.values { entry.carrier.removeFromSuperview() }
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
                    ownership: ownership.filter { entries[$0.value] != nil }, budget: budget)
                inactiveOrder.removeAll { $0 == previous }
                inactiveOrder.append(previous)
            }
        }
        cache.removeAll(); mounted.removeAll(); groups.removeAll(); parked.removeAll(); ownership.removeAll(); anchors.removeAll()
        // Parked roots keep the old box, frozen; a drag or theme change here must not
        // invalidate other Spaces' rows. Reactivated roots are rebuilt with this one.
        let fresh = NativeSidebarInheritedEnvironment()
        fresh.values = sharedEnvironment.values
        sharedEnvironment = fresh
        disclosureLayout = nil; disclosureFrame = nil; disclosureRest = nil; disclosureRestSample = nil
        disclosureKnownRows.removeAll()
        interactions.removeAll(); pressedRows.removeAll(); menuRows.removeAll(); requestedProtection.removeAll()
        visit = UUID()
        interactionLease = InteractionLease(owner: self, visit: visit)
        focusObservation = nil
        navigation.detach()
        navigation = NativeSidebarNavigation()
        viewport = SidebarRowsViewport()
        focusedRows.removeAll()
        accessibilityRowsExpanded = false
        observeViewport()
        visitMayBeArchived = mayRetain(next)
        if let next, mayRetain(next) {
            if let retained = arriving {
                cache = retained.entries
                ownership = retained.ownership
                batchCounts.inactiveScopeHits += 1
            } else { batchCounts.inactiveScopeMisses += 1 }
        }
        while inactiveOrder.count > 3 {
            discardInactiveOwners(in: inactiveOrder[0])
        }
    }

    func configure(rows supplied: [SidebarRows.Row], modelIDs: Set<String>, environment: EnvironmentValues,
                   lockedRows: Set<String> = [],
                   protectedRows: Set<String> = [], readinessSection: String? = nil, transaction: Transaction = Transaction(),
                   owner: TabStore? = nil,
                   content: @escaping (SidebarRows.Row, Int, Int) -> Content) {
        guard !disposed else { return }
        batchCounts.configures += 1
        let oldHeight = sectionHeight
        let sameScope = activeScope == environment.sidebarNativeReadinessScope
        let previousOrder = rows
        let previousGroups = groups
        let previousRows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if retainsInactiveOwners { observeOwner(owner) }
        changeScope(environment.sidebarNativeReadinessScope)
        if !sameScope { disclosureKnownRows.removeAll() }
        disclosureKnownRows = disclosureKnownRows.filter { modelIDs.contains($0.key) }
        for row in previousOrder + supplied where modelIDs.contains(row.id) { disclosureKnownRows[row.id] = row }
        rows = supplied.filter { modelIDs.contains($0.id) }
        authorizedRowIDs = Set(rows.map(\.id))
        rowIndexByID = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        requestedProtection = protectedRows
        lockedRowIDs = lockedRows
        self.readinessSection = readinessSection
        readinessRowIDs = rows.map(\.id)
        self.content = content
        inherited = environment
        withTransaction(\.animation, nil) { sharedEnvironment.values = environment }
        self.transaction = transaction
        disclosureSample = environment.nativeSidebarDisclosureSample?.starting(from: disclosureSample,
            transaction: transaction, sameScope: sameScope,
            membershipUnchanged: previousOrder.map(\.id) == rows.map(\.id),
            reducedMotion: environment.accessibilityReduceMotion || Motion.reduced)
        generation &+= 1
        needsReconcile = true
        ownership = ownership.filter { modelIDs.contains($0.key) }
        var sizes: [UUID: Int] = [:]
        for group in ownership.values { sizes[group, default: 0] += 1 }
        // Existing members never migrate to a new root. New members join an
        // adjacent non-full owner, otherwise create a local owner of their own.
        for index in rows.indices where ownership[rows[index].id] == nil {
            let before = index > 0 ? ownership[rows[index - 1].id] : nil
            let after = rows[(index + 1)...].first.flatMap { ownership[$0.id] }
            let adjacent = [before, after].compactMap { $0 }.first { sizes[$0, default: 0] < SidebarRowWindow.batch }
            let owner = adjacent ?? UUID()
            ownership[rows[index].id] = owner
            sizes[owner, default: 0] += 1
        }
        groups.removeAll(keepingCapacity: true)
        var folderAncestors: [(depth: Int, index: Int, id: String, distance: CGFloat, start: NativeSidebarRolloutStart)] = []
        let disclosureViewport = clip.map { convert($0.bounds, from: $0) } ?? previousVisible ?? bounds
        let animatesDisclosure = sameScope && transaction.animation != nil && !transaction.disablesAnimations
            && !environment.accessibilityReduceMotion && !Motion.reduced
        for (index, row) in rows.enumerated() {
            folderAncestors.removeAll { $0.depth >= row.visible.depth }
            let ancestor = folderAncestors.last { $0.distance > 0 }
            let visible = disclosureViewport.intersects(CGRect(x: 0, y: CGFloat(index) * pitch,
                                                               width: bounds.width, height: Look.rowHeight))
            let rollout = animatesDisclosure && visible && previousRows[row.id] == nil
                ? ancestor.map { SidebarFolderRolloutGeometry(distance: $0.distance,
                    headerID: $0.id, animation: transaction.animation!,
                    clipTop: CGFloat($0.index + 1 - index) * pitch, start: $0.start) } : nil
            if let owner = ownership[row.id] {
                groups[owner, default: []].append(NativeSidebarOwnedSlot(row: row, index: index, rollout: rollout))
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
                    NativeSidebarRolloutStart(animation: transaction.animation ?? Look.quick)))
            }
        }
        if animatesDisclosure {
            var closingFolders: [(depth: Int, index: Int, id: String, distance: CGFloat, start: NativeSidebarRolloutStart)] = []
            for (index, row) in previousOrder.enumerated() {
                closingFolders.removeAll { $0.depth >= row.visible.depth }
                if let ancestor = closingFolders.last, !authorizedRowIDs.contains(row.id), modelIDs.contains(row.id),
                   let owner = ownership[row.id], mounted.contains(owner),
                   previousGroups[owner]?.contains(where: { $0.id == row.id && $0.rollout?.closing != true }) == true,
                   disclosureViewport.intersects(CGRect(x: 0, y: CGFloat(index) * pitch,
                                                       width: bounds.width, height: Look.rowHeight)) {
                    let geometry = SidebarFolderRolloutGeometry(distance: ancestor.distance,
                        headerID: ancestor.id, animation: transaction.animation!,
                        clipTop: CGFloat(ancestor.index + 1 - index) * pitch, start: ancestor.start, closing: true)
                    groups[owner, default: []].append(NativeSidebarOwnedSlot(row: row, index: index, rollout: geometry))
                }
                if let folder = row.visible.entry.folder, !folder.collapsed,
                   let current = rowIndexByID[row.id].map({ rows[$0] }),
                   let folded = current.visible.entry.folder, folded.collapsed,
                   folded.requiresAuthentication != true {
                    let end = previousOrder[(index + 1)...].firstIndex {
                        $0.visible.depth <= row.visible.depth
                    } ?? previousOrder.endIndex
                    let hiddenCount = previousOrder[(index + 1)..<end].filter { !authorizedRowIDs.contains($0.id) }.count
                    let visibleTravel = max(pitch, disclosureViewport.maxY - CGFloat(index + 1) * pitch)
                    closingFolders.append((row.visible.depth, index, row.id,
                        min(CGFloat(hiddenCount) * pitch, visibleTravel),
                        NativeSidebarRolloutStart(animation: transaction.animation!)))
                }
            }
        }
        // A content/environment refresh can arrive during disclosure. Preserve
        // the same closing request while its visible layout and authority agree;
        // a reopen, deletion, lock, scope change or immediate transaction revokes it.
        // Shared rows finish only through the guarded outer completion/rebase.
        // A nonnil shared sample persists at rest, so it alone cannot keep old
        // closing controls alive after that completion.
        if sameScope && !transaction.disablesAnimations && !environment.accessibilityReduceMotion && !Motion.reduced,
           (disclosureSample.map { !$0.isSettled } ?? (previousOrder.map(\.id) == rows.map(\.id))) {
            for (key, slots) in previousGroups where mounted.contains(key) {
                for slot in slots {
                    if let geometry = slot.rollout, !geometry.closing, (disclosureSample?.progress(for: slot.id) ?? 1) < 1,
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
        for key in Array(groups.keys) { groups[key]?.sort { $0.index < $1.index } }
        updateDisclosureLayout(previousOrder: disclosureLayout?.order ?? previousOrder.map(\.id))
        clipsToBounds = clipsDisclosure
        let currentOwners = Set(ownership.values)
        for key in Array(cache.keys) where !currentOwners.contains(key) {
            cache.removeValue(forKey: key)?.carrier.removeFromSuperview()
            parked.removeValue(forKey: key)
            mounted.remove(key)
            batchCounts.graphEvictions += 1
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
        reconcileLastGeometry()
        refreshClip()
    }

    /// An update that changed only the inherited environment: hand it to every cached root
    /// through the shared box instead of replacing them. False when it must configure.
    func refreshEnvironment(_ environment: EnvironmentValues) -> Bool {
        guard !disposed, content != nil,
              environment.sidebarNativeReadinessScope == inherited.sidebarNativeReadinessScope,
              environment.sidebarNativeReadinessOwnerID == inherited.sidebarNativeReadinessOwnerID,
              environment.accessibilityReduceMotion == inherited.accessibilityReduceMotion else { return false }
        inherited = environment
        // As a replaced root took it: no animation of its own.
        withTransaction(\.animation, nil) { sharedEnvironment.values = environment }
        return true
    }

    func setAccessibilityRowsExpanded(_ value: Bool = true) {
        guard !disposed, accessibilityRowsExpanded != value else { return }
        accessibilityRowsExpanded = value
        needsReconcile = true
        // Explicit AX demand realizes the same owners immediately, including a
        // first query before the ordinary population callback has sampled bounds.
        if let clip, bounds.width > 0, clip.bounds.height > 0 {
            reconcile(visible: convert(clip.bounds, from: clip))
        } else {
            reconcileLastGeometry()
            scheduleGeometry()
        }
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
        let wantedGroups = wanted.compactMap { key -> (key: UUID, value: [NativeSidebarOwnedSlot])? in
            guard let slots = groups[key], !slots.isEmpty else { return nil }
            return (key, slots)
        }.sorted { $0.value[0].index < $1.value[0].index }
        for key in mounted.subtracting(wanted) {
            cache[key]?.carrier.removeFromSuperview()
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
                    // Detached roots do not receive frame samples. Rejoin the
                    // section's current pose instead of replaying a stale one.
                    if disclosureSample != nil && (disclosureLayout != nil || slots.contains(where: { $0.rollout != nil })) {
                        setRoot(entry, slots: slots, animate: false)
                    }
                    batchCounts.warmGraphReattachments += 1
                }
            } else {
                let pose = NativeSidebarDisclosurePose()
                let host = NativeSidebarBatchHostingView(rootView: makeRoot(slots: slots, parked: parked[key] ?? [], pose: pose))
                host.sizingOptions = []
                entry = Entry(key: key, host: host, generation: generation, pose: pose, carrier: NativeSidebarBatchCarrier(frame: .zero))
                cache[key] = entry
                batchCounts.coldGraphCreates += 1
            }
            // Every permanent owner uses the same document origin. Structural
            // movement is wholly inside SwiftUI; an immediate native-parent jump
            // must never cancel or double a child's animated absolute offset.
            // Only a disclosure's shared pose may be presented by the carrier.
            place(entry, slots: slots)
            entry.host.occupy(slots, width: bounds.width)
            entry.host.revealEdge = { [weak self] header in
                guard let self else { return nil }
                if let edge = self.disclosureFrame?.revealEdge(for: header) { return edge * self.pitch }
                guard self.authorizedRowIDs.contains(header),
                      let anchor = self.anchors[header]?.value, anchor.window === self.window else { return nil }
                return self.convert(anchor.bounds, from: anchor).maxY + Look.rowGap
            }
            if entry.carrier.superview !== self || needsReconcile {
                addSubview(entry.carrier, positioned: previousHost == nil ? .below : .above, relativeTo: previousHost)
            }
            previousHost = entry.carrier
        }
        if disclosureSample == nil {
            var cohorts: [ObjectIdentifier: (NativeSidebarRolloutStart, Set<UUID>)] = [:]
            for (_, slots) in wantedGroups {
                for slot in slots {
                    guard let rollout = slot.rollout else { continue }
                    let key = ObjectIdentifier(rollout.start)
                    if cohorts[key] == nil { cohorts[key] = (rollout.start, []) }
                    cohorts[key]?.1.insert(rollout.id)
                }
            }
            for (_, cohort) in cohorts { cohort.0.admit(cohort.1) }
        }
        needsReconcile = false
        previousWidth = bounds.width
        checkReadiness()
        SidebarScrollTrace.recordRowWindow(range, count: rows.count, clip: clip)
    }
    private func batchSize(for slots: [NativeSidebarOwnedSlot], rest: NativeSidebarDisclosureLayout.Frame?) -> NSSize {
        let closingHeight = slots.filter { $0.rollout?.closing == true }
            .map { CGFloat($0.index + 1) * pitch }.max() ?? 0
        if let rest {
            // The rows stay at their resting slots inside the owner; the carrier moves it.
            let restingHeight = slots.compactMap { rest.position(for: $0.id) }.max().map { ($0 + 1) * pitch } ?? 0
            return NSSize(width: bounds.width, height: max(sectionHeight, closingHeight, restingHeight))
        }
        // A nested close can put still-authorized rows below the final section
        // height. NSHostingView rejects hits outside its own bounds even while
        // its unclipped descendants paint inside the larger animated section.
        // Use the same shared sample for the native owner's hit bounds too.
        let presentedHeight = disclosureFrame == nil ? 0
            : max(0, (disclosureSample?.visibility.rowCount ?? 0) * pitch - Look.rowGap)
        return NSSize(width: bounds.width, height: max(sectionHeight, closingHeight, presentedHeight))
    }
    /// The carrier's placement for this frame, or nil while SwiftUI must place the rows.
    private func carrierMove(_ entry: Entry, slots: [NativeSidebarOwnedSlot]) -> NativeSidebarDisclosureLayout.Frame.CarrierMove? {
        guard movesOwnersNatively, let frame = disclosureFrame, let rest = disclosureRest else { return nil }
        // SwiftUI resolves hover again as rows pass beneath a still pointer. Keep that for
        // the owner the pointer is over, and for the frame after it leaves.
        if let pointer = window.map({ convert($0.mouseLocationOutsideOfEventStream, from: nil) }),
           pointer.x >= 0, pointer.x <= bounds.width, slots.contains(where: { slot in
               guard let y = frame.position(for: slot.id) else { return false }
               let top = y * pitch
               return pointer.y >= top + max(0, frame.clipTop(for: slot.id) ?? 0) * pitch - Look.rowGap
                   && pointer.y <= top + Look.rowHeight + Look.rowGap
           }) { entry.pointerFrames = 2 }
        guard entry.pointerFrames == 0 else { return nil }
        return frame.carrierMove(of: slots.map(\.id), from: rest, pitch: pitch, rowHeight: Look.rowHeight)
    }
    /// Present an owner at the section's current pose. Returns whether SwiftUI has rows to place.
    @discardableResult private func place(_ entry: Entry, slots: [NativeSidebarOwnedSlot]) -> Bool {
        if let move = carrierMove(entry, slots: slots) {
            // SwiftUI snaps a placed row to the pixel grid and clips relative to it; match both.
            let scale = window?.backingScaleFactor ?? 2
            let offset = (move.offset * scale).rounded() / scale
            entry.carrier.place(entry.host, size: batchSize(for: slots, rest: disclosureRest), offset: offset,
                                edge: move.edge.map { offset + $0 - move.offset })
            return pose(entry, sample: disclosureRestSample, frame: disclosureRest)
        }
        entry.carrier.place(entry.host, size: batchSize(for: slots, rest: nil))
        return pose(entry, sample: disclosureSample, frame: disclosureFrame)
    }
    private func pose(_ entry: Entry, sample: NativeSidebarDisclosureSample?,
                      frame: NativeSidebarDisclosureLayout.Frame?) -> Bool {
        guard entry.pose.present(sample: sample, frame: frame) else { return false }
        // The owner renders in this layout pass, on the same frame as the extent.
        entry.host.needsLayout = true
        return true
    }
    private func setRoot(_ entry: Entry, slots: [NativeSidebarOwnedSlot], animate: Bool = true) {
        place(entry, slots: slots)
        entry.host.rootView = makeRoot(slots: slots, parked: parked[entry.key] ?? [], animate: animate, pose: entry.pose)
        batchCounts.rootUpdates += 1
    }
    private func makeRoot(slots: [NativeSidebarOwnedSlot], parked: [NativeSidebarOwnedSlot],
                          animate: Bool = true, pose: NativeSidebarDisclosurePose) -> Root {
        var placementTransaction = transaction
        if !animate {
            // Cached, detached owners absorb authoritative structural updates
            // immediately. Reattachment during scrolling must not replay motion
            // from an earlier model transaction.
            placementTransaction.animation = nil
            placementTransaction.disablesAnimations = true
        }
        return Root(slots: slots, parked: parked, total: rows.count, generation: generation,
             inherited: sharedEnvironment, reduceMotion: inherited.accessibilityReduceMotion,
             transaction: placementTransaction, pose: pose,
             framed: disclosureFrame != nil, viewport: viewport, navigation: navigation,
             interactionOwner: (interactionLease as (any NativeSidebarInteractionRetaining)?) ?? self,
             committed: { [weak self] anchor in self?.rowDidLayout(anchor) },
             finishedClosing: { [weak self] row, request in
                 // Finish outside SwiftUI's update/disappearance callbacks.
                 DispatchQueue.main.async { [weak self] in self?.finishClosing(row: row, request: request) }
             }, content: content!)
    }
    private func updateDisclosureLayout(previousOrder: [String]) {
        disclosureRest = nil; disclosureRestSample = nil
        guard let sample = disclosureSample else { disclosureLayout = nil; disclosureFrame = nil; return }
        let rolling = groups.values.flatMap { $0 }.filter { $0.rollout != nil }
        guard !sample.isSettled || !rolling.isEmpty else {
            disclosureLayout = nil
            disclosureFrame = nil
            disclosureKnownRows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return
        }
        var before: [String: [String]] = [:]
        var tail: [String] = []
        var successor: String?
        // Include offscreen closing rows in extent arithmetic without mounting
        // them. Bucket by surviving successor to keep this merge linear.
        for row in previousOrder.reversed() {
            if authorizedRowIDs.contains(row) { successor = row }
            else if disclosureKnownRows[row] != nil {
                if let successor { before[successor, default: []].append(row) }
                else { tail.append(row) }
            }
        }
        var order: [String] = []
        for row in rows {
            order.append(contentsOf: before[row.id, default: []].reversed())
            order.append(row.id)
        }
        order.append(contentsOf: tail.reversed())
        let parents = Dictionary(disclosureKnownRows.values.compactMap { row in
            row.visible.entry.parent.map { (row.id, $0.uuidString) }
        }, uniquingKeysWith: { first, _ in first })
        // A content refresh can remove per-row rollout requests without
        // completing the section's shared curve. Preserve both its coordinate
        // frame and viewport cap until the authoritative sample is settled.
        var limits = disclosureLayout?.travelLimits ?? [:]
        for slot in rolling {
            if let geometry = slot.rollout {
                limits[geometry.headerID] = max(limits[geometry.headerID, default: 0], geometry.distance / pitch)
            }
        }
        disclosureLayout = NativeSidebarDisclosureLayout(order: order, baseline: sample.baseline,
            groups: [:], parents: parents, travelLimits: limits)
        disclosureFrame = disclosureLayout?.frame(visibility: sample.visibility)
        guard movesOwnersNatively else { return }
        let shown = NativeSidebarDisclosureVisibility(rowCount: CGFloat(order.count),
            changes: Dictionary(order.filter { !sample.baseline.contains($0) }.map { ($0, 1) },
                                uniquingKeysWith: { first, _ in first }))
        disclosureRest = disclosureLayout?.frame(visibility: shown)
        disclosureRestSample = NativeSidebarDisclosureSample(baseline: sample.baseline, visibility: shown, isSettled: false)
    }
    /// Viewport-capped strips must not paint through the authoritative outer
    /// extent. Restore ordinary focus/selection overhang after disclosure.
    ///
    /// An instant toggle (Reduce Motion, Battery Saver, an immediate transaction)
    /// keeps its unsettled sample until the baseline rebases on the next main-loop
    /// turn, but it already presents the destination with no row in motion. Clipping
    /// it would cut the toggled folder row's focus ring for those displays.
    private var clipsDisclosure: Bool {
        guard disclosureFrame != nil, let sample = disclosureSample else { return false }
        return groups.values.contains { $0.contains { $0.rollout != nil } }
            || sample.visibility.rowCount != CGFloat(rows.count)
            || rows.contains { sample.progress(for: $0.id) != 1 }
    }
    var disclosureDiagnosticString: String {
        let slots = groups.values.flatMap { $0 }
        return "rows=\(rows.count) settled=\(String(describing: disclosureSample?.isSettled))"
            + " sampledCount=\(String(describing: disclosureSample?.visibility.rowCount))"
            + " baselineCount=\(String(describing: disclosureSample?.baseline.count))"
            + " sharedFrame=\(disclosureFrame != nil) opening=\(slots.filter { $0.rollout?.closing == false }.count)"
            + " closing=\(slots.filter { $0.rollout?.closing == true }.count) bounds=\(bounds) clips=\(clipsToBounds)"
            + " disabled=\(transaction.disablesAnimations) animated=\(transaction.animation != nil)"
    }
    fileprivate func presentDisclosure(_ sample: NativeSidebarDisclosureSample?) {
        guard !disposed, let sample else { return }
        batchCounts.disclosureUpdates += 1
        disclosureSample = sample
        disclosureFrame = disclosureLayout?.frame(visibility: sample.visibility)
        clipsToBounds = clipsDisclosure
        for key in mounted {
            guard let slots = groups[key], let entry = cache[key],
                  disclosureLayout != nil || slots.contains(where: { $0.rollout != nil }) else { continue }
            // Slots read their placement from the owner's pose. Replacing the root
            // instead re-evaluated its rows, environments and controls on every
            // frame of the curve, which alone exceeded a 120 Hz frame. An owner whose
            // rows all travel together is moved by its carrier and renders nothing.
            if place(entry, slots: slots) { batchCounts.disclosureRowPlacements += 1 }
            else { batchCounts.disclosureCarrierMoves += 1 }
            if entry.pointerFrames > 0 { entry.pointerFrames -= 1 }
        }
        // Closing visuals are disabled from the first structural update. Release
        // them with the guarded outer transaction completion/rebase, rather than
        // treating a target-valued layout probe as an animation completion.
    }
    private func update(_ entry: Entry, slots: [NativeSidebarOwnedSlot], animate: Bool = true) {
        guard entry.generation != generation else { return }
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
        disclosureSample = nil; disclosureLayout = nil; disclosureFrame = nil; disclosureKnownRows.removeAll()
        disclosureRest = nil; disclosureRestSample = nil
        content = nil; inherited = EnvironmentValues()
    }
}

private struct NativeCachedSidebarBatchesBridge<Content: View>: NSViewRepresentable, Equatable {
    /// The revision stands for every structural input. Environment changes still
    /// reach `updateNSView` on their own.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.sample == rhs.sample
    }
    let rows: [SidebarRows.Row]
    let modelIDs: Set<String>
    let revision: UUID
    let sample: NativeSidebarDisclosureSample
    var lockedRows: Set<String> = []
    var protectedRows: Set<String> = []
    var readinessSection: String? = nil
    var owner: TabStore? = nil
    let content: (SidebarRows.Row, Int, Int) -> Content
    final class Coordinator {
        var revision: UUID?
        var sample: NativeSidebarDisclosureSample?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NativeCachedSidebarBatchesView<Content> { NativeCachedSidebarBatchesView(frame: .zero) }
    func updateNSView(_ view: NativeCachedSidebarBatchesView<Content>, context: Context) {
        let sample: NativeSidebarDisclosureSample? = sample
        // Interpolation only changes placement. Guarded settlement also changes
        // retained membership, so it must rebuild the native groups in configure.
        if context.coordinator.revision == revision && context.coordinator.sample != sample,
           context.coordinator.sample?.isSettled == sample?.isSettled {
            context.coordinator.sample = sample
            view.presentDisclosure(sample)
            return
        }
        // A structural update still reads its sample where it always has.
        var environment = context.environment
        environment.nativeSidebarDisclosureSample = sample
        if context.coordinator.revision == revision && context.coordinator.sample == sample {
            view.batchCounts.environmentConfigures += 1
            if view.refreshEnvironment(environment) { return }
        }
        context.coordinator.revision = revision
        context.coordinator.sample = sample
        view.configure(rows: rows, modelIDs: modelIDs, environment: environment, lockedRows: lockedRows, protectedRows: protectedRows, readinessSection: readinessSection,
                       transaction: context.transaction, owner: owner, content: content)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeCachedSidebarBatchesView<Content>, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0,
               height: proposal.height ?? max(0, CGFloat(rows.count) * (Look.rowHeight + Look.rowGap) - Look.rowGap))
    }
    static func dismantleNSView(_ view: NativeCachedSidebarBatchesView<Content>, coordinator: Coordinator) { view.detach() }
}
struct NativeCachedSidebarBatchSectionRows<Content: View>: View {
    @StateObject private var disclosureBaseline = NativeSidebarDisclosureBaseline()
    @Environment(\.sidebarNativeReadinessScope) private var scope
    let rows: [SidebarRows.Row]
    let modelIDs: Set<String>
    var lockedRows: Set<String> = []
    var protectedRows: Set<String> = []
    var readinessSection: String? = nil
    var owner: TabStore? = nil
    /// Nil reconfigures on every pass, as a caller with an arbitrary row builder needs.
    var stability: NativeSidebarContentStability? = nil
    let content: (SidebarRows.Row, Int, Int) -> Content
    var body: some View {
        let visible = Set(rows.map(\.id))
        disclosureBaseline.capture(visible, scope: scope)
        let baseline = disclosureBaseline.rows
        let visibility = disclosureBaseline.visibility
        // One revision per structural update: every interpolated frame of it reuses the same.
        let revision = disclosureBaseline.structuralRevision(for: stability.map {
            NativeSidebarStructuralKey(content: $0, rowCount: rows.count, protectedRows: protectedRows,
                readinessSection: readinessSection, owner: owner.map(ObjectIdentifier.init))
        })
        return NativeSidebarDisclosureExtent(baseline: baseline,
            isSettled: disclosureBaseline.isSettled, visibility: visibility) { sample in
                NativeCachedSidebarBatchesBridge(rows: rows, modelIDs: modelIDs, revision: revision, sample: sample,
                    lockedRows: lockedRows, protectedRows: protectedRows, readinessSection: readinessSection, owner: owner, content: content)
                    .equatable()
            }
            .transaction { disclosureBaseline.registerCompletion(in: &$0) }
            .vaneMotionPolicy()
    }
}
