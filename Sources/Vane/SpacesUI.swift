import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Only the sliding sections, tint and footer track these per-frame gesture values.
/// Publishing them on TabStore would invalidate the entire browser on every scroll event.
@MainActor package final class SpaceGesture: ObservableObject {
    let monitor = SwipeMonitor()
    struct Presentation: Equatable {
        var drag: CGFloat = 0
        var pull: CGFloat = 0
        var swiping = false
        var travelsFavorites = false
        var profileSliding = false
        var profileSlidesFavorites = false
    }
    @Published private(set) var presentation = Presentation()
    private var pendingPresentation: Presentation?
    private var presentationDepth = 0
    private var publishingPresentation = false

    /// A native input mounts its overlay before publishing one complete state.
    /// Publishing each flag separately makes SwiftUI synchronously flush several
    /// intermediate browser layouts while the same input is still being handled.
    func beginPresentationUpdate() {
        if presentationDepth == 0, pendingPresentation == nil { pendingPresentation = presentation }
        presentationDepth += 1
    }

    func endPresentationUpdate() {
        precondition(presentationDepth > 0)
        presentationDepth -= 1
        guard presentationDepth == 0, !publishingPresentation else { return }
        // @Published notifies before assignment. A native host can synchronously
        // lay out during that notification, so keep the completed values readable
        // until assignment finishes. A callback's follow-up writes remain staged
        // and publish after this assignment, rather than being overwritten by it.
        publishingPresentation = true
        defer { publishingPresentation = false }
        while presentationDepth == 0, let next = pendingPresentation {
            if next != presentation { presentation = next }
            if presentationDepth == 0, pendingPresentation == next { pendingPresentation = nil }
        }
    }

    /// Publishes what an open update has staged so far; later writes stay staged for its
    /// end, as before.
    func publishPendingPresentation() {
        guard let next = pendingPresentation, next != presentation, !publishingPresentation else { return }
        publishingPresentation = true
        defer { publishingPresentation = false }
        presentation = next
    }

    func withPresentationUpdate<Result>(_ body: () throws -> Result) rethrows -> Result {
        beginPresentationUpdate()
        defer { endPresentationUpdate() }
        return try body()
    }

    private func read<Value>(_ key: KeyPath<Presentation, Value>) -> Value {
        (pendingPresentation ?? presentation)[keyPath: key]
    }

    private func write<Value: Equatable>(_ key: WritableKeyPath<Presentation, Value>, _ value: Value) {
        guard read(key) != value else { return }
        if pendingPresentation != nil { pendingPresentation?[keyPath: key] = value }
        else {
            withPresentationUpdate { pendingPresentation?[keyPath: key] = value }
        }
    }

    var drag: CGFloat {
        get { read(\.drag) }
        set { write(\.drag, newValue) }
    }
    /// The native overlay owns travel. Keep its covered live layout at rest.
    var liveContentDrag: CGFloat { profileSliding ? 0 : drag }

    /// While native surfaces follow the fingers, keep raw input out of SwiftUI publication.
    var nativeDrag: CGFloat?
    var trackGround: ((Double) -> Void)?
    // The floating sidebar shares the window's wash without taking ownership of
    // its native gesture callbacks. Both registrations may arrive in either order.
    let groundCopies = NSHashTable<ThemeWashSurface>.weakObjects()
    let groundGlasses = NSHashTable<SpaceGlassSurface>.weakObjects()
    weak var groundSurface: ThemeWashSurface? {
        didSet {
            guard groundSurface !== oldValue else { return }
            for copy in groundCopies.allObjects { groundSurface?.addCopy(copy) }
            for glass in groundGlasses.allObjects { groundSurface?.addGlass(glass) }
        }
    }
    var captureGround: (() -> ThemeWashPresentation?)?
    var animateGround: ((Space, Space, Double, Double, CABasicAnimation, ThemeWashPresentation?) -> ((Space?) -> Void))?
    var joinNativeGround: ((ThemeWashSurface) -> ((Space?) -> Void)?)?
    var nativeGroundDidUpdate: (() -> Void)?
    var colourDuration = Look.spaceSlideDuration
    var pull: CGFloat {
        get { read(\.pull) }
        set { write(\.pull, newValue) }
    }
    var swiping: Bool {
        get { read(\.swiping) }
        set { write(\.swiping, newValue) }
    }
    package var travelsFavorites: Bool {
        get { read(\.travelsFavorites) }
        set { write(\.travelsFavorites, newValue) }
    }
    var sidebarOffset: CGFloat = 0
    package var strip: [Space]?
    package var neighbour: Space?
    package var previewDirection = 0
    package var previews: [UUID: SpacePreviewList] = [:]
    /// Only for a store with no window yet; see `TabStore.sidebarPointer`.
    let pointer = SidebarPointer()
    /// The sidebar stays on its captured origin while the active page changes immediately.
    var outgoing: SpacePreviewList?
    /// The overflowing footer owns its horizontal scroll gestures. Weak because the
    /// SwiftUI anchor can disappear while a floating sidebar is hidden.
    weak var scrollingFooter: NSView?
    weak var stripView: NSView?
    weak var sectionsView: NSView?
    weak var outgoingView: NSView?
    var profileSliding: Bool {
        get { read(\.profileSliding) }
        set { write(\.profileSliding, newValue) }
    }
    var profileSlidesFavorites: Bool {
        get { read(\.profileSlidesFavorites) }
        set { write(\.profileSlidesFavorites, newValue) }
    }

    func isOverScrollingFooter(_ event: NSEvent) -> Bool {
        guard let view = scrollingFooter, let window = view.window,
              event.window === window else { return false }
        return view.convert(view.bounds, to: nil).contains(event.locationInWindow)
    }
}

/// The Spaces chrome: the header row's two clicks, the footer's dots and its `+`, the inline
/// editor Arc's `+` opens, "Move to Space" and the two-finger swipe.
///
/// In its own file so the sidebar's look and the sidebar's Spaces can be worked on at once.
/// The tokens are `Look`'s, extended rather than edited.

extension Look {
    /// Arc's recorded Space travel has a quick, critically damped landing: a
    /// 0.2-second response is effectively at rest after 0.3 seconds, without bounce.
    /// Keep the SwiftUI fallback and native compositor on the same spring.
    static let spaceSlideResponse: TimeInterval = 0.2
    static let spaceSlideDuration: TimeInterval = 0.3
    static let spaceSlide = Animation.spring(response: spaceSlideResponse, dampingFraction: 1)
    /// Release the rubber-banded creation affordance at the end of the strip.
    static let spaceSpring = Animation.spring(response: 0.35, dampingFraction: 0.85)
    /// A committed swipe finishes continuously while its captured sidebar covers page selection.
    static let spaceLandingDuration = spaceSlideDuration
    static let spaceLanding = spaceSlide
    /// Returning from a canceled drag keeps its gentler timing.
    static let spaceReturn = Animation.spring(response: 0.16, dampingFraction: 0.9)
    /// A footer-height target leaves room for a rounded hover fill around the glyph.
    package static var spaceDotHit: CGFloat { Look.footer }
}

// MARK: - The Space's name

/// Keep the Space icon outside this fit decision and the rename field out of it.
struct SpaceHeadingText: View {
    let name: String
    let count: SpaceTabCount?

    var body: some View {
        HStack(spacing: Look.rowSpacing) {
            Text(verbatim: name).font(Look.spaceTitle).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            if let count {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: count.label).fixedSize()
                    Text(verbatim: String(count.value)).fixedSize()
                    Color.clear.frame(width: 0)
                }
                .font(Look.caption.weight(.medium)).monospacedDigit()
                .foregroundStyle(Look.inkSecondary)
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The space's name in the sidebar header, which is a label until it is being renamed and a
/// field while it is. Arc renames in place; an OS alert for two words is a modal dialog for
/// something the user is already looking at.
struct SpaceName: View {
    @ObservedObject var store: TabStore
    package let space: Space?
    /// What a window outside any Space shows instead — the profile's name.
    let fallback: String
    let count: SpaceTabCount?
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var renaming: Bool { space.map { store.renamingSpace == $0.id } ?? false }

    var body: some View {
        if let space, renaming {
            TextField("Space name", text: $draft)
                .textFieldStyle(.plain)
                .font(Look.spaceTitle)
                .focused($focused)
                .onSubmit { commit(space) }
                // Escape reverts. `onExitCommand` and not a key handler: the field is first
                // responder, and Escape has to leave the field rather than the window.
                .onExitCommand { leave() }
                .onAppear { draft = space.name; focused = true }
                // Clicking away commits, the way renaming a file in the Finder does — the
                // alternative is a field the user has to press Return in to be rid of.
                .onChange(of: focused) { _, now in if !now { commit(space) } }
                .accessibilityLabel("Space name")
        } else if let count {
            SpaceHeadingText(name: space?.name ?? fallback, count: count)
        } else {
            Text(space?.name ?? fallback).font(Look.spaceTitle)
        }
    }

    private func commit(_ space: Space) {
        // Not a rename that is over already, or one begun since for another Space.
        guard store.renamingSpace == space.id else { return }
        defer { leave() }
        let name = draft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != space.name else { return }
        var edited = space
        edited.name = name
        store.update(space: edited)
        rebuild()                       // the Spaces menu lists the names
    }

    private func leave() {
        store.renamingSpace = nil
        store.focusPage()
    }
}

// MARK: - Creating a Space

/// The footer's creation menu. Its trigger becomes a close button while the menu is open.
struct NewSpaceButton: View {
    /// Where the button stands: Arc's footer, or Mac style's spot beside the address pill.
    enum Placement {
        case footer, header
        /// Inside the top row's glass capsule, beside the sidebar toggle.
        case toolbar
    }
    let store: TabStore
    /// `store.editingSpace`, handed down: the button draws nothing else of the store.
    let editingSpace: UUID?
    var placement: Placement = .footer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var menuAnchor = ChromeMenuAnchor()
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    /// The footer sets its own font; the top row's glyphs share theirs.
    @ViewBuilder private var glyph: some View {
        if placement == .footer { Image(systemName: "plus") } else { Image(systemName: "plus").font(Look.headerIcon) }
    }

    var body: some View {
        Button {
            let shortcut = Keybindings.binding(for: .newTab)
            menuAnchor.show([
                ChromeMenuItem(title: "New Space", symbol: "rectangle.stack.badge.plus") { store.beginCreatingSpace() },
                ChromeMenuItem(title: "New Folder", symbol: "folder") { store.newFolder() },
                ChromeMenuItem(title: "New Easel", symbol: "scribble.variable",
                               shortcut: Keybindings.binding(for: .newEasel).display,
                               startsGroup: true) { store.openEasel(create: true) },
                ChromeMenuItem(title: "New Split", symbol: "rectangle.split.2x1",
                               shortcut: Keybindings.binding(for: .addSplit).display,
                               startsGroup: true) {
                    if store.current == nil { _ = store.newBlankTab() }
                    store.addSplit()
                },
                ChromeMenuItem(title: "New Tab", symbol: "plus.square",
                               shortcut: shortcut == .unassigned ? "" : shortcut.display) { store.newTab(nil) },
            ], above: placement == .footer, title: "Create", showsPointer: true)
        } label: {
            glyph
                .rotationEffect(.degrees(menuAnchor.isPresented ? 45 : 0))
                .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick,
                           value: menuAnchor.isPresented)
                .id(reduceMotion || batterySaver.isActive)
                .frame(width: Look.footerControl, height: Look.footerControl).contentShape(.rect)
        }
            .buttonStyle(TactileButtonStyle())
            // In the top row's capsule it has no glass of its own, so it lights a circle
            // under the pointer, as the sidebar toggle beside it does.
            .background(placement == .toolbar && enabled && hovering ? chromeTheme.hovered : .clear,
                        in: ChromeGlassHoverShape(round: true))
            .searchGatedHover($hovering, enabled: placement == .toolbar)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: enabled && hovering)
            .chromeGlass(placement == .toolbar ? .none : .circle)
            .vaneMotionPolicy()
            .background(ChromeMenuAnchorView(anchor: menuAnchor))
            .foregroundStyle(Look.inkSecondary)
            .vaneTooltip("Create Something", hint: "Folder, Easel, Split, Tab, or Space", enabled: !menuAnchor.isPresented)
            .accessibilityLabel(menuAnchor.isPresented ? "Close creation menu" : "New Folder, Easel, Split, Tab, or Space")
            .onDisappear { if menuAnchor.isPresented { ChromeMenu.shared.dismiss() } }
            .popover(isPresented: Binding(get: { editingSpace != nil },
                                          set: { if !$0 { store.editingSpace = nil } }),
                     arrowEdge: placement == .footer ? .top : .bottom) {
                // The strip, not this profile's list: `+` can make a Space in another
                // profile, and the editor that opens on it hangs off this same button.
                if let id = editingSpace, let space = store.strip.first(where: { $0.id == id }) {
                    SpaceToolsHooks.themeEditor(store: store, space: space, naming: true)
                }
            }
    }
}

// MARK: - The footer's dots

/// The dot being dragged, for a reorder. Separate from `Dragging`, which carries a *tab*: a
/// dot is a drop target for both, and the two have to be told apart before the drop lands.
///
/// While a dot is dragged the strip shows `order`: the dragged dot takes a neighbour's slot
/// as soon as the pointer reaches it, so what you see is where it lands. A drag released
/// anywhere but the strip puts the order back.
@MainActor final class SpaceDragging: ObservableObject {
    static let shared = SpaceDragging()
    @Published var id: UUID?
    /// The strip's order as previewed by the drag in progress; nil when nothing is moving.
    @Published private(set) var order: [UUID]?
    private var timer: Timer?
    private var releasing = false

    func start(_ id: UUID) {
        self.id = id
        order = nil
        releasing = false
        timer?.invalidate()
        // AppKit's drag session swallows the mouse-up, so watch the button instead. The drop
        // arrives a moment after release; only a drag nobody received is put back.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.id == id, !self.releasing, NSEvent.pressedMouseButtons & 1 == 0 else { return }
                self.releasing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    MainActor.assumeIsolated { if self?.id == id { self?.finish() } }
                }
            }
        }
    }

    /// The pointer reached `target`'s dot: the dragged dot takes its slot.
    func enter(_ target: UUID, strip: [UUID]) {
        guard let id else { return }
        order = Self.previewing(order ?? strip, moving: id, onto: target)
    }

    /// The dot whose slot the dragged one has taken in `strip`, the order before the drag.
    func landing(in strip: [UUID]) -> UUID? {
        guard let id, let order else { return nil }
        return Self.landing(original: strip, preview: order, moving: id)
    }

    func finish() {
        timer?.invalidate()
        timer = nil
        id = nil
        order = nil
    }

    /// `ids` with `moving` placed in `target`'s slot, so the dots between shift one place.
    nonisolated static func previewing(_ ids: [UUID], moving: UUID, onto target: UUID) -> [UUID] {
        guard moving != target, let from = ids.firstIndex(of: moving),
              let to = ids.firstIndex(of: target) else { return ids }
        var out = ids
        out.insert(out.remove(at: from), at: to)
        return out
    }

    /// The dot that stood, before the drag, where the preview now shows `moving`; nil when
    /// the preview puts it back where it started.
    nonisolated static func landing(original: [UUID], preview: [UUID], moving: UUID) -> UUID? {
        guard let slot = preview.firstIndex(of: moving), original.indices.contains(slot),
              original[slot] != moving else { return nil }
        return original[slot]
    }

    /// `strip` drawn in the previewed `order`; any Space the preview doesn't know keeps its place at the end.
    nonisolated static func arranged(_ strip: [Space], by order: [UUID]?) -> [Space] {
        guard let order else { return strip }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return strip.enumerated().sorted { (rank[$0.element.id] ?? order.count + $0.offset, $0.offset)
            < (rank[$1.element.id] ?? order.count + $1.offset, $1.offset) }.map(\.element)
    }
}

/// A footer dot as a drop target. A tab dropped on it moves into that Space (Arc's shortcut
/// for "Move to Space"); a dot dropped on it reorders the strip.
struct SpaceDrop: DropDelegate {
    let store: TabStore
    package let space: Space
    /// The strip's order before the drag, which a dot reorder is measured against.
    package let strip: [UUID]
    @Binding var over: Bool

    func validateDrop(info: DropInfo) -> Bool { validate() }
    func dropEntered(info: DropInfo) { entered() }
    func dropExited(info: DropInfo) { exited() }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { perform() }

    // The same, for a native dot (`NativeSpaceDotView`): nothing here reads the drop itself.
    func validate() -> Bool {
        // What the Move to Space menu offers, another profile's Spaces too. Refused here rather
        // than in `performDrop` so the dot never lights up as somewhere to drop.
        if let id = Dragging.shared.tab {
            guard space.id != store.currentSpaceID, let tab = store.tabs.first(where: { $0.id == id }) else { return false }
            return Spaces.accepts(space, tab, from: store)
        }
        // The dragged dot itself accepts the drop: it already stands where it will land.
        return SpaceDragging.shared.id != nil
    }
    func entered() {
        guard Dragging.shared.tab == nil else { over = true; return }
        if SpaceDragging.shared.id != space.id { SpaceDragging.shared.enter(space.id, strip: strip) }
    }
    func exited() { over = false }

    func perform() -> Bool {
        over = false
        if Dragging.shared.tab != nil {
            // A dragged multi-select moves as one, in the order its rows were drawn.
            // A split's row carries its panes, as in every other drop.
            let fromPane = Dragging.shared.fromPane
            let (tabs, _) = Dragging.shared.takeAll()
            store.moveTabs(fromPane ? tabs : landTabs(tabs, fromPane: false, in: store), toSpace: space.id, as: .today, asPane: fromPane)
            return true
        }
        guard let dragged = SpaceDragging.shared.id else { return false }
        let target = SpaceDragging.shared.landing(in: strip)
        SpaceDragging.shared.finish()
        guard let target else { return true }
        // The order is one global strip, so a dot can move past a dot from any profile. It
        // changes only the order: which profile a Space belongs to is still "Set Profile".
        let list = ProfileManager.shared.allSpaces
        guard let from = list.firstIndex(where: { $0.id == dragged }),
              let to = list.firstIndex(where: { $0.id == target }) else { return false }
        // A dot dropped on a dot means "put it where that one is", so a rightward drag has to
        // land *after* the target — which is what `reordered` reads `to` as.
        store.reorderSpaces(from: from, to: to > from ? to + 1 : to)
        return true
    }
}

/// What a dot hands over when it is the thing being dragged.
@MainActor func spaceDragPayload(_ space: Space) -> NSItemProvider {
    let id = space.id
    // Next turn, not now: a state change inside the drag's own start re-renders the dot under
    // the pointer and SwiftUI drops the drag with it. Same reason as `dragPayload`.
    DispatchQueue.main.async { SpaceDragging.shared.start(id) }
    return NSItemProvider(object: id.uuidString as NSString)
}

// MARK: - Move to Space

/// "Move to Space ▸ Work ▸ Pinned", under the tab context menu's own `Move To`. Arc's wording
/// and Arc's two destinations; Favourites is not among them because a favourite is in every
/// Space already.
struct MoveToSpaceMenu: View {
    let store: TabStore
    let tab: Tab

    var body: some View {
        // Never in a private window: it is in no Space, so every Space in the profile would
        // look like somewhere to move to — and moving there writes the page down.
        let others = store.isPrivate ? [] : store.strip.filter {
            $0.id != store.currentSpaceID && Spaces.accepts($0, tab, from: store)
        }
        if !others.isEmpty {
            Menu("Move to Space") {
                ForEach(others) { space in
                    Menu(space.name) {
                        Button("Pinned") { Task { await Spaces.moveAsync(tab.id, to: space.id, as: .pinned, from: store) } }
                        Button("Today") { Task { await Spaces.moveAsync(tab.id, to: space.id, as: .today, from: store) } }
                    }
                }
            }
            .disabled(!TabAddress.restorable(tab.currentURL))
        }
    }
}

// MARK: - Switching: the slide and the swipe

extension View {
    /// The sidebar's Space-owned sections sliding in from the direction of travel while the
    /// tint cross-fades under them. Within a profile the shared favourites stay in place;
    /// at a profile boundary the grid travels with the incoming profile's sections.
    func spaceSlide(_ store: TabStore) -> some View { modifier(SpaceSlide(store: store)) }

    /// Two-finger horizontal swipe on the sidebar switches Space.
    func spaceSwipe(_ store: TabStore) -> some View {
        modifier(SpaceSwipe(store: store))
    }
}

/// Profile favourites travel with the incoming Space only at a profile boundary.
/// Observing the gesture here keeps the rest of the browser out of per-frame updates.
struct SpaceSidebarStrip<Favorites: View, Sections: View>: View {
    /// Deaf to folding: the readiness declaration, which folding changes, is
    /// `SpaceStripReadiness`'s.
    @SidebarMembershipObserved var store: TabStore
    let favorites: Favorites
    let sections: Sections
    private let favoriteCount: Int
    @ObservedObject private var gesture: SpaceGesture
    @State private var readinessOwnerID = UUID()

    package init(store: TabStore, favorites: Favorites, sections: Sections) {
        _store = SidebarMembershipObserved(wrappedValue: store)
        self.favorites = favorites
        self.sections = sections
        favoriteCount = store.tabs.filter { $0.kind == .favourite }.count
        gesture = store.spaceGesture
    }

    // A pull past the last Space keeps the current list. Mounting an outgoing ghost
    // there would expose its initial top offset before scroll restoration takes effect.
    private var showsOutgoingPreview: Bool {
        !usesNativePresentation && gesture.swiping && gesture.neighbour != nil && gesture.outgoing != nil
    }

    /// The native compositor owns these previews. Publishing the initial claim must
    /// not first construct two fallback SwiftUI lists inside the live browser tree.
    /// Keep the live rows visible until the native overlay takes ownership instead.
    private var usesNativePresentation: Bool {
        store.window?.contentView is BrowserWindowHost && gesture.sectionsView != nil
    }

    var body: some View {
        let readinessScope = SidebarNativeReadinessScope(store: store, spaceID: store.currentSpaceID)

        // Keep both sections in one tree when a gesture starts, reverses or springs back.
        // Only profile boundaries move the grid; ordinary Space switches leave it fixed.
        VStack(spacing: Look.rowGap) {
            favorites.offset(x: gesture.travelsFavorites ? gesture.liveContentDrag : 0)
            ZStack(alignment: .topLeading) {
                sections.spaceSlide(store)
                    .environment(\.sidebarNativeReadinessOwnerID, readinessOwnerID)
                    .transaction(value: store.currentSpaceID) {
                        if gesture.swiping {
                            $0.animation = nil
                            $0.disablesAnimations = true
                        }
                    }
                    .opacity(showsOutgoingPreview ? 0 : 1)
                    // Not `allowsHitTesting`: flipping it moved every sidebar row view out of the
                    // window and back twice per switch (~40 ms each, at start and landing).
                    .hitBlocked(gesture.swiping)
                    .accessibilityHidden(gesture.swiping)
                if showsOutgoingPreview, !gesture.profileSliding, let outgoing = gesture.outgoing {
                    outgoing.equatable()
                        .background(SpaceStripAnchor(store: store, gesture: gesture, moving: true))
                        .environment(\.colorScheme, outgoing.colorScheme)
                        .offset(x: gesture.drag)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(SpaceStripReadiness(store: store, gesture: gesture, scope: readinessScope,
                                            ownerID: readinessOwnerID))
            .opacity(gesture.profileSliding ? 0 : 1)
        }
        .background(SpaceStripAnchor(store: store, gesture: gesture, moving: false))
        .overlay(alignment: .topLeading) { preview }
        .transaction(value: gesture.swiping) { transaction in
            if !gesture.swiping {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .opacity(gesture.profileSliding && gesture.profileSlidesFavorites ? 0 : 1)
    }

    @ViewBuilder private var preview: some View {
        if !usesNativePresentation, gesture.swiping, !gesture.profileSliding, let space = gesture.neighbour {
            SpaceSidebarPreview(preview: store.swipePreview(in: space), spaceID: space.id,
                drag: gesture.drag, direction: gesture.previewDirection, favoriteCount: favoriteCount)
        }
    }
}

/// The rows the sections will mount, declared to the shell's readiness. Section membership
/// changes, folding included, must refresh it even when the gesture, store identity and
/// generic section view stay equal.
private struct SpaceStripReadiness: View {
    @SidebarObserved var store: TabStore
    @ObservedObject var gesture: SpaceGesture
    let scope: SidebarNativeReadinessScope
    let ownerID: UUID
    @Environment(\.nativeCachedSidebarBatches) private var nativeCachedBatches
    @State private var pinnedRows = Feel02SidebarRowsCache()
    @State private var todayRows = Feel02SidebarRowsCache()
    @ScreenPref(TabBranches.preference) private var tabTrees = false

    private func declareNativePopulation() -> [String: [String]]? {
        guard nativeCachedBatches || NativeCachedSidebarBatchesExperiment.enabled else { return nil }
        let pinned = pinnedRows.resolve(in: store, shape: store.pins).rows
        let today = todayRows.resolve(in: store, shape: store.todayShape, tabTrees: tabTrees).rows
        let sections = ["today": today.map(\.id),
                        "pinned": store.pinnedSectionCollapsed ? [] : pinned.map(\.id)]
        SidebarNativeReadinessCoordinator.shared.expectPopulation(scope, sections: sections, populationOwnerID: ownerID)
        return sections
    }

    var body: some View {
        SpaceStripAnchor(store: store, gesture: gesture, moving: false, sectionsOnly: true,
                         renderedSpaceID: store.currentSpaceID,
                         renderedAtRest: !gesture.swiping && !gesture.profileSliding && gesture.drag == 0,
                         readinessSections: declareNativePopulation(), readinessOwnerID: ownerID)
    }
}

/// Only the mounted fallback preview needs width; resting section readiness does not.
private struct SpaceSidebarPreview: View {
    @WindowSidebarWidth private var sidebarWidth
    let preview: SpacePreviewList
    let spaceID: UUID
    let drag: CGFloat
    let direction: Int
    let favoriteCount: Int

    var body: some View {
        preview.equatable()
            .id(spaceID)
            .transition(.identity)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.colorScheme, preview.colorScheme)
            // Profile boundaries carry the grid; ordinary Space previews start below it.
            .padding(.top, preview.includingFavorites ? 0 : favoriteHeight)
            .offset(x: drag + CGFloat(direction) * sidebarWidth)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var favoriteHeight: CGFloat {
        guard favoriteCount > 0 else { return 0 }
        let columns = SidebarWidth.favouriteColumns(favoriteCount, width: sidebarWidth)
        let rows = (favoriteCount + columns - 1) / columns
        return CGFloat(rows) * (Look.tileHeight + Look.inset)
    }
}

/// Native geometry keeps a profile boundary on the same sidebar track.
private struct SpaceStripAnchor: NSViewRepresentable {
    @Environment(\.nativeCachedSidebarBatches) private var nativeCachedBatches
    final class Anchor: NSView {
        var readinessScope: SidebarNativeReadinessScope?
        var readinessOwnerID: UUID?
        func setReadinessScope(_ next: SidebarNativeReadinessScope?, sections: [String: [String]]? = nil,
                               populationOwnerID: UUID? = nil) {
            if readinessScope == next, readinessOwnerID == populationOwnerID {
                if let next, let sections {
                    SidebarNativeReadinessCoordinator.shared.retainPopulationExpectation(next,
                        owner: ObjectIdentifier(self), sections: sections, populationOwnerID: populationOwnerID)
                }
                return
            }
            if let readinessScope {
                SidebarNativeReadinessCoordinator.shared.releasePopulationExpectation(readinessScope, owner: ObjectIdentifier(self))
            }
            readinessScope = next
            readinessOwnerID = populationOwnerID
            if let next {
                SidebarNativeReadinessCoordinator.shared.retainPopulationExpectation(next, owner: ObjectIdentifier(self),
                    sections: sections, populationOwnerID: populationOwnerID)
            }
        }
    }
    let store: TabStore
    let gesture: SpaceGesture
    let moving: Bool
    var sectionsOnly = false
    var renderedSpaceID: UUID?
    var renderedAtRest = false
    var readinessSections: [String: [String]]? = nil
    var readinessOwnerID: UUID? = nil
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.wantsLayer = true
        if moving { gesture.outgoingView = view }
        else if sectionsOnly { gesture.sectionsView = view }
        else { gesture.stripView = view }
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) {
        if sectionsOnly {
            view.setReadinessScope(nativeCachedBatches || NativeCachedSidebarBatchesExperiment.enabled
                ? SidebarNativeReadinessScope(store: store, spaceID: renderedSpaceID) : nil,
                sections: readinessSections, populationOwnerID: readinessOwnerID)
            gesture.monitor.schedulePreparation(in: store)
            (store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.sidebarDidUpdate(
                store, renderedSpaceID: renderedSpaceID, atRest: renderedAtRest)
        }
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.setReadinessScope(nil)
    }
}

@MainActor private final class LiveSidebarIdentity {
    private var initialized = false
    private var spaceID: UUID?
    private var identity = UUID()

    func resolve(spaceID next: UUID?, covered: Bool) -> UUID {
        if !initialized || spaceID != next {
            if !initialized || !covered { identity = UUID() }
            initialized = true
            spaceID = next
        }
        return identity
    }
}

private struct SpaceSlide: ViewModifier {
    @ObservedObject var store: TabStore
    @ObservedObject private var gesture: SpaceGesture
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var liveIdentity = LiveSidebarIdentity()

    package init(store: TabStore) {
        self.store = store
        gesture = store.spaceGesture
    }

    func body(content: Content) -> some View {
        let forwards = store.spaceDirection > 0
        let covered = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.isActive == true
        content
            // Native travel already owns replacement pixels. Keep its covered live
            // scroll/layout shell; rebuilding it here blocks the next finger sample.
            // Uncovered keyboard/menu changes retain their removal/insertion transition.
            .id(liveIdentity.resolve(spaceID: store.currentSpaceID, covered: covered))
            .transition(.asymmetric(
                insertion: .move(edge: forwards ? .trailing : .leading).combined(with: .opacity),
                removal: .move(edge: forwards ? .leading : .trailing).combined(with: .opacity)))
            // A swipe has already carried the sections to where the new Space's preview was
            // standing; letting this run on top would slide the same content a second time.
            // Keyboard/menu switches also get the Space exception after the outer policy.
            .transaction(value: store.currentSpaceID) { transaction in
                guard !transaction.isSpaceHandoff, !reduceMotion, !Motion.spaceReduced, !gesture.swiping else { return }
                transaction.disablesAnimations = false
                transaction.animation = Look.spaceSlide
            }
            .offset(x: gesture.liveContentDrag)
    }
}

/// The neighbouring Space's sidebar, as a ghost, for the width of a swipe: its name, its
/// pinned rows, its tabs.
///
/// Rows use already loaded tabs when available, and saved metadata otherwise. Previewing
/// another Space never creates a tab or loads a page.
/// Ceiling: a site never visited has no cached favicon. The label climbs the same ladder the
/// real row does — a typed name, the tidied name, the name it was pinned under, the title
/// the sidecar saved — and only a row nothing has ever named is its host.
package struct SpacePreviewList: View, Equatable {
    @WindowSidebarWidth private var sidebarWidth
    package let space: Space
    let liveTabs: [Tab]?
    private let identity = UUID()
    private let saved: [String: Parked]
    private let savedNames: [String: String]
    package let rows: (pinned: [Row], today: [Row])
    private let todayCount: Int
    private let selectedID: UUID?
    private let selectedSavedRow: String?
    private let capturedPRs: [UUID: GitHub.Row]
    private let renderStore: TabStore?
    private let selection: Set<UUID>
    let scrollOffset: CGFloat
    private let tidyRunning: Bool
    private let pointer: SidebarPointer?
    private let splits: [Split]
    private let unlocked: Set<UUID>
    private let live: LiveFoldersState?
    private let favoriteItems: [(url: URL?, tab: Tab?)]
    private let pinnedAvailable: Bool
    package let favorites: [URL]
    package let includingFavorites: Bool
    let pinnedCollapsed: Bool
    /// The panes of a split in a Space with no live tabs, under the id of the row that stands for them.
    let savedPanes: [String: [Row]]
    let eagerlyMountsVisibleRows: Bool
    private let tracksNativePopulation: Bool
    /// Eager rows more than a window's height below `scrollOffset` can never show in a swipe
    /// (it moves layers, not the scroll). A full Space mounted all of them: ~100 rows
    /// per tree, four trees, 50–80 ms of main thread after every tab change. A spacer
    /// keeps the full extent; `coveredOffset` is how far the outgoing list may scroll. The
    /// incoming one never does, so it has half the rows.
    private let rowBudget: Int
    let coveredOffset: CGFloat

    /// Capture once, before the preview moves. Decoding interaction states and rebuilding
    /// folders in body would repeat disk work on every frame of a populated Space swipe.
    package init(space: Space, liveTabs: [Tab]?, state: Stash? = nil,
         favorites: [URL] = [], includingFavorites: Bool = false, pinnedCollapsed: Bool = false,
         live: LiveFoldersState? = nil, renderStore: TabStore? = nil,
         favoriteTabs: [Tab] = [], unlocked: Set<UUID> = [], newProfile: Bool = false,
         selection: Set<UUID> = [], scrollOffset: CGFloat = 0, preservesSelection: Bool = false,
         viewHeight: CGFloat? = nil, scrolls: Bool = true, pointer: SidebarPointer? = nil) {
        self.pointer = pointer
        tracksNativePopulation = NativeCachedSidebarBatchesExperiment.enabled
        self.space = space
        self.liveTabs = state?.tabs ?? liveTabs
        self.favorites = favorites
        self.includingFavorites = includingFavorites
        self.pinnedCollapsed = pinnedCollapsed
        self.renderStore = renderStore
        self.selection = selection
        self.scrollOffset = scrollOffset
        tidyRunning = !newProfile && (renderStore.map { TidyProgress.shared.isRunning($0) } ?? false)
        favoriteItems = favoriteTabs.isEmpty ? favorites.map { ($0, nil) }
            : favoriteTabs.map { ($0.pinnedURL, $0) }
        self.unlocked = unlocked
        // A mixed split must fall back to separate public rows, just as the live
        // sidebar does. Use this set for both lead suppression and pane rendering.
        self.splits = (state?.splits ?? []).filter { split in
            split.tabs.allSatisfy { id in
                [state?.pins, state?.todayShape].compactMap { $0 }.allSatisfy {
                    $0.lockedFolders(for: id.uuidString, unlocked: unlocked).isEmpty
                }
            }
        }
        let last = Spaces.lastTab(in: space.id)
        let tabs = state?.tabs ?? liveTabs
        // A cached profile already showing this Space keeps its selection on hop,
        // including an explicitly empty one. Other Spaces use switchTo's landing
        // rules when their stash is restored.
        self.selectedID = preservesSelection ? state?.current : state?.current ?? tabs.flatMap { tabs in
            if newProfile { return tabs.first { $0.kind == .today }?.id }
            return Spaces.landing(on: tabs.map { ($0.pinnedURL?.absoluteString, $0.kind) }, last: last)
                .map { tabs[$0].id }
        }
        let pinURLs = TabStore.pinOrder(shape: TabStore.savedShape(.pinned, space: space.id,
            profileID: space.profileID), urls: space.pinnedTabURLs ?? [])
        let todayURLs = TabStore.pinOrder(shape: TabStore.savedShape(.today, space: space.id,
            profileID: space.profileID), urls: space.tabURLs)
        let diskTabs = pinURLs.enumerated().map { (url: $0.element, kind: TabKind.pinned, index: $0.offset) }
            + todayURLs.enumerated().map { (url: $0.element, kind: TabKind.today, index: $0.offset) }
        let landing = newProfile ? diskTabs.firstIndex { $0.kind == .today }
            : Spaces.landing(on: diskTabs.map { ($0.url.absoluteString, $0.kind) }, last: last)
        self.selectedSavedRow = landing.map { "\(diskTabs[$0].kind)-\(diskTabs[$0].index)" }
        // Live row surfaces already own their page metadata. Loading the sidecar here
        // also decodes opaque interaction states that these previews never use.
        // Saved rows and the favourite grid still need their saved-page fallback.
        let needsSaved = tabs == nil || renderStore == nil || includingFavorites
        let capturedSaved = needsSaved
            ? Suspension.SpaceState.load(space: space.id, profileID: space.profileID, in: Store.directory)
            : [:]
        saved = capturedSaved
        savedNames = Dictionary((self.liveTabs == nil ? diskTabs : []).map { item in
            let name = Self.savedName(url: item.url, kind: item.kind, profile: space.profileID, saved: capturedSaved)
            return ("\(item.kind)-\(item.url.absoluteString)", name)
        }, uniquingKeysWith: { first, _ in first })
        let live = live ?? LiveFoldersState.existing(for: space.profileID)
        self.live = live
        capturedPRs = Dictionary((self.liveTabs ?? []).compactMap { tab in
            guard let folder = state?.pins.folder(holding: tab.id.uuidString), folder.live != nil,
                  let url = tab.pinnedURL,
                  let pr = live?.row(of: url.absoluteString, in: folder) else { return nil }
            return (tab.id, pr)
        }, uniquingKeysWith: { first, _ in first })
        // The rows the live sidebar will keep under its closed folders on arrival. A saved
        // Space has only the tab it lands on, with its split: the others come back asleep.
        var open: Set<String> = []
        if let tabs {
            open = TabStore.openPins(tabs, current: selectedID, splits: splits)
        } else if let landing, diskTabs[landing].kind == .pinned {
            open = [String(diskTabs[landing].index)]
            func page(_ url: URL) -> String { (capturedSaved[url.absoluteString]?.page ?? url).absoluteString }
            let landed = page(diskTabs[landing].url)
            if let split = TabStore.savedSplits(in: space.id, profileID: space.profileID).first(where: { $0.urls.contains(landed) }) {
                for tab in diskTabs where tab.kind == .pinned && split.urls.contains(page(tab.url)) { open.insert(String(tab.index)) }
            }
        }
        let pinned = Self.section(space: space, kind: .pinned, tabs: self.liveTabs,
                                  liveShape: state?.pins, splits: splits, live: live, unlocked: unlocked, open: open)
        let today = Self.section(space: space, kind: .today, tabs: self.liveTabs,
                                 liveShape: state?.todayShape, splits: splits, live: nil, unlocked: unlocked)
        pinnedAvailable = !pinned.rows.isEmpty
        todayCount = self.liveTabs?.filter { $0.kind == .today }.count ?? space.tabURLs.count
        let regularCount = self.liveTabs?.filter { $0.kind != .favourite }.count ?? diskTabs.count
        let tabCount = regularCount + favoriteItems.count
        let folderCount = pinned.folderCount + today.folderCount
        // Preserve the existing small-preview lazy path, including the retained-lazy
        // experiment. Only the new medium-outline path needs preview/live parity.
        eagerlyMountsVisibleRows = Feel02SidebarRowsCache.usesBoundedEagerRows(
            tabCount: tabCount, folderCount: folderCount)
        // A Space not opened since launch has its splits on disk too: one row each, as they will land.
        var panes: [String: [Row]] = [:], joined: Set<String> = []
        if self.liveTabs == nil {
            var left = pinned.rows + today.rows
            for split in TabStore.savedSplits(in: space.id, profileID: space.profileID) {
                var rest = left
                let found = split.urls.compactMap { url in
                    rest.firstIndex { Self.pageURL(for: $0, saved: capturedSaved, tab: nil)?.absoluteString == url }
                        .map { rest.remove(at: $0) }
                }
                let ids = Set(found.map(\.id))
                guard found.count > 1, let lead = left.first(where: { ids.contains($0.id) }) else { continue }
                left = rest
                panes[lead.id] = found
                joined.formUnion(ids.subtracting([lead.id]))
            }
        }
        savedPanes = panes
        rows = (pinnedCollapsed ? [] : pinned.rows.filter { !joined.contains($0.id) },
                today.rows.filter { !joined.contains($0.id) })
        let height = viewHeight ?? NSScreen.screens.map(\.frame.height).max() ?? 1600
        let pitch = Look.rowHeight + Look.rowGap
        coveredOffset = scrollOffset + (scrolls ? height : 0)
        rowBudget = Int(((coveredOffset + height) / pitch).rounded(.up))
    }

    package nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

    /// Whether a hosting tree drawing `shown` can be handed this capture instead. A lazy list
    /// keeps the views of rows that have left it, so it can only take the same rows again. The
    /// favourites' grid is always lazy.
    func canReplace(_ shown: Self) -> Bool {
        (!includingFavorites || favoriteItems.map { $0.tab.map(ObjectIdentifier.init) } == shown.favoriteItems.map { $0.tab.map(ObjectIdentifier.init) })
            && eagerlyMountsVisibleRows == shown.eagerlyMountsVisibleRows && (eagerlyMountsVisibleRows
            || rows.pinned.map(\.id) == shown.rows.pinned.map(\.id) && rows.today.map(\.id) == shown.rows.today.map(\.id))
    }

    /// All that a capture's rows are drawn from. Two captures of equal ink are one picture, so
    /// a tree that drew the first can stand for the second as it is (`ProfileSpaceSlide.renew`).
    /// What `row`, `tidy` or `favoriteGrid` starts to read belongs in here too, unless the view
    /// reading it observes it. Colours and widths are the tree's root's.
    struct Ink: Equatable {
        /// A live tab's part of a row. A tab does not publish its name, address or mute.
        struct Page: Equatable {
            let tab: ObjectIdentifier, facts: SidebarTabFacts, kind: TabKind, atHome: Bool
            let icon: NSImage?, reveal: TitleReveal, agent: AgentUse?, marks: [Bool]
            let pr: GitHub.Row?, subtitle: String?
        }
        struct Line: Equatable {
            let id: String, depth: Int, selected: Bool
            var ticked = false
            var folder: Folder?, showsArrivals = false
            var pages: [Page] = [], activePane: UUID?
            /// A saved row's or tile's, which has no live tab.
            var title = "", address: URL?, developer = false, pr: GitHub.Row?, subtitle: String?
        }
        let profile: UUID, name: String, icon: String?
        /// The store, live folders, pointer and icons the rows observe.
        let sources: [ObjectIdentifier?]
        let unlocked: Set<UUID>
        let pinnedAvailable: Bool, pinnedCollapsed: Bool, eager: Bool
        let rowBudget: Int, scrollOffset: CGFloat
        /// All rows; the lines are only those a slide can show.
        let pinnedCount: Int, shownTodayCount: Int
        let todayCount: Int, tidy: TidyTabs.Control
        let favorites: [Line], pinned: [Line], today: [Line]
    }

    /// nil when the picture cannot be vouched for, and has to be drawn again: while something in
    /// the profile is locked. Rows then take other names (`TidyTitles.shadowsLockedRow`), and
    /// a mounted row may have drawn the other one while the folder was open.
    func ink() -> Ink? {
        guard !TabStore.all.contains(where: { $0.profileID == space.profileID && $0.hasLockedRows }) else { return nil }
        let sources: [AnyObject?] = [renderStore, live, pointer, Favicons.cache(for: space.profileID)]
        return Ink(profile: space.profileID, name: space.name, icon: space.icon,
                   sources: sources.map { source in source.map { ObjectIdentifier($0) } }, unlocked: unlocked,
                   pinnedAvailable: pinnedAvailable, pinnedCollapsed: pinnedCollapsed, eager: eagerlyMountsVisibleRows,
                   rowBudget: rowBudget, scrollOffset: scrollOffset, pinnedCount: rows.pinned.count,
                   shownTodayCount: rows.today.count, todayCount: todayCount, tidy: tidyControl,
                   favorites: includingFavorites ? favoriteItems.map { line($0.url, $0.tab) } : [],
                   pinned: rows.pinned.prefix(rowBudget).map { line($0) },
                   today: rows.today.prefix(max(0, rowBudget - rows.pinned.count)).map { line($0) })
    }

    private func line(_ url: URL?, _ tab: Tab?) -> Ink.Line {
        var line = Ink.Line(id: url?.absoluteString ?? "", depth: 0, selected: tab != nil && tab?.id == selectedID)
        if let tab { line.pages = [page(tab, pr: nil)] }
        else { line.address = url.flatMap { saved[$0.absoluteString]?.page ?? $0 } }
        return line
    }

    private func line(_ row: Row) -> Ink.Line {
        var line = Ink.Line(id: row.id, depth: row.depth, selected: isSelected(row))
        if case .folder(let folder, _, let showsArrivals) = row {
            line.folder = folder
            line.showsArrivals = showsArrivals
        } else if let tab = liveTab(for: row) {
            line.ticked = selection.contains(tab.id)
            if let shown = pane(of: tab) {
                line.activePane = shown.split.activeTab
                line.pages = shown.panes.map { page($0, pr: capturedPRs[$0.id]) }
            } else {
                line.pages = [page(tab, pr: row.pr)]
            }
        } else {
            line.title = (savedPanes[row.id] ?? [row]).map { pane in
                let page = Self.pageURL(for: pane, saved: saved, tab: nil)
                let developer = page.map { DeveloperMode.wants($0, profile: space.profileID) } ?? false
                return "\(title(for: pane)) \(page?.absoluteString ?? "") \(developer)"
            }.joined(separator: "\n")
            line.pr = row.pr
            line.subtitle = row.pr?.subtitle
        }
        return line
    }

    private func page(_ tab: Tab, pr: GitHub.Row?) -> Ink.Page {
        Ink.Page(tab: ObjectIdentifier(tab), facts: SidebarTabFacts(tab), kind: tab.kind, atHome: tab.atHome,
                 icon: tab.favicon, reveal: tab.titleReveal, agent: tab.agentUse,
                 marks: [tab.audible, TabAudio.isMuted(tab), tab.developer, tab.inMeetCall,
                         tab.sidebarSleeping, tab.needsRecovery, tab.easelID != nil],
                 pr: pr, subtitle: pr?.subtitle)
    }

    package enum Row {
        case folder(Folder, depth: Int = 0, showsArrivals: Bool = false)
        case blank(Tab, depth: Int = 0)
        case site(URL, TabKind, Tab? = nil, depth: Int = 0, pr: GitHub.Row? = nil, savedIndex: Int? = nil)

        /// The same from one capture to the next, so a refreshed capture (`ProfileSpaceSlide.renew`)
        /// moves its rows past a new one instead of drawing each of them again.
        var id: String {
            switch self {
            case .folder(let folder, _, _): folder.id.uuidString
            case .blank(let tab, _): tab.id.uuidString
            case .site(let url, let kind, let tab, _, _, let index):
                tab?.id.uuidString ?? "\(kind)-\(index ?? 0)-\(url.absoluteString)"
            }
        }

        package var depth: Int {
            switch self {
            case .folder(_, let depth, _), .blank(_, let depth), .site(_, _, _, let depth, _, _): return depth
            }
        }

        var pr: GitHub.Row? {
            guard case .site(_, _, _, _, let pr, _) = self else { return nil }
            return pr
        }
    }

    var colorScheme: ColorScheme {
        switch space.appearance {
        case "light": return .light
        case "dark": return .dark
        default:
            return NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        }
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: Look.rowGap) {
            if includingFavorites { favoriteGrid }
            SpaceSectionsLayout(initialOffset: scrollOffset, animatesCutoffs: false) {
                HStack(spacing: 0) {
                    HStack(spacing: Look.rowSpacing) {
                        SpaceIcon(space.icon ?? "cloud", filledCloud: true)
                            .font(Look.spaceIcon).foregroundStyle(Look.inkPrimary).frame(width: Look.tileIcon)
                        Text(space.name).font(Look.spaceTitle).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    Color.clear.frame(width: Look.rowTarget)
                }
                .foregroundStyle(Look.inkTertiary)
                .padding(.leading, Look.rowInset)
                .padding(.trailing, Look.rowInset / 2)
                .frame(height: Look.rowHeight)
                .padding(.bottom, pinnedCollapsed || !pinnedAvailable ? 0 : Look.sectionGap / 2 - Look.rowGap)
            } rows: {
                if pinnedAvailable {
                    sectionRows(rows.pinned, section: "pinned", budget: rowBudget)
                    .padding(.bottom, pinnedCollapsed ? -Look.rowGap : 0)
                }
                if todayCount > 0 { tidy }
                newTab
                sectionRows(rows.today, section: "today", budget: rowBudget - rows.pinned.count)
                Color.clear.frame(maxWidth: .infinity, minHeight: Look.rowHeight)
            }
        }
        .environment(\.feel02PressFeedbackEnabled, false)
    }

    private func sectionRows(_ rows: [Row], section: String, budget: Int) -> some View {
        Group {
            if eagerlyMountsVisibleRows {
                let shown = max(0, min(rows.count, budget))
                VStack(spacing: Look.rowGap) {
                    ForEach(Array(rows.prefix(shown).enumerated()), id: \.element.id) { index, entry in
                        previewRow(entry, index: index, section: section)
                    }
                    if shown < rows.count {
                        Color.clear.frame(height: CGFloat(rows.count - shown) * (Look.rowHeight + Look.rowGap) - Look.rowGap)
                    }
                }
            } else {
                LazyVStack(spacing: Look.rowGap) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
                        previewRow(entry, index: index, section: section)
                    }
                }
            }
        }
        .background {
            if tracksNativePopulation { SidebarPreviewPopulationAnchor(section: section, count: rows.count) }
        }
    }

    private func previewRow(_ entry: Row, index: Int, section: String) -> some View {
        row(entry, selected: isSelected(entry))
            .background {
                if tracksNativePopulation { SidebarPreviewPopulationAnchor(section: section, row: index) }
            }
    }

    private func isSelected(_ row: Row) -> Bool {
        if let tab = liveTab(for: row) {
            if let split = splits.first(where: { $0.contains(tab.id) }) {
                return selectedID.map(split.contains) ?? false
            }
            return tab.id == selectedID
        }
        return (savedPanes[row.id] ?? [row]).contains { pane in
            guard case .site(_, let kind, _, _, _, let index) = pane, let index else { return false }
            return selectedSavedRow == "\(kind)-\(index)"
        }
    }

    /// Use the same visible outline as the live sidebar, including nesting and collapse.
    /// Disk shapes name URLs; live shapes name Tab IDs, so restore the former with the
    /// same counted URL mapping as the real section (duplicates remain distinct).
    private static func section(space: Space, kind: TabKind, tabs: [Tab]?,
                                liveShape: Pins?, splits: [Split], live: LiveFoldersState?, unlocked: Set<UUID>,
                                open: Set<String> = [])
        -> (rows: [Row], folderCount: Int) {
        let urls = kind == .pinned ? space.pinnedTabURLs ?? [] : space.tabURLs
        let loaded = tabs?.filter { $0.kind == kind }
        let savedShape = TabStore.savedShape(kind, space: space.id, profileID: space.profileID)
        // Match restorePins' stale-shape guard when the saved section has lost all its URLs.
        let disk = kind == .pinned && urls.isEmpty && savedShape?.tabs.isEmpty == false ? nil : savedShape
        let ordered = TabStore.pinOrder(shape: disk, urls: urls)
        let opened: [(url: String, id: String)] = loaded.map { tabs in
            tabs.map { tab in (tab.pinnedURL?.absoluteString ?? "", tab.id.uuidString) }
        } ?? ordered.enumerated().map { ($0.element.absoluteString, String($0.offset)) }
        var shape = liveShape ?? TabStore.adopted(disk, opened: opened)
        // A live snapshot counts its raw shape. Cold restoration removes stale empty
        // Today folders before the arriving live sidebar evaluates its structural bound.
        let liveFolderCount = liveShape?.entries.filter { $0.folder != nil }.count
        if kind == .today { shape.removeEmptyFolders() }
        let folderCount = liveFolderCount ?? shape.entries.filter { $0.folder != nil }.count
        let byID = Dictionary(uniqueKeysWithValues: opened.map { ($0.id, $0.url) })
        let liveByID = Dictionary(uniqueKeysWithValues: (loaded ?? []).map { ($0.id.uuidString, $0) })
        let strip = (tabs ?? []).map { ($0.id, $0.kind) }
        let visibleRows = shape.visible(unlocked: unlocked, open: open)
        let arrivalFolders = Set(visibleRows.compactMap {
            $0.entry.liveArrival == true ? $0.entry.parent : nil
        })
        let rows: [Row] = visibleRows.compactMap { visible in
            if let folder = visible.entry.folder {
                return .folder(folder, depth: visible.depth,
                               showsArrivals: folder.collapsed && folder.live != nil && arrivalFolders.contains(folder.id))
            }
            guard let id = visible.entry.tab, let name = byID[id] else { return nil }
            let tab = liveByID[id]
            if let tab, let split = splits.first(where: { $0.contains(tab.id) }),
               Split.lead(of: split.tabs, strip: strip) != tab.id { return nil }
            // Match the live pinned section's ownership lookup, using the row's saved URL.
            // Capture metadata here so a refresh cannot change the label during a swipe.
            let folder = shape.folder(holding: id)
            let pr = folder.flatMap { $0.live == nil ? nil : live?.row(of: name, in: $0) }
            guard let url = URL(string: name), !name.isEmpty else {
                return tab.map { .blank($0, depth: visible.depth) }
            }
            return .site(url, kind, tab, depth: visible.depth, pr: pr, savedIndex: tab == nil ? Int(id) : nil)
        }
        return (rows, folderCount)
    }

    private var favoriteGrid: some View {
        Group {
            if !favoriteItems.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Look.inset),
                    count: SidebarWidth.favouriteColumns(favoriteItems.count, width: sidebarWidth)),
                    spacing: Look.inset) {
                    ForEach(Array(favoriteItems.enumerated()), id: \.offset) { _, item in
                        let tab = item.tab
                        let page = tab?.currentURL ?? item.url.flatMap { saved[$0.absoluteString]?.page ?? $0 }
                        let fixedIcon = tab?.favicon ?? page.flatMap { $0.isFileURL ? Files.icon(for: $0) : nil }
                        CachedFavicon(cache: Favicons.cache(for: space.profileID),
                                      url: fixedIcon == nil && page?.isFileURL != true ? page : nil) { cached in
                            let icon = fixedIcon ?? cached
                            SidebarPageIcon(icon: icon, easel: page.flatMap(EaselAddress.boardID) != nil,
                                            rounded: page?.isFileURL != true, size: Look.tileIcon)
                                .frame(maxWidth: .infinity, minHeight: Look.tileHeight)
                                .background(FavoriteTileBackground(selected: tab?.id == selectedID && tab != nil,
                                                                  hovering: false, icon: icon))
                                .overlay { TabShareRowOutline(tabs: tab.map { [$0.id] } ?? [], radius: Look.pillRadius) }
                        }
                    }
                }
                .padding(.bottom, Look.inset - Look.rowGap)
            }
        }
    }

    /// Draw the same housekeeping controls with inert actions while the preview moves.
    private var tidy: some View {
        let control = tidyControl
        return SidebarTidySurface {
            switch control {
            case .hidden: EmptyView()
            case .tidy: Button(action: {}) { SidebarTidyLabel() }
            case .tidying:
                ProgressView().controlSize(.small).scaleEffect(Look.tidySpinnerScale)
                    .frame(height: Look.tidyRow)
            }
            if TidyTabs.offersClear(today: todayCount, hovering: pointer?.inside == true) {
                if control != .hidden { Text("|").foregroundStyle(Look.inkQuiet) }
                Button(action: {}) { SidebarClearLabel() }
            }
        }
    }

    private var tidyControl: TidyTabs.Control {
        TidyTabs.control(today: todayCount, threshold: TidyTabs.threshold,
                         enabled: TidyTabs.enabled, running: tidyRunning)
    }

    private var newTab: some View {
        SidebarRow(icon: "plus", title: "New Tab", selected: false, dimmed: true, action: {})
    }

    /// The split a tab is a pane of, focused as its row shows it, and the panes to draw.
    private func pane(of tab: Tab) -> (split: Split, panes: [Tab])? {
        guard let split = splits.first(where: { $0.contains(tab.id) }) else { return nil }
        let focused = selectedID.flatMap { split.contains($0) ? split.focusing($0) : nil } ?? split
        let candidates = (liveTabs ?? []) + favoriteItems.compactMap(\.tab)
        return (focused, focused.tabs.compactMap { id in candidates.first { $0.id == id } })
    }

    @ViewBuilder private func row(_ row: Row, selected: Bool) -> some View {
        Group {
            if let tab = liveTab(for: row), let renderStore {
                if let shown = pane(of: tab) {
                    PaneStrip(store: renderStore, split: shown.split, panes: shown.panes, selected: selected,
                              ticked: selection.contains(tab.id), previewPRs: capturedPRs,
                              facts: shown.panes.map { SidebarTabFacts($0) })
                } else {
                    SidebarTabPresentation(store: renderStore, tab: tab, returnHovering: .constant(false),
                                           pr: row.pr, action: {}, selected: selected,
                                           ticked: selection.contains(tab.id), previewing: true, renaming: false,
                                           facts: SidebarTabFacts(tab))
                        .environment(\.livePR, row.pr)
                }
            } else if case .folder(let folder, _, let showsArrivals) = row {
                SidebarRow(selected: false, action: {}) {
                    FolderGlyph(folder: folder, live: live, showsArrivals: showsArrivals)
                } label: {
                    Text(folder.name).font(Look.folderTitle)
                } trailing: {
                    FolderDisclosure(folder: folder,
                                     locked: folder.requiresAuthentication == true && !unlocked.contains(folder.id))
                }
            } else if let panes = savedPanes[row.id] {
                HStack(spacing: selected ? Look.paneGap : 0) {
                    ForEach(panes, id: \.id) { savedRow($0, selected: selected) }
                }
            } else {
                savedRow(row, selected: selected)
            }
        }
        .padding(.leading, CGFloat(row.depth) * Look.folderIndent)
    }

    private func savedRow(_ row: Row, selected: Bool) -> some View {
        let tab = liveTab(for: row)
        let page = Self.pageURL(for: row, saved: saved, tab: tab)
        let developer = page.map { DeveloperMode.wants($0, profile: space.profileID) } ?? false
        let pinned: Bool = { if case .site(_, .pinned, _, _, _, _) = row { true } else { false } }()
        let returning: Bool = {
            guard pinned, case .site(let url, _, _, _, _, _) = row else { return false }
            return tab.map { !$0.atHome } ?? (page != url)
        }()
        let fixedIcon = tab?.favicon ?? page.flatMap { $0.isFileURL ? Files.icon(for: $0) : nil }
        return SidebarRow(selected: selected, labelSpacing: returning ? 5 : Look.rowSpacing,
                          trailingInset: Look.tabRowTrailingInset, action: {}) {
            HStack(spacing: Look.returnMarkerGap) {
                CachedFavicon(cache: Favicons.cache(for: space.profileID),
                              url: fixedIcon == nil && page?.isFileURL != true ? page : nil) { cached in
                    SidebarPageIcon(icon: fixedIcon ?? cached, easel: page.flatMap(EaselAddress.boardID) != nil,
                                    pr: row.pr, rounded: page?.isFileURL != true, size: Look.rowIcon)
                }
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                if returning {
                    Text("/").font(.system(size: Look.rowIcon)).foregroundStyle(Look.inkTertiary)
                        .fixedSize()
                        .frame(width: Look.returnMarkerWidth).offset(x: 1, y: -1).accessibilityHidden(true)
                }
            }
        } label: {
            LivePRTitle(title: title(for: row), pr: row.pr,
                        developerEndpoint: developer ? DeveloperMode.endpoint(page) : nil)
        } trailing: {
            if let tab, tab.audible || TabAudio.isMuted(tab) {
                Image(systemName: TabAudio.isMuted(tab) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(Look.rowGlyph).frame(width: Look.rowTarget, height: Look.rowTarget).foregroundStyle(Look.inkSecondary)
            }
        }
        .overlay { if developer { DeveloperTabBorder() } }
    }

    package func title(for row: Row) -> String {
        if case .site(let url, let kind, nil, _, _, _) = row,
           let title = savedNames["\(kind)-\(url.absoluteString)"] { return title }
        return title(for: row, saved: saved)
    }

    package func title(for row: Row, saved: [String: Parked]) -> String {
        switch row {
        case .folder(let folder, _, _): return folder.name
        case .blank(let tab, _): return TidyTitles.title(for: tab)
        case .site(let url, let kind, _, _, _, _):
            return liveTab(for: row).map { TidyTitles.title(for: $0) }
                ?? Self.savedName(url: url, kind: kind, profile: space.profileID, saved: saved)
        }
    }

    private static func savedName(url: URL, kind: TabKind, profile: UUID, saved: [String: Parked]) -> String {
        let parked = saved[url.absoluteString]
        let page = parked?.page ?? url
        if let id = EaselAddress.boardID(page) {
            let board = EaselStore.shared(profileID: profile, directory: Store.directory).board(id)
            return board.map { $0.title.isEmpty ? "Untitled Easel" : $0.title } ?? "Easel unavailable"
        }
        let raw = TabStore.parkedTitle(saved: parked?.title ?? "",
            remembered: Store.store(for: profile).title(for: page), url: page)
        return TidyTitles.previewName(for: url, in: profile, saved: raw, stays: kind != .today)
    }

    private func liveTab(for row: Row) -> Tab? {
        switch row {
        case .blank(let tab, _): return tab
        case .site(_, _, let tab, _, _, _): return tab
        case .folder: return nil
        }
    }

    private static func pageURL(for row: Row, saved: [String: Parked], tab: Tab?) -> URL? {
        if case .blank(let tab, _) = row { return tab.currentURL }
        guard case .site(let url, _, _, _, _, _) = row else { return nil }
        return tab?.currentURL ?? saved[url.absoluteString]?.page ?? url
    }
}

extension TabStore {
    /// Clicks use the swipe preview so the outgoing sidebar survives until the slide ends,
    /// including when the destination skips Spaces or belongs to another profile.
    func beginSpaceSelection(_ requested: Space) -> Int? {
        guard !isPrivate, !isLittle, !isParked,
              requested.id != (spaceGesture.outgoing?.space.id ?? currentSpaceID) else { return nil }
        let origin = spaceGesture.outgoing?.space.id ?? currentSpaceID
        let list = strip
        guard let target = list.first(where: { $0.id == requested.id }),
              list.contains(where: { $0.id == origin }) else { return nil }
        let direction = Spaces.direction(from: origin, to: target.id, in: list.map(\.id))
        if creatingSpace { creatingSpace = false }
        spaceSwiping = true
        spaceGesture.strip = list
        spaceGesture.neighbour = target
        spaceGesture.previewDirection = direction
        spaceGesture.travelsFavorites = target.profileID != profileID
        _ = swipePreview(in: target)
        return direction
    }

    func swipeNeighbour(for drag: CGFloat) -> Space? {
        guard drag != 0, let index = swipeStrip.firstIndex(where: { $0.id == currentSpaceID }) else { return nil }
        let next = drag < 0 ? index + 1 : index - 1
        return swipeStrip.indices.contains(next) ? swipeStrip[next] : nil
    }

    /// Cache the complete visual state once per neighbour, including a parked profile.
    package func swipePreview(in space: Space, includingFavorites: Bool = false) -> SpacePreviewList {
        if !includingFavorites, spaceSwiping, let preview = spaceGesture.previews[space.id] { return preview }
        let state = previewState(in: space)
        let owner = previewOwner(for: space)
        // Shared content can come from another window; presentation must come from this one.
        let presentationOwner = space.profileID == profileID ? self : TabStore.all.first {
            $0.profileID == space.profileID && window != nil && $0.parkedIn === window
        }
        let favorites = owner?.tabs.filter { $0.kind == .favourite }.compactMap(\.pinnedURL) ?? {
            let existing = (UserDefaults.vane.stringArray(forKey: TabStore.defaultsKey(.favourite, space.profileID)) ?? [])
                .compactMap { URL(string: $0) }
            let legacy = ProfileManager.shared.spaces(for: space.profileID).map(\.pinnedURLs)
            // Match first-mount migration without writing preferences during a gesture.
            return legacy.contains(where: { !$0.isEmpty })
                ? Spaces.mergedFavourites(existing: existing, perSpace: legacy)
                : existing
        }()
        let preview = SpacePreviewList(space: space, liveTabs: state?.tabs, state: state,
                                       favorites: favorites, includingFavorites: includingFavorites || space.profileID != profileID,
                                       pinnedCollapsed: presentationOwner?.collapsedPinnedSpaces.contains(space.id) ?? false,
                                       renderStore: presentationOwner ?? owner ?? self,
                                       favoriteTabs: owner?.tabs.filter { $0.kind == .favourite } ?? [],
                                       unlocked: (presentationOwner ?? self).folderAuthentication.grants(for: space.profileID),
                                       newProfile: space.profileID != profileID && presentationOwner == nil,
                                       selection: presentationOwner?.currentSpaceID == space.id
                                           ? presentationOwner?.selection.ids ?? [] : [],
                                       scrollOffset: presentationOwner?.currentSpaceID == space.id
                                           ? presentationOwner?.spaceGesture.sidebarOffset ?? 0 : 0,
                                       preservesSelection: presentationOwner?.currentSpaceID == space.id,
                                       viewHeight: window?.contentView?.bounds.height,
                                       scrolls: space.id == swipeSpace?.id,
                                       pointer: sidebarPointer)
        if spaceSwiping && !includingFavorites { spaceGesture.previews[space.id] = preview }
        return preview
    }

    /// The window's, so the swipe preview and the live sidebar of every profile agree.
    var sidebarPointer: SidebarPointer { ((window ?? parkedIn) as? VaneWindow)?.sidebarPointer ?? spaceGesture.pointer }

    private func previewOwner(for space: Space) -> TabStore? {
        if space.profileID == profileID { return self }
        return TabStore.all.first { $0.profileID == space.profileID && $0.parkedIn === window && window != nil }
            ?? TabStore.all.first { $0.profileID == space.profileID && $0.sharesTabs }
    }

    func previewState(in space: Space) -> Stash? {
        if space.profileID != profileID {
            if let parked = TabStore.all.first(where: {
                $0.profileID == space.profileID && window != nil && $0.parkedIn === window
            }) {
                return parked.previewState(in: space)
            }
            return SharedTabs.state(profileID: space.profileID, space: space.id)
        }
        if currentSpaceID == space.id {
            return Stash(tabs: tabs.filter { $0.kind != .favourite }, pins: pins, todayShape: todayShape,
                         splits: splits, current: current, fingerprint: nil)
        }
        if var shared = SharedTabs.state(for: self, space: space.id) {
            if let remembered = stashes[space.id] {
                shared.current = remembered.current.flatMap { id in shared.tabs.contains { $0.id == id } ? id : nil }
                    ?? shared.current
                shared.splits = shared.splits.map { split in
                    let focus = remembered.splits.first { Set($0.tabs) == Set(split.tabs) }?.activeTab
                    return focus.map { split.focusing($0) } ?? split
                }
            }
            return shared
        }
        guard let kept = stashes[space.id], kept.fingerprint == fingerprint(of: space.id) else { return nil }
        return kept
    }

}

private struct SpaceSwipe: ViewModifier {
    @ObservedObject var store: TabStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visible: Bool { store.profileVisible && (store.sidebarShown || store.sidebarPeeking) }

    private func reconcileInput() {
        let monitor = store.spaceGesture.monitor
        if !store.profileVisible { monitor.remove() }
        else if visible { monitor.install(store) }
        else { monitor.suspend() }
    }

    func body(content: Content) -> some View {
        let monitor = store.spaceGesture.monitor
        content
            .onAppear { reconcileInput() }
            .onDisappear {
                // Cached-host callbacks can trail a completed return to this profile.
                // Model ownership, rather than that old callback, owns current input.
                if !store.profileVisible || store.window == nil || !TabStore.all.contains(where: { $0 === store }) {
                    monitor.remove()
                }
            }
            // The sidebar stays mounted offscreen between edge reveals. Its gesture
            // lifetime still follows visibility, including cancellation of a live drag.
            .onChange(of: visible) {
                if visible {
                    if !Motion.reduced { monitor.postponePreparation(in: store, by: 0.35, preservingSurfaces: true) }
                }
                reconcileInput()
            }
            .onChange(of: store.sidebarShown) { _, shown in
                // Docking a peek keeps `visible` true, but still animates the page seam.
                if shown, !Motion.reduced { monitor.postponePreparation(in: store, by: 0.35, preservingSurfaces: true) }
            }
            .onChange(of: store.profileVisible) { reconcileInput() }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { monitor.finishForReducedMotion() }
            }
    }
}

/// The scroll-wheel monitor behind the swipe. A local `NSEvent` monitor rather than a view
/// that overrides `scrollWheel(with:)`: the sidebar's `ScrollView` is an `NSScrollView` and
/// gets the event first, so anything sitting behind it never sees one.
///
/// Its only job is to turn `NSEvent`s into `Spaces.Swipe`'s vocabulary and to put the answer
/// on the store. Everything that can be got wrong — the threshold, the velocity, the band at
/// the ends, the one-commit rule — lives in the pure state machine, where `check()` can hold
/// it to account.
@MainActor package final class SwipeMonitor {
    package init() {}
    private(set) var preparedSlides: [UUID: ProfileSpaceSlide] = [:]
    private var preparation: DispatchWorkItem?
    private var preparationNotBefore: TimeInterval = 0
    private static let preparationQuietInterval: TimeInterval = 0.35
    private var stalePreparedSlides: [ProfileSpaceSlide] = []
    /// Slides part-way through their idle steps; not offered until complete.
    private var buildingSlides: [ProfileSpaceSlide] = []
    /// A schedule request that arrived while preparation was already pending or running.
    private var preparationRequested = false
    private var preparationObservers: [AnyCancellable] = []
    private var preparationPeers: [ObjectIdentifier: AnyCancellable] = [:]
    private var preparationProfiles: Set<UUID> = []

    /// Preview rows can come from another window or a parked profile. Observe the
    /// supplying profiles, and invalidate synchronously before their row mutations.
    private func observePreparationPeers(for profiles: Set<UUID>, in store: TabStore) {
        preparationProfiles = profiles
        preparationPeers.removeAll()
        for peer in TabStore.all where peer !== store && profiles.contains(peer.profileID) {
            preparationPeers[ObjectIdentifier(peer)] = peer.sidebarSnapshotChanges.sink { [weak self, weak store] _ in
                self?.extendPreparationQuietInterval()
                self?.invalidatePreparation()
                DispatchQueue.main.async { [weak self, weak store] in
                    guard let self, let store else { return }
                    self.schedulePreparation(in: store)
                }
            }
        }
    }

    /// Stops idle preparation; half-built slides leave the window at idle, like stale ones.
    private func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
        preparationRequested = false
        for slide in buildingSlides { slide.revokePreparation() }
        stalePreparedSlides.append(contentsOf: buildingSlides)
        buildingSlides.removeAll()
    }

    private func invalidatePreparation() {
        cancelPreparation()
        // Detach and revoke immediately, including protected peer changes. Keep
        // ownership until idle so the input event does not also destroy SwiftUI's
        // focus/hover/layout graphs for every captured row.
        let retired = Array(preparedSlides.values)
        preparedSlides.removeAll()
        // Out of the window at idle (`discardStalePreparation`), not in this input's turn.
        for slide in retired { slide.revokePreparation() }
        stalePreparedSlides.append(contentsOf: retired)
    }

    private func extendPreparationQuietInterval() {
        preparationNotBefore = max(preparationNotBefore,
            ProcessInfo.processInfo.systemUptime + Self.preparationQuietInterval)
        cancelPreparation()
    }

    /// Hidden hosting trees share the UI thread with visible travel and scrolling.
    /// Keep their work behind a quiet interval, even if another publisher reschedules it.
    func postponePreparation(in store: TabStore, by delay: TimeInterval, preservingSurfaces: Bool = false) {
        preparationNotBefore = max(preparationNotBefore, ProcessInfo.processInfo.systemUptime + delay)
        if preservingSurfaces { cancelPreparation() } else { invalidatePreparation() }
        schedulePreparation(in: store)
    }

    /// Consume one validated idle capture for either a finger claim or a button click.
    /// Tracking already owns its surface before subsequent per-event updates reach here.
    private func takePreparedSlide(origin: Space, target: Space, direction: Int,
                                   frame: NSRect, width: CGFloat, in store: TabStore) -> ProfileSpaceSlide? {
        guard let slide = preparedSlides[target.id], self.store === store,
              !Motion.spaceReduced, !store.libraryOpen, store.librarySwipeProgress == nil,
              store.sidebarShown || (store.window as? VaneWindow)?.peekingSidebar == true else { return nil }
        // A newly created/removed supplier has no matching subscription yet. Validate at
        // consumption even when button selection has already marked the store swiping.
        let peers = Set(TabStore.all.filter {
            $0 !== store && preparationProfiles.contains($0.profileID)
        }.map(ObjectIdentifier.init))
        guard peers == Set(preparationPeers.keys) else {
            invalidatePreparation()
            return nil
        }
        guard slide.follows(target, direction: direction),
              slide.preparedFor(origin: origin, target: target, frame: frame, width: width) else { return nil }
        guard slide.preparedPopulationReady,
              store.spaceGesture.sidebarOffset <= slide.outgoingCoveredOffset,
              slide.updatePreparedScrollOffset(store.spaceGesture.sidebarOffset),
              slide.preparedPopulationReady else {
            invalidatePreparation()
            return nil
        }
        preparedSlides.removeValue(forKey: target.id)
        cancelPreparation()
        return slide
    }

    private func preparedGeometryMatches(in store: TabStore) -> Bool {
        guard !preparedSlides.isEmpty,
              let host = store.window?.contentView as? BrowserWindowHost,
              let origin = store.swipeSpace else { return false }
        let strip = store.strip
        guard let index = strip.firstIndex(where: { $0.id == store.currentSpaceID }) else { return false }
        let adjacent = Self.preparationTargets(around: index, in: strip).map(\.space.id)
        guard Set(preparedSlides.keys) == Set(adjacent) else { return false }
        return preparedSlides.allSatisfy { id, slide in
            guard let target = strip.first(where: { $0.id == id }),
                  let anchor = target.profileID != store.profileID
                    ? store.spaceGesture.stripView : store.spaceGesture.sectionsView else { return false }
            return store.spaceGesture.sidebarOffset <= slide.outgoingCoveredOffset
                && slide.preparedFor(origin: origin, target: target,
                    frame: anchor.convert(anchor.bounds, to: host), width: SidebarWidth.inWindow(store))
        }
    }

    /// The Spaces either side, wrapping at the ends as ⌃Tab cycling does: with three or
    /// more Spaces the wrapped target replaces the missing neighbour at no extra cost,
    /// so cycling past the last Space no longer builds its slide in the key press.
    /// A wrap into another profile is a hop, which never slides: nothing to prepare.
    static func preparationTargets(around index: Int, in strip: [Space]) -> [(space: Space, direction: Int)] {
        guard strip.count > 1 else { return [] }
        let ids = strip.map(\.id)
        var seen = Set<UUID>()
        return [-1, 1].compactMap { step in
            let wraps = !strip.indices.contains(index + step)
            let target = strip[(index + step + strip.count) % strip.count]
            guard !wraps || target.profileID == strip[index].profileID,
                  seen.insert(target.id).inserted else { return nil }
            return (target, Spaces.direction(from: strip[index].id, to: target.id, in: ids))
        }
    }

    /// Build adjacent sidebar surfaces while idle, never in the first directional sample.
    /// Anchor updates invalidate them when the live sidebar or its geometry changes.
    func schedulePreparation(in store: TabStore) {
        guard monitor != nil, self.store === store, !store.spaceSwiping, !landing,
              store.palette == nil, !store.creatingSpace, !store.libraryOpen, store.librarySwipeProgress == nil else { return }
        guard preparation == nil else { preparationRequested = true; return }
        // The geometry anchor can acknowledge the same layout several times. Store
        // and peer mutations already invalidate synchronously through the observers;
        // keep ready captures when only an unchanged acknowledgement arrives.
        if ProcessInfo.processInfo.systemUptime >= preparationNotBefore {
            if preparedGeometryMatches(in: store) { return }
            invalidatePreparation()
        }
        let work = DispatchWorkItem { [weak self, weak store] in
            self?.preparation = nil
            guard let self, let store, self.preparationIdle(in: store) else { return }
            // Building two hidden hosting trees mid-animation drops its frames.
            guard self.preparationQuiet(in: store) else {
                self.schedulePreparation(in: store)
                return
            }
            // Reveal anchors can report intermediate offscreen frames. Validate them
            // after travel settles; claim-time validation still rejects a mismatch.
            if self.preparedGeometryMatches(in: store) { return }
            self.invalidatePreparation()
            let strip = store.strip
            guard !Motion.spaceReduced,
                  store.sidebarShown || (store.window as? VaneWindow)?.peekingSidebar == true,
                  let host = store.window?.contentView as? BrowserWindowHost,
                  let index = strip.firstIndex(where: { $0.id == store.currentSpaceID }),
                  let origin = store.swipeSpace else { self.discardStalePreparation(); return }
            let targets = Self.preparationTargets(around: index, in: strip)
            let adjacent = targets.map(\.space)
            self.discardStalePreparation(except: Set(adjacent.map(\.id)))
            self.observePreparationPeers(for: Set(adjacent.map(\.profileID) + [origin.profileID]), in: store)
            // Two slides of two hosting trees each were one block of main thread (tens of
            // milliseconds on a full profile, past 200 at worst) that froze any input arriving
            // in it. One tree per turn instead; any change between turns cancels the rest.
            var steps: [() -> Void] = []
            // This Space's side is the same for each neighbour, but for the favourites.
            var origins: [Bool: SpacePreviewList] = [:]
            for (target, direction) in targets {
                let favorites = target.profileID != store.profileID
                guard let anchor = favorites ? store.spaceGesture.stripView : store.spaceGesture.sectionsView,
                      anchor.bounds.width > 0, anchor.bounds.height > 0 else { continue }
                var slide: ProfileSpaceSlide?
                steps.append { [unowned self] in
                    let frame = anchor.convert(anchor.bounds, to: host), width = SidebarWidth.inWindow(store)
                    let outgoing = origins[favorites] ?? store.swipePreview(in: origin, includingFavorites: favorites)
                    origins[favorites] = outgoing
                    let incoming = store.swipePreview(in: target)
                    let spare = self.stalePreparedSlides.firstIndex { $0.targetID == target.id }
                        .map { self.stalePreparedSlides.remove(at: $0) }
                    if let spare, spare.renew(outgoing: outgoing, incoming: incoming, frame: frame, direction: direction,
                                              source: store, includesFavorites: favorites, travelWidth: width) {
                        self.buildingSlides.append(spare)
                        slide = spare
                        return
                    }
                    spare?.discardPreparation()
                    let built = ProfileSpaceSlide(frame: frame, outgoing: outgoing, incoming: incoming,
                        drag: 0, direction: direction, source: store, includesFavorites: favorites,
                        travelWidth: width, attachesTrees: false)
                    built.isHidden = true
                    // Listed before mounting, so a cancel the mount provokes revokes it too.
                    self.buildingSlides.append(built)
                    slide = built
                    // Claim this surface in place; moving it above live rows on the first
                    // finger sample would detach its compositor layer until a later frame.
                    host.mountSpaceSlide(built)
                }
                steps.append { [unowned self] in
                    guard let built = slide, self.buildingSlides.contains(where: { $0 === built }) else { return }
                    built.prepareOutgoing()
                }
                steps.append { [unowned self] in
                    guard let built = slide, self.buildingSlides.contains(where: { $0 === built }) else { return }
                    built.prepareIncoming()
                    // A cancel during the layout already retired it.
                    guard self.buildingSlides.contains(where: { $0 === built }) else { return }
                    self.buildingSlides.removeAll { $0 === built }
                    self.preparedSlides[target.id] = built
                }
            }
            // Requests the chain held off: once, and only when every neighbour has a capture
            // that no longer fits (a neighbour with no anchor would never match and loop).
            let adjacentIDs = Set(adjacent.map(\.id))
            steps.append { [unowned self] in
                guard self.preparationRequested else { return }
                self.preparationRequested = false
                if Set(self.preparedSlides.keys) == adjacentIDs, !self.preparedGeometryMatches(in: store) {
                    self.schedulePreparation(in: store)
                }
            }
            let currentSpace = store.currentSpaceID
            self.runPreparation(steps[...], in: store) {
                store.swipeSpace?.id == origin.id && store.currentSpaceID == currentSpace
                    && store.window?.contentView === host
            }
        }
        preparation = work
        // Preparing two hosting trees during the floating panel's spring blocks its
        // middle frames. Let that travel (including its tail) finish before idle work.
        let revealDelay = !store.sidebarShown && store.sidebarPeeking && !Motion.reduced ? 0.35 : 0.08
        // After motion, wait out a short quiet spell too: the next action often follows at
        // once (another tab, a second toggle), and two trees are ~50 ms of main thread.
        let motion = (store.window as? VaneWindow)?.motionRemaining ?? 0
        let delay = max(revealDelay, preparationNotBefore - ProcessInfo.processInfo.systemUptime,
                        motion > 0 ? motion + 0.3 : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func preparationIdle(in store: TabStore) -> Bool {
        monitor != nil && self.store === store && !store.spaceSwiping && !landing && store.palette == nil
            && !store.creatingSpace && !store.libraryOpen && store.librarySwipeProgress == nil
    }

    private func preparationQuiet(in store: TabStore) -> Bool {
        ProcessInfo.processInfo.systemUptime >= preparationNotBefore
            && (store.window as? VaneWindow)?.motionRemaining ?? 0 == 0
    }

    private func runPreparation(_ steps: ArraySlice<() -> Void>, in store: TabStore, still valid: @escaping () -> Bool) {
        guard let step = steps.first else { return }
        let rest = steps.dropFirst()
        guard !rest.isEmpty else { step(); return }
        let work = DispatchWorkItem { [weak self, weak store] in
            guard let self, let store else { return }
            self.preparation = nil
            guard valid(), self.preparationIdle(in: store), self.preparationQuiet(in: store), !Motion.spaceReduced,
                  store.sidebarShown || (store.window as? VaneWindow)?.peekingSidebar == true else {
                self.cancelPreparation()
                self.schedulePreparation(in: store)
                return
            }
            self.runPreparation(rest, in: store, still: valid)
        }
        // Claimed before the step: a reschedule the step's mount provokes waits for the chain.
        preparation = work
        step()
        // A frame apart, so the display cycle runs between trees. Unless the step was cancelled.
        guard preparation === work else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: work)
    }

    private func discardPreparation() {
        for slide in preparedSlides.values { slide.discardPreparation() }
        preparedSlides.removeAll()
    }

    /// All but the newest for each of `targets`, which the next preparation refreshes.
    private func discardStalePreparation(except targets: Set<UUID> = []) {
        var kept = targets
        stalePreparedSlides = stalePreparedSlides.reversed().filter { slide in
            if kept.remove(slide.targetID) != nil { return true }
            slide.discardPreparation()
            return false
        }
    }

    /// Memory pressure: drop the hidden swipe surfaces the way idle preparation does.
    /// The next preparation rebuilds them; a gesture in flight keeps its own.
    func relieveMemoryPressure() {
        guard store?.spaceSwiping != true, !landing else { return }
        invalidatePreparation()
        discardStalePreparation()
    }
    /// A committed finger gesture belongs to its window even if a profile hop replaces
    /// the monitor. Consume its finger and momentum tail until the next beginning.
    private static let committedSwipes = NSHashTable<NSWindow>.weakObjects()
    /// Any claimed gesture's momentum tail, committed or sprung back home: `Swipe.feed`
    /// moves nothing on momentum. Handed to the tab list, its vertical drift dragged the
    /// hidden list past its edge, and it showed rubber-banded once the swipe was over.
    private static let claimedTails = NSHashTable<NSWindow>.weakObjects()
    private var monitor: Any?
    /// Weak, and kept, so `abort` has something to put back when the gesture is taken away
    /// rather than finished.
    private weak var store: TabStore?
    private var watchers: [any NSObjectProtocol] = []
    private var swipe = Spaces.Swipe()
    /// The previous event's timestamp, for the velocity. 0 means "no sample yet".
    private var last: TimeInterval = 0
    /// True while the landing spring is running, so a stray second fingers-up cannot spring
    /// the strip home over the top of it.
    private var landing = false
    private var landingFrom: UUID?
    private var returning = false
    private var pendingSelection: UUID?
    /// Invalidates mount delays and animation completions when input reverses or
    /// replaces a transition. SwiftUI continues from its current presentation value.
    private var transition = UUID()
    /// The strip as it was when this gesture was claimed — every profile's Spaces, which is
    /// what a swipe walks. `store.strip` reads and decodes one `spaces.json` per profile every
    /// time it is touched, and a gesture is a hundred events.
    private var list: [Space] = []

    /// Which way a gesture turned out to be going. Undecided until it has travelled far
    /// enough to have an answer — see `mine`.
    private enum Claim { case undecided, mine, theirs }
    private var claim = Claim.undecided
    private var travelled = (h: CGFloat(0), v: CGFloat(0))

    /// Reduce Motion commits an owned destination and finishes its presentation at once.
    func finishForReducedMotion() {
        guard let store, store.spaceSwiping else { return }
        let host = store.window?.contentView as? BrowserWindowHost
        let destination = host?.takeQueuedSpaceSelection()
            ?? (landing && store.currentSpaceID == landingFrom ? store.spaceGesture.neighbour : nil)
        host?.cancelSpaceSlide()
        transition = UUID()
        pendingSelection = nil
        landing = false
        landingFrom = nil
        returning = false
        forget()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            store.spaceGesture.drag = 0
            store.spacePull = 0
            store.spaceSwiping = false
            if let destination { store.switchTo(space: destination); rebuild() }
        }
    }

    func select(_ space: Space, in store: TabStore) {
        if hasNativePresentation(store), space.id != store.currentSpaceID
            || (store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.isActive == true {
            store.spaceGesture.withPresentationUpdate { selectImmediately(space, in: store) }
        } else { selectImmediately(space, in: store) }
    }

    private func hasNativePresentation(_ store: TabStore) -> Bool {
        store.window?.contentView is BrowserWindowHost && store.spaceGesture.sectionsView != nil
    }

    private func selectImmediately(_ space: Space, in store: TabStore) {
        guard !store.isPrivate, !store.isLittle, !store.isParked else { return }
        let host = store.window?.contentView as? BrowserWindowHost
        host?.clearQueuedSpaceSelection()
        if let slide = host?.spaceSlide, slide.isActive, !Motion.spaceReduced,
           (slide.isDestination(store) && space.id == store.spaceGesture.outgoing?.space.id && space.id != store.currentSpaceID
            || returning && space.id == store.spaceGesture.neighbour?.id),
           slide.resumeTracking(in: store, dx: CGFloat(store.spaceGesture.previewDirection)) != nil {
            // Both endpoints already have captured pixels. Rebase that same pair
            // at its presented position before any cross-profile queueing below.
            land(store.spaceGesture.previewDirection, to: space, width: SidebarWidth.inWindow(store),
                 store: store, animation: Look.spaceSlide, duration: Look.spaceSlideDuration)
            return
        }
        if let host,
           let slide = host.spaceSlide, slide.isDestination(store) {
            // A profile can already own the page while its captured sidebar is landing.
            // Keep exposed rows stable until that leg finishes, just as within a profile.
            if slide.isActive, !Motion.spaceReduced {
                host.queueSpaceSelection(space, after: slide)
                return
            }
            host.cancelSpaceSlide()
        }
        guard !Motion.spaceReduced, store.window != nil else {
            host?.cancelSpaceSlide()
            transition = UUID()
            pendingSelection = nil
            landing = false
            landingFrom = nil
            returning = false
            store.spaceGesture.drag = 0
            store.spaceSwiping = false
            store.cancelCreatingSpace()
            store.switchTo(space: space)
            rebuild()
            return
        }
        if store.spaceSwiping, landing, landingFrom != store.currentSpaceID {
            // Keyboard/menu navigation superseded this preview. The next click owns
            // a fresh transition from the newly selected Space.
            transition = UUID()
            pendingSelection = nil
            landing = false
            landingFrom = nil
            returning = false
            store.spaceDrag = 0
            store.spaceSwiping = false
        }
        if store.spaceSwiping {
            if space.id == (store.spaceGesture.outgoing?.space.id ?? store.currentSpaceID) {
                if let host = store.window?.contentView as? BrowserWindowHost,
                   let slide = host.spaceSlide {
                    store.spaceGesture.drag = slide.offset
                    // A clicked reversal returns the live native surface with its spring;
                    // tearing it down would discard both presented position and wash.
                    if !slide.isActive || !slide.isSource(store) { host.cancelSpaceSlide() }
                }
                if let origin = store.spaceGesture.outgoing?.space {
                    Motion.spaceHandoff { store.switchTo(space: origin) }
                    rebuild()
                }
                settle(store)
                return
            }
            if landing, space.id == store.spaceGesture.neighbour?.id { return }
            if landing || returning, let host, let slide = host.spaceSlide, slide.isActive, slide.isSource(store) {
                // Already exposed incoming rows must not swap underneath a moving strip.
                // Finish that leg, then honor the latest click from its live destination.
                host.queueSpaceSelection(space, after: slide)
                return
            }
            let continuing = landing && pendingSelection == nil
            let previousDirection = store.spaceGesture.previewDirection
            // Keep the presentation offset while replacing the requested destination.
            guard let direction = store.beginSpaceSelection(space),
                  let target = store.spaceGesture.neighbour else { return }
            // The endpoint is already assigned while its presentation is travelling.
            // Reassigning that endpoint creates a zero-length animation whose completion
            // would tear down the moving strip. Its existing completion retires the latest
            // preview; an actual reversal still retargets the offset animation.
            if continuing, direction == previousDirection,
               (store.window?.contentView as? BrowserWindowHost)?.spaceSlide == nil {
                return
            }
            pendingSelection = nil
            land(direction, to: target, width: SidebarWidth.inWindow(store), store: store,
                 animation: Look.spaceSlide, duration: Look.spaceSlideDuration)
            return
        }
        guard let direction = store.beginSpaceSelection(space),
              let target = store.spaceGesture.neighbour else {
            // Deleting the last Space can leave no outgoing sidebar to animate. The
            // remaining profiles' footer buttons must still take the window into a Space.
            store.cancelCreatingSpace()
            store.switchTo(space: space)
            rebuild()
            return
        }
        // The native track mounts both surfaces before starting its animation clock.
        // It does not need the SwiftUI ghost's extra preparation below.
        let anchor = target.profileID == store.profileID
            ? store.spaceGesture.sectionsView : store.spaceGesture.stripView
        if store.window?.contentView is BrowserWindowHost, anchor != nil {
            land(direction, to: target, width: SidebarWidth.inWindow(store), store: store,
                 animation: Look.spaceSlide, duration: Look.spaceSlideDuration)
            return
        }
        // Mount the preview offscreen before animating it into place. In the same update
        // as its insertion, SwiftUI would draw it at the final offset and skip the travel.
        let from = store.currentSpaceID
        // Own the landing from preparation onward. Sidebar removal and resign-key
        // notifications use this same monitor and must not release it for a second switch.
        landing = true
        landingFrom = from
        returning = false
        let selectionID = UUID()
        transition = selectionID
        pendingSelection = selectionID
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak store] in
            guard self.pendingSelection == selectionID else { return }
            self.pendingSelection = nil
            guard let store else { self.landing = false; return }
            guard store.spaceSwiping, store.currentSpaceID == from,
                  store.spaceGesture.neighbour?.id == target.id else {
                self.landing = false
                store.spaceDrag = 0
                store.spaceSwiping = false
                return
            }
            self.land(direction, to: target, width: SidebarWidth.inWindow(store), store: store,
                      animation: Look.spaceSlide, duration: Look.spaceSlideDuration)
        }
    }

    /// Commit the page separately from the sidebar presentation. Profile hops replace
    /// the native host, so they finish this store's gesture before handing over.
    @discardableResult private func activate(_ target: Space, in store: TabStore) -> Bool {
        if target.profileID != store.profileID {
            transition = UUID()
            pendingSelection = nil
            returning = false
            // Keep the departing presentation intact until its host is covered. Its
            // onDisappear monitor must not abort this committed handoff mid-mount.
            landing = true
            let window = store.window
            Motion.spaceHandoff { store.switchTo(space: target) }
            // A refused hop (the Space went away mid-swipe) keeps this window; a real one took it.
            store.applySpaceAppearance()
            landing = false
            landingFrom = nil
            Motion.spaceHandoff {
                store.spaceDrag = 0
                store.spaceSwiping = false
            }
            if let window, let arriving = TabStore.all.first(where: { $0.window === window }) {
                (window.contentView as? BrowserWindowHost)?.spaceSlide?.attach(arriving)
            }
            rebuild()
            return false
        }
        if store.spaceGesture.outgoing == nil, let origin = store.swipeSpace {
            store.spaceGesture.outgoing = store.swipePreview(in: origin)
        }
        // The native surface covers selection while it travels. Keep the live content
        // replacement immediate rather than starting another animation underneath it.
        Motion.spaceHandoff { store.switchTo(space: target) }
        guard store.currentSpaceID == target.id else {
            store.applySpaceAppearance()
            transition = UUID()
            pendingSelection = nil
            landing = false
            landingFrom = nil
            returning = false
            store.spaceDrag = 0
            store.spaceSwiping = false
            return false
        }
        landingFrom = store.currentSpaceID
        rebuild()
        return true
    }

    package func install(_ store: TabStore) {
        guard monitor == nil else { return }
        if let previous = self.store, previous !== store { remove() }
        self.store = store
        if preparationObservers.isEmpty { observePreparation(in: store) }
        installInput(in: store)
        schedulePreparation(in: store)
    }

    private func observePreparation(in store: TabStore) {
        // Search owns the input/animation thread until its dismissal fade ends.
        // Read the publisher's new value: @Published sends before the store changes.
        preparationObservers.append(store.palettePublisher.removeDuplicates().dropFirst().sink { [weak self, weak store] mode in
            guard let self else { return }
            self.cancelPreparation()
            guard mode == nil else { return }
            let delay = Motion.reduced ? 0 : Look.appearDuration
            self.preparationNotBefore = max(self.preparationNotBefore,
                ProcessInfo.processInfo.systemUptime + delay)
            DispatchQueue.main.async { [weak self, weak store] in
                guard let self, let store else { return }
                self.schedulePreparation(in: store)
            }
        })
        // Form and Library transitions can begin without a scroll event. Preserve
        // valid captures, but do not build their replacements underneath this UI.
        preparationObservers.append(Publishers.MergeMany([
            store.$creatingSpace.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            store.libraryOpenPublisher.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            store.libraryGesture.objectWillChange.eraseToAnyPublisher()
        ]).sink { [weak self, weak store] _ in
            self?.extendPreparationQuietInterval()
            DispatchQueue.main.async { [weak self, weak store] in
                guard let self, let store else { return }
                self.schedulePreparation(in: store)
            }
        })
        // Store collections and neighbouring Space metadata can change without updating
        // the geometry anchor. Read their completed state on the next main-loop turn.
        for (publisher, invalidates) in [
            (store.sidebarSnapshotChanges, true),
            (store.spaceGesture.objectWillChange.eraseToAnyPublisher(), false),
            (ProfileManager.shared.objectWillChange.eraseToAnyPublisher(), true)
        ] {
            preparationObservers.append(publisher.sink { [weak self, weak store] _ in
                if invalidates {
                    self?.extendPreparationQuietInterval()
                    self?.invalidatePreparation()
                }
                DispatchQueue.main.async { [weak self, weak store] in
                    guard let self, let store else { return }
                    self.schedulePreparation(in: store)
                }
            })
        }
    }

    private func installInput(in store: TabStore) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown,
            .leftMouseUp, .leftMouseDragged, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self, weak store] event in
            guard !FirstLaunch.isPresenting, let self, let store else { return event }
            // This runs before actions and Library routing. Extend the deadline on
            // every input packet without discarding valid first-swipe surfaces.
            // Not a swipe's own momentum tail: it is swallowed below and moves nothing, but
            // it runs on long after the slide has landed, and each packet held the next
            // slide off again. A second swipe then built both sidebars in its first event.
            let spentTail = event.type == .scrollWheel && !event.momentumPhase.isEmpty && (event.window.map {
                Self.committedSwipes.contains($0) || Self.claimedTails.contains($0)
            } ?? false)
            if event.window === store.window, !spentTail {
                self.postponePreparation(in: store, by: Self.preparationQuietInterval,
                                         preservingSurfaces: true)
            }
            guard event.type == .scrollWheel else { return event }
            // Edge rubber-banding uses SwiftUI's return spring, not a native slide.
            // Inspect scroll-only APIs and neighboring metadata only for this sidebar.
            let batchesPresentation = event.hasPreciseScrollingDeltas
                && self.isOverSidebar(event, store) && self.hasNativePresentation(store)
                && ((store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.isActive == true
                    || store.swipeNeighbour(for: event.scrollingDeltaX) != nil)
            if batchesPresentation { store.spaceGesture.beginPresentationUpdate() }
            defer { if batchesPresentation { store.spaceGesture.endPresentationUpdate() } }
            if event.hasPreciseScrollingDeltas, let window = event.window, window === store.window {
                if event.phase.contains(.began) {
                    Self.committedSwipes.remove(window)
                    Self.claimedTails.remove(window)
                } else if Self.committedSwipes.contains(window) {
                    self.forget()
                    return nil
                } else if !event.momentumPhase.isEmpty, Self.claimedTails.contains(window) {
                    self.forget()
                    return nil
                }
            }
            // Library sits before the first Space. Give its shared navigation handler
            // priority even when AppKit invokes the sidebar's monitor first.
            guard store.librarySwipeMonitor.handle(event, in: store) != nil else { return nil }
            guard self.mine(event, store) else {
                // Keep vertical input with NSScrollView. Its momentum tail and ordinary
                // mouse wheels also postpone hidden layout; horizontal claims retain
                // their prepared surfaces for the very first directional sample.
                if event.scrollingDeltaY != 0,
                   (self.claim == .theirs || !event.hasPreciseScrollingDeltas),
                   self.isOverSidebar(event, store) {
                    self.postponePreparation(in: store, by: 0.18, preservingSurfaces: true)
                }
                return event
            }
            let phase = Self.phase(of: event)
            let width = SidebarWidth.inWindow(store)
            let dt = self.last > 0 ? event.timestamp - self.last : 0
            self.last = event.timestamp
            // The Create a Space form is one slot past the last Space: a swipe back from it
            // is Cancel, the same as ⎋, and a swipe further on is the band. Its offset is
            // never applied — the form does not slide, it goes.
            let creating = store.creatingSpace
            let index = creating ? self.list.count
                : (self.list.firstIndex { $0.id == store.currentSpaceID } ?? 0)
            let count = creating ? self.list.count + 1 : self.list.count
            let creatable = !store.isPrivate && !store.isLittle && !creating
            let out = self.swipe.feed(dx: event.scrollingDeltaX, dt: dt, phase: phase,
                                      width: width, count: count, index: index,
                                      create: creatable)
            if creating {
                if let direction = out.commit, direction < 0 { store.cancelCreatingSpace() }
                if phase == .ended || phase == .cancelled || event.momentumPhase.contains(.ended) { self.forget() }
                return nil
            }
            if let offset = out.offset {
                self.track(offset, width: width, in: store, at: event.timestamp)
            }
            let opensCreation = creatable && (out.commit ?? 0) > 0 && index == self.list.count - 1
            // A committed creation keeps its filled footer slot until the form
            // owns it. Publishing the verdict's zero pull first removes that
            // slot for one layout and makes the existing markers hop sideways.
            if !opensCreation { store.spacePull = out.pull }
            if let direction = out.commit {
                if let window = store.window {
                    Self.committedSwipes.add(window)
                }
                if opensCreation {
                    self.create(store)
                } else {
                    if self.list.indices.contains(index + direction) {
                        self.land(direction, to: self.list[index + direction], width: width, store: store, at: event.timestamp)
                    } else {
                        self.settle(store)
                    }
                }
            } else if phase == .ended || phase == .cancelled, !self.landing {
                // Not while landing: a `.cancelled` followed by an `.ended` would otherwise
                // spring the strip home over the top of the spring taking it the other way.
                self.settle(store)
            }
            // The verdict is what carries the fingers-up event, which has no deltas of its
            // own to be judged on; past the end of the gesture it must not carry the next
            // one. The momentum tail re-decides itself, on deltas that are still going the
            // way the fingers were.
            if phase == .ended || phase == .cancelled || event.momentumPhase.contains(.ended) { self.forget() }
            return nil              // swallowed, so the tab list does not scroll sideways too
        }
        // The fingers can be taken away without an `.ended`: ⌘S hides the sidebar mid-swipe
        // and `mine`'s own guard then drops the rest of the gesture, the window can lose key,
        // the app can deactivate. Each of those leaves the strip parked sideways with
        // `spaceSwiping` stuck true, and nothing short of another swipe would put it back.
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            watchers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] notification in
                    let notifyingWindow = notification.object as? NSWindow
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if name == NSWindow.didResignKeyNotification {
                            guard let window = notifyingWindow,
                                  window === self.store?.window else { return }
                        }
                        self.abort()
                    }
                })
        }
    }

    /// Hiding chrome ends its input lifetime, but not the content of its idle captures.
    /// Structural and protection observers remain live while the sidebar is hidden.
    func suspend() {
        cancelPreparation()
        removeInput()
        if let store, !store.sidebarShown, !store.sidebarPeeking {
            (store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.sidebarDidDisappear(store)
        }
        // A profile's will-set visibility notification can remove its old input
        // before the incoming value is readable. Its attached cover still belongs
        // to the departing monitor; removing this destination's input must not
        // abort that committed landing. Explicit aborts retain their usual effect.
        if let store, let slide = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide,
           slide.isActive, slide.isDestination(store), !slide.isSource(store) {
            forget()
            return
        }
        abort()
    }

    private func removeInput() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
    }

    package func remove() {
        preparationObservers.removeAll()
        preparationPeers.removeAll()
        preparationProfiles.removeAll()
        cancelPreparation()
        preparationNotBefore = 0
        discardPreparation()
        discardStalePreparation()
        suspend()
        store = nil
    }

    /// Everything a finished gesture forgets, without touching the strip: the next gesture
    /// starts from scratch whether this one committed, sprang back or was interrupted.
    private func forget() {
        swipe = Spaces.Swipe()
        claim = .undecided
        travelled = (0, 0)
        last = 0
        list = []
    }

    /// A keyboard or menu switch arriving while a captured slide is mounted (travelling,
    /// or finished and waiting for the live rows to acknowledge it) or a finger swipe is
    /// under way. Retire it as creating a Space does: no captured rows outlive the switch,
    /// and the rest of a finger gesture is consumed rather than landing beside the
    /// commanded Space.
    func yieldToCommandSwitch(in store: TabStore) {
        guard store.spaceSwiping
                || (store.window?.contentView as? BrowserWindowHost)?.spaceSlide != nil else { return }
        // Only a finger this monitor owns has a tail to consume. A slide a command or
        // click started has none, and marking the window would swallow precise scrolling
        // until some later gesture began.
        if claim == .mine, let window = store.window { Self.committedSwipes.add(window) }
        interruptLanding()
        forget()
        (store.window?.contentView as? BrowserWindowHost)?.cancelSpaceSlide()
        Motion.spaceHandoff {
            store.spaceGesture.withPresentationUpdate {
                store.spaceDrag = 0
                store.spacePull = 0
                store.spaceSwiping = false
            }
        }
    }

    /// A new owner revokes both the compositor completion and any queued page activation.
    func interruptLanding() {
        transition = UUID()
        pendingSelection = nil
        landing = false
        landingFrom = nil
        returning = false
    }

    /// The gesture is gone rather than finished: put the strip back where an idle sidebar
    /// has it. A cut, not a spring — the fingers have already left, and there is nothing
    /// left for a spring to be the tail of.
    package func abort() {
        forget()
        (store?.window?.contentView as? BrowserWindowHost)?.clearQueuedSpaceSelection()
        // Several teardown notifications can arrive for the same window. A committed
        // landing keeps ownership until its completion, even after the monitor is removed.
        guard let store, !landing, store.spaceDrag != 0 || store.spaceSwiping else { return }
        (store.window?.contentView as? BrowserWindowHost)?.cancelSpaceSlide()
        store.spaceDrag = 0
        store.spacePull = 0
        store.spaceSwiping = false
    }

    private static func phase(of event: NSEvent) -> Spaces.Swipe.Phase {
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.cancelled) { return .cancelled }
        if event.phase.contains(.ended) { return .ended }
        return .changed
    }

    /// Mount once when the gesture acquires a neighbour, then follow scroll deltas without
    /// asking SwiftUI to render a translated list for every event.
    func track(_ offset: CGFloat, width: CGFloat, in store: TabStore,
               at eventTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if hasNativePresentation(store), store.swipeNeighbour(for: offset) != nil
            || offset == 0 && (store.window?.contentView as? BrowserWindowHost)?.spaceSlide?.isActive == true {
            store.spaceGesture.withPresentationUpdate { trackImmediately(offset, width: width, in: store, at: eventTime) }
        } else { trackImmediately(offset, width: width, in: store, at: eventTime) }
    }

    private func trackImmediately(_ offset: CGFloat, width: CGFloat, in store: TabStore, at eventTime: TimeInterval) {
        guard width > 0 else { return }
        store.spaceSwiping = true
        if offset == 0, let slide = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide,
           slide.isActive, slide.isSource(store) {
            store.spaceGesture.nativeDrag = 0
            slide.track(drag: 0, at: eventTime)
            store.spaceGesture.trackGround?(0)
            return
        }
        let target = store.swipeNeighbour(for: offset)
        let direction = offset < 0 ? 1 : -1
        if let target, !Motion.spaceReduced,
           let slide = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide,
           slide.follows(target, direction: direction) {
            store.spaceGesture.nativeDrag = offset
            slide.track(drag: offset, at: eventTime)
            store.spaceGesture.trackGround?(Double(min(1, abs(offset / width))))
            return
        }
        store.spaceGesture.nativeDrag = nil
        if target == nil { (store.window?.contentView as? BrowserWindowHost)?.cancelSpaceSlide() }
        store.spaceDrag = offset
        guard target != nil, !Motion.spaceReduced,
              let host = store.window?.contentView as? BrowserWindowHost,
              let target = store.spaceGesture.neighbour,
              let origin = store.spaceGesture.outgoing?.space else { return }
        let includesFavorites = target.profileID != store.profileID
        guard let anchor = includesFavorites ? store.spaceGesture.stripView : store.spaceGesture.sectionsView else { return }
        let frame = anchor.convert(anchor.bounds, to: host)
        if let slide = takePreparedSlide(origin: origin, target: target, direction: direction,
                                         frame: frame, width: width, in: store) {
            host.beginSpaceSlide(slide)
            slide.isHidden = false
            slide.track(drag: offset, at: eventTime)
            store.spaceGesture.nativeDrag = offset
            return
        }
        let slide = ProfileSpaceSlide(frame: frame,
            outgoing: store.swipePreview(in: origin, includingFavorites: includesFavorites),
            incoming: store.swipePreview(in: target), drag: offset, direction: direction,
            source: store, includesFavorites: includesFavorites, travelWidth: width)
        host.beginSpaceSlide(slide)
        slide.prepare()
        slide.track(drag: offset, at: eventTime)
        store.spaceGesture.nativeDrag = offset
    }

    /// Continue the captured sidebar to rest while selecting the committed page underneath.
    func land(_ direction: Int, to target: Space, width: CGFloat, store: TabStore,
              animation: Animation = Look.spaceLanding, duration: TimeInterval = Look.spaceLandingDuration,
              at eventTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if hasNativePresentation(store) {
            store.spaceGesture.withPresentationUpdate {
                landImmediately(direction, to: target, width: width, store: store, animation: animation, duration: duration, at: eventTime)
            }
        } else {
            landImmediately(direction, to: target, width: width, store: store, animation: animation, duration: duration, at: eventTime)
        }
    }

    private func landImmediately(_ direction: Int, to target: Space, width: CGFloat, store: TabStore,
                                 animation: Animation, duration: TimeInterval, at eventTime: TimeInterval) {
        let token = UUID()
        transition = token
        pendingSelection = nil
        returning = false
        // Reduced motion changes both content and sidebar immediately.
        guard !Motion.spaceReduced else {
            landing = false
            landingFrom = nil
            store.spaceDrag = 0
            store.spaceSwiping = false
            store.switchTo(space: store.spaceGesture.neighbour ?? target)
            rebuild()
            return
        }
        landing = true
        landingFrom = store.currentSpaceID
        let destination = store.spaceGesture.neighbour ?? target
        store.spaceGesture.colourDuration = duration
        let includesFavorites = destination.profileID != store.profileID
        let finish: () -> Void = { [weak self, weak store] in
            guard let self, self.transition == token, let store else { return }
            if store.window != nil, store.currentSpaceID == self.landingFrom,
               let target = store.spaceGesture.neighbour, target.id != store.currentSpaceID {
                _ = self.activate(target, in: store)
            }
            self.landing = false
            self.landingFrom = nil
            Motion.spaceHandoff {
                store.spaceDrag = 0
                store.spaceSwiping = false
            }
        }
        let host = store.window?.contentView as? BrowserWindowHost
        let active = host?.spaceSlide.flatMap { $0.isActive ? $0 : nil }
        let origin = store.spaceGesture.outgoing?.space ?? store.swipeSpace
        let nativeSlide: ProfileSpaceSlide?
        // A profile can already own captured rows before its replacement live
        // anchor mounts. Reusing that cover needs no new geometry or fallback.
        if let active, origin != nil, active.follows(destination, direction: direction) {
            nativeSlide = active
        } else if let host,
                  let anchor = (includesFavorites ? store.spaceGesture.stripView : store.spaceGesture.sectionsView),
                  let origin {
            let frame = anchor.convert(anchor.bounds, to: host)
            let presentationOffset = store.spaceGesture.outgoingView?.layer?.presentation().map {
                $0.convert(.zero, to: host.layer?.presentation()).x - frame.minX
            }
            let drag = active?.offset ?? presentationOffset ?? store.spaceDrag
            let slide: ProfileSpaceSlide
            if drag == 0,
               let prepared = takePreparedSlide(origin: origin, target: destination, direction: direction,
                                                frame: frame, width: width, in: store) {
                slide = prepared
                host.beginSpaceSlide(slide, preservingGround: true)
                slide.isHidden = false
                // Idle captures already stand at zero. Keep in-flight retargets on
                // their existing path and do not manufacture finger velocity for clicks.
            } else {
                slide = ProfileSpaceSlide(frame: frame,
                    outgoing: store.swipePreview(in: origin, includingFavorites: includesFavorites),
                    incoming: store.swipePreview(in: destination), drag: drag,
                    direction: direction, source: store, includesFavorites: includesFavorites,
                    travelWidth: width)
                host.beginSpaceSlide(slide, preservingGround: true)
            }
            nativeSlide = slide
        } else {
            nativeSlide = nil
        }
        // Arc cuts the lights, address and tiles to a light or dark Space's ink as the fingers
        // leave, with the strip still mid-travel. Waiting for the page's layout, the cut came
        // as the rows settled and read as a flash. The ground under them blends throughout.
        func switchInk(to space: Space) {
            guard let window = store.window else { return }
            let wasDark = window.effectiveAppearance.isDark
            store.applySpaceAppearance(of: space)
            guard window.effectiveAppearance.isDark != wasDark else { return }
            host?.layoutDisplayedProfile()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        if let slide = nativeSlide {
            // Scroll events retain their input clock through synchronous native work.
            // Click callers use invocation time and still expire stale finger input.
            slide.armLanding(to: destination, at: eventTime, completion: finish)
            // Keep native presentation as the footer/tint source across release. Updating
            // the hidden SwiftUI endpoint must not reset it to the first finger sample.
            Motion.spaceHandoff { store.spaceGesture.drag = -CGFloat(direction) * width }
            if includesFavorites, let host {
                // The captured rows already contain both endpoints. Commit their
                // travel before restoring/layouting the destination browser: hidden
                // profile preparation blocks the input action and delays the first
                // moving frame, then repeats layout when the profile is exposed.
                slide.start(duration: duration, completion: finish)
                DispatchQueue.main.async { [weak self, weak store, weak host, weak slide] in
                    guard let self, self.transition == token, let store, let host, let slide,
                          slide.isActive, host.spaceSlide === slide,
                          store.currentSpaceID == self.landingFrom,
                          store.spaceGesture.neighbour?.id == destination.id else { return }
                    // The input's batched visibility publication has now completed.
                    // Send its captured curve to the compositor before live layout.
                    CATransaction.flush()
                    switchInk(to: destination)
                    let window = store.window
                    _ = self.activate(destination, in: store)
                    guard let window, host.window === window, host.spaceSlide === slide,
                          slide.isActive,
                          TabStore.all.contains(where: { $0.window === window && $0.currentSpaceID == destination.id }) else {
                        slide.cancel()
                        return
                    }
                    host.layoutDisplayedProfile()
                    window.displayIfNeeded()
                    CATransaction.flush()
                }
            } else {
                // Within a profile, send the captured travel to the compositor first,
                // then commit the switch before returning (the immediate contract of
                // select/land) and lay out the live destination under the moving rows.
                // The compositor keeps the committed travel moving through that layout
                // (tens of milliseconds), which used to hold the first moving frame.
                // A flush after the switch would run AppKit's display cycle, laying the
                // whole window out before the travel was committed.
                guard let host, let window = store.window, host.window === window else { slide.cancel(); return }
                // The covered live rows hide in the commit that starts the travel. Flushed
                // first, the travel slid over them, still drawn, until the switch's layout.
                store.spaceGesture.publishPendingPresentation()
                host.layoutDisplayedProfile()
                slide.start(duration: duration, completion: finish)
                CATransaction.flush()
                switchInk(to: destination)
                _ = self.activate(destination, in: store)
                guard self.transition == token, host.spaceSlide === slide, slide.isActive,
                      host.window === window, store.currentSpaceID == destination.id else {
                    slide.cancel()
                    return
                }
                host.layoutDisplayedProfile()
                window.displayIfNeeded()
                CATransaction.flush()
            }
        } else {
            if let host = store.window?.contentView as? BrowserWindowHost,
               let slide = host.spaceSlide, slide.isSource(store) {
                store.spaceGesture.drag = slide.offset
                host.cancelSpaceSlide()
            }
            // Retire the fallback only after its actual animation is removed. A
            // wall-clock timer can beat SwiftUI's delayed start under main-thread load.
            Motion.space(animation, completionCriteria: .removed) {
                store.spaceGesture.drag = -CGFloat(direction) * width
            } completion: { [self, store] in
                guard let window = store.window else { finish(); return }
                _ = SpaceLandingFrame(window: window, ready: { [weak self, weak store] in
                    guard let self, self.transition == token, let store,
                          let moving = store.spaceGesture.outgoingView,
                          let resting = includesFavorites ? store.spaceGesture.stripView : store.spaceGesture.sectionsView,
                          moving.window === window, resting.window === window else { return true }
                    guard let root = window.contentView?.layer,
                          let presentedRoot = root.presentation(),
                          let presented = moving.layer?.presentation(),
                          let stationary = resting.layer else { return false }
                    let target = stationary.convert(.zero, to: root).x - CGFloat(direction) * width
                    return abs(presented.convert(.zero, to: presentedRoot).x - target) < 0.125
                }, completion: finish)
            }
        }
    }

    /// The plus is full: the form takes the sidebar, and the strip, which only banded,
    /// goes home underneath it. Nothing is made yet — Create Space is a button.
    private func create(_ store: TabStore) {
        store.beginCreatingSpace()
    }

    /// The form replaces the strip, so retire its gesture before removing its hosting
    /// graph. A return animation on that disappearing graph may never complete.
    func prepareForCreation(in store: TabStore) {
        if store.spaceSwiping, let window = store.window { Self.committedSwipes.add(window) }
        interruptLanding()
        forget()
        (store.window?.contentView as? BrowserWindowHost)?.cancelSpaceSlide()
        Motion.spaceHandoff {
            store.spaceGesture.withPresentationUpdate {
                store.spaceDrag = 0
                store.spacePull = 0
                store.spaceSwiping = false
            }
        }
    }

    /// Not far enough, or nowhere to go: the strip goes home.
    private func settle(_ store: TabStore) {
        // The model already has the zero endpoint while its presentation returns.
        // Keep that completion instead of creating a zero-length second animation.
        guard !returning else { return }
        let token = UUID()
        transition = token
        pendingSelection = nil
        landing = false
        landingFrom = nil
        Motion.space(Look.spaceSpring) { store.spacePull = 0 }
        // Even a zero target can be in flight (or waiting for its mount delay).
        guard !Motion.spaceReduced else {
            store.spaceDrag = 0
            store.spaceSwiping = false
            return
        }
        returning = true
        store.spaceGesture.colourDuration = 0.16
        if let slide = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide,
           slide.isActive, slide.isSource(store) {
            Motion.spaceHandoff { store.spaceGesture.drag = 0 }
            slide.start(duration: 0.16, returning: true) { [weak self, weak store] in
                guard let self, self.transition == token else { return }
                self.returning = false
                store?.spaceSwiping = false
            }
            return
        }
        if store.spaceGesture.drag == 0, store.spaceGesture.nativeDrag == nil {
            // A claimed beginning can end before any travel. With no native surface
            // or SwiftUI displacement there is no animation completion to wait for.
            returning = false
            store.spaceSwiping = false
            return
        }
        store.spaceGesture.nativeDrag = nil
        Motion.space(Look.spaceReturn) { store.spaceGesture.drag = 0 } completion: { [weak store] in
            guard self.transition == token else { return }
            self.returning = false
            guard let store else { return }
            store.spaceSwiping = false
        }
    }

    /// A horizontal trackpad swipe, over this window's sidebar, decided once per gesture.
    /// Everything else — a mouse wheel, a scroll down the tab list, a scroll over the page,
    /// anything while the Library panel is over the sidebar — is left
    /// alone for whoever it was meant for.
    func mine(_ event: NSEvent, _ store: TabStore) -> Bool {
        // Above the guard on purpose: a gesture that starts over the page card still has to
        // clear the last one's verdict, or a swipe made over the sidebar goes on claiming
        // events long after the fingers have moved somewhere else.
        if event.phase.contains(.began) {
            forget()
        }
        let slide = (store.window?.contentView as? BrowserWindowHost)?.spaceSlide
        let ownsLanding = slide.map { $0.isActive && ($0.isSource(store) || $0.isDestination(store)) } ?? false
        guard !store.spaceSwiping || claim == .mine || ownsLanding,
              event.hasPreciseScrollingDeltas, let window = event.window, isOverSidebar(event, store)
        else { return false }
        switch claim {
        case .mine:   return true
        case .theirs: return false
        case .undecided: break
        }
        if store.spaceGesture.isOverScrollingFooter(event) {
            claim = .theirs
            return false
        }
        travelled.h += abs(event.scrollingDeltaX)
        travelled.v += abs(event.scrollingDeltaY)
        guard let sideways = Spaces.Swipe.sideways(horizontal: travelled.h, vertical: travelled.v) else { return false }
        claim = sideways ? .mine : .theirs
        guard claim == .mine else { return false }
        Self.claimedTails.add(window)
        NativeSidebarLiveScroll.end(in: window)
        // A momentum tail is claimed only to be consumed: no fingers are down to carry a
        // caught slide on. Catching the return of a short flick with it stopped that
        // return where it was, with nothing left to restart it.
        let catchesLanding = ownsLanding && event.momentumPhase.isEmpty
        if catchesLanding { (window.contentView as? BrowserWindowHost)?.clearQueuedSpaceSelection() }
        var resumedOffset: CGFloat = 0
        if catchesLanding, let offset = slide?.resumeTracking(in: store, dx: event.scrollingDeltaX) {
            resumedOffset = offset
        } else if catchesLanding {
            // A distinct horizontal gesture can begin before the preceding landing
            // reaches rest. Retire that owned leg only after axis lock; unrelated page
            // and vertical scrolling must leave its presentation alone.
            slide?.finish()
            interruptLanding()
            Motion.spaceHandoff {
                store.spaceDrag = 0
                store.spaceSwiping = false
            }
            guard store.window === window else { return false }
        }
        // The first claimed event is the gesture's beginning as far as the state machine is
        // concerned: the `.began` that opened it carried no deltas and went to the tab list.
        swipe = Spaces.Swipe(startingAt: resumedOffset)
        last = 0
        list = store.strip
        return true
    }

    private func isOverSidebar(_ event: NSEvent, _ store: TabStore) -> Bool {
        // A Library still landing open already owns the sidebar's gestures, as an open one does.
        guard let window = event.window, window === store.window, !store.libraryOpen,
              !store.librarySwipeMonitor.intendsOpen(in: store),
              store.sidebarShown || (window as? VaneWindow)?.peekingSidebar == true else { return false }
        let inset = store.sidebarShown ? 0 : Look.floatingSidebarGap
        let bounds = window.contentView.map { $0.convert($0.bounds, to: nil) }
            ?? NSRect(origin: .zero, size: window.frame.size)
        return NSRect(x: bounds.minX + inset, y: bounds.minY + inset,
                      width: SidebarWidth.inWindow(store),
                      height: max(0, bounds.height - 2 * inset)).contains(event.locationInWindow)
    }
}

@MainActor final class SpaceLandingFrame: NSObject {
    private var link: CADisplayLink?
    private var completion: (() -> Void)?
    private var timeout: DispatchWorkItem?
    private var frames = 0
    private weak var window: NSWindow?
    private let ready: (() -> Bool)?

    init(window: NSWindow, ready: (() -> Bool)? = nil, completion: @escaping () -> Void) {
        self.window = window
        self.ready = ready
        self.completion = completion
        super.init()
        guard let screen = window.screen ?? NSScreen.main else {
            DispatchQueue.main.async { self.finish() }
            return
        }
        // A screen link keeps ticking if the window is hidden or detached meanwhile.
        let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
        scheduleTimeout()
    }

    private func scheduleTimeout() {
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A visible fallback must acknowledge its actual endpoint. Only a lost
            // display/owner can use the bounded liveness fallback instead.
            if let ready = self.ready, let window = self.window,
               window.isVisible, window.screen != nil, !ready() {
                self.scheduleTimeout()
            } else { self.finish() }
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: timeout)
    }

    @objc private func frame(_ link: CADisplayLink) {
        frames += 1
        // Native retirement crosses a complete display interval. SwiftUI fallback
        // retirement instead acknowledges its exact outgoing presentation owner.
        if ready?() ?? (frames >= 2) { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        timeout?.cancel()
        timeout = nil
        let completion = completion
        self.completion = nil
        completion?()
    }
}

// MARK: - Pull to create

/// Arc's plus at the sidebar's edge: a ring that fills as the fingers pull past the last
/// Space, then a solid circle ready to release. Overlaid on the sidebar's scroll view, trailing
/// and centred, so it sits where the pull is coming from.
struct PullPlus: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject private var gesture: SpaceGesture

    package init(store: TabStore) { gesture = store.spaceGesture }

    var body: some View {
        let pull = gesture.pull
        let ring = min(1, pull)
        let solid = max(0, pull - 1)
        ZStack {
            Circle().fill(chromeTheme.barFill)
            // The second stage: the circle fills from the centre out, and only a full one
            // makes a Space. The plus turns dark against it so it stays a plus.
            Circle().fill(Look.inkPrimary).scaleEffect(solid)
            Circle().stroke(Look.inkTertiary, lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: ring)
                .stroke(Look.inkPrimary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                .foregroundStyle(solid > 0.5 ? chromeTheme.barFill : Look.inkPrimary)
        }
        .frame(width: Look.pullPlus, height: Look.pullPlus)
        // Rides in from the edge with the first stage, and is gone the moment it is over:
        // the ring is the progress, not a control.
        .offset(x: Look.pullPlus / 2 - ring * Look.pullPlus)
        .opacity(pull > 0 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Arc's Create a Space: the sidebar's sections give way to a name, a profile, a theme and
/// two buttons. Shown only while a Space is being created; the form itself lives in
/// VaneSpaceTools (`SidebarToolsHooks.createSpaceForm`). Not observing the store here, so
/// the hook is called when the form appears, not on every store change.
struct CreateSpaceForm: View {
    let store: TabStore

    var body: some View { SidebarToolsHooks.createSpaceForm(store) }
}
