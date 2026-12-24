import AppKit
import Combine
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar's bottom row held by AppKit: the Library glyph, the Spaces strip and `+`,
/// laid out as the SwiftUI row's `HStack` of the three did — `Look.inset`
/// apart, the two buttons a footer control square and the row a footer high.
///
/// SwiftUI's row observed the store, so every tab opened or archived and every Space switch
/// re-evaluated it, the strip's every dot included, inside the window's one big update.
/// Here the strip is AppKit's: each dot is a view of its own over the marker ink
/// `SpaceFooterPresentation` already drew, and a Space switch reaches it as one published
/// id. The Library glyph and `+` stay SwiftUI's, each in a host of its own that is handed
/// new values only when what it draws changes; so do each dot's menu, popovers and sheet.
struct NativeBottomRow: NSViewRepresentable {
    let store: TabStore
    let downloadsHover: DownloadsHover
    let hasPreviewItems: Bool
    let preparePreview: () -> Bool
    /// Mac style's footer: the Spaces alone in a glass dock, `+` up beside the address.
    var macDock = false
    /// Mac style sizes the strip (item width, footer height) even without the dock, as with
    /// the toolbar shown. Read where the parent's body builds this, so a switch re-runs it.
    var macStyle = Look.mac
    @Environment(\.spaceFooterPresentation) private var presentation
    @Environment(\.spaceChromeTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.windowDragGroundInSidebar) private var inSidebar
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sidebarRetainsControls) private var retainsControls
    @Environment(\.feel02PressFeedbackEnabled) private var pressFeedback

    func makeNSView(context: Context) -> NativeBottomRowView { NativeBottomRowView() }

    func updateNSView(_ view: NativeBottomRowView, context: Context) {
        view.configure(store: store, hover: downloadsHover, hasPreviewItems: hasPreviewItems,
                       preparePreview: preparePreview, presentation: presentation,
                       environment: .init(theme: theme, colorScheme: colorScheme, inSidebar: inSidebar,
                                          enabled: enabled, reduceMotion: reduceMotion,
                                          retainsControls: retainsControls, pressFeedback: pressFeedback,
                                          mac: macStyle),
                       macDock: macDock)
    }

    /// The buttons' square: the row stands in a footer-high frame, overhanging it as the
    /// `HStack` of 32 pt buttons did.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeBottomRowView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? Look.sidebarWidth - Look.inset * 2
        return CGSize(width: width, height: Look.footerControl)
    }

    static func dismantleNSView(_ view: NativeBottomRowView, coordinator: ()) { view.detach() }
}

/// What the sidebar's environment says, handed to the row's SwiftUI parts.
struct NativeFooterEnvironment: Equatable {
    var theme = SpaceChromeTheme()
    var colorScheme = ColorScheme.dark
    var inSidebar = false
    var enabled = true
    var reduceMotion = false
    var retainsControls = false
    var pressFeedback = true
    /// Interface style › Mac: a change re-lays the row and refreshes the strip.
    var mac = false

    /// The strip animates except with reduced motion or Battery Saver.
    @MainActor var animates: Bool { !reduceMotion && !BatterySaver.shared.isActive }
}

@MainActor final class NativeBottomRowView: NSView {
    private weak var store: TabStore?
    private weak var hover: DownloadsHover?
    private var hasPreviewItems = false
    private var preparePreview: () -> Bool = { false }
    private var environment = NativeFooterEnvironment()
    private var editingSpace: UUID?

    let strip = NativeSpaceStripView()
    let libraryHost: NSHostingView<NativeLibraryButtonHost>
    let newSpaceHost: NSHostingView<NativeNewSpaceButtonHost>
    private var shownLibrary: NativeLibraryButtonHost.Inputs?
    private var shownNewSpace: NativeNewSpaceButtonHost.Inputs?
    private var storeWatch: Set<AnyCancellable> = []
    private var macDock = false
    /// Mac style's dock: its glass, and the downloads that bring the Library glyph back.
    private(set) var dockGlass: NSHostingView<MacDockGlass>?
    private var downloadsWatch: AnyCancellable?
    private var downloading = false
    /// Where the dock is or is moving to, and whether its next move slides.
    private var dockFrame: CGRect?
    private var dockSlides = false

    override var isFlipped: Bool { true }

    init() {
        libraryHost = NSHostingView(rootView: NativeLibraryButtonHost(inputs: .init(), preparePreview: { false }))
        newSpaceHost = NSHostingView(rootView: NativeNewSpaceButtonHost(inputs: .init()))
        super.init(frame: NSRect(x: 0, y: 0, width: Look.sidebarWidth - Look.inset * 2, height: Look.footerControl))
        wantsLayer = true
        setAccessibilityElement(false)
        libraryHost.sizingOptions = []
        libraryHost.safeAreaRegions = []
        newSpaceHost.sizingOptions = []
        newSpaceHost.safeAreaRegions = []
        // Reading order, as the row's HStack gives it.
        addSubview(libraryHost)
        addSubview(strip)
        addSubview(newSpaceHost)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(store: TabStore, hover: DownloadsHover, hasPreviewItems: Bool, preparePreview: @escaping () -> Bool,
                   presentation: SpaceFooterPresentation?, environment: NativeFooterEnvironment, macDock: Bool = false) {
        self.preparePreview = preparePreview
        let storeChanged = self.store !== store
        if storeChanged { observe(store) }
        if self.macDock != macDock || (macDock && storeChanged) { setDock(macDock, store: store) }
        self.hover = hover
        self.hasPreviewItems = hasPreviewItems
        if self.environment.mac != environment.mac { needsLayout = true }
        self.environment = environment
        // A private window has no Spaces — Arc's incognito has none either — so there is
        // nothing to draw dots for and nothing a `+` could make. The row keeps its height
        // regardless: nothing in the sidebar's chrome may come and go.
        let spaces = !store.isPrivate
        strip.isHidden = !spaces
        newSpaceHost.isHidden = !spaces || macDock
        dockGlass?.isHidden = !spaces || !macDock
        if spaces { strip.configure(store: store, presentation: presentation, environment: environment) }
        updateLibrary()
        updateNewSpace()
    }

    func detach() {
        storeWatch.removeAll()
        downloadsWatch = nil
        strip.detach()
        store = nil
        shownLibrary = nil
        shownNewSpace = nil
        libraryHost.rootView = NativeLibraryButtonHost(inputs: .init(), preparePreview: { false })
        newSpaceHost.rootView = NativeNewSpaceButtonHost(inputs: .init())
    }

    private func setDock(_ on: Bool, store: TabStore) {
        macDock = on
        downloadsWatch = nil
        downloading = false
        strip.docked = on
        dockFrame = nil
        strip.fitChanged = on ? { [weak self] animated in
            self?.dockSlides = animated
            self?.needsLayout = true
        } : nil
        if on {
            if dockGlass == nil {
                let glass = NSHostingView(rootView: MacDockGlass())
                glass.sizingOptions = []
                glass.safeAreaRegions = []
                glass.setAccessibilityElement(false)
                addSubview(glass, positioned: .below, relativeTo: strip)
                dockGlass = glass
            }
            // The Library is ⇧⌘L and the Archive menu; its button comes back only to show a
            // download's progress ring, then goes again.
            let downloads = DownloadLibrary.library(for: store.profileID)
            let read = { [weak self, weak downloads] in
                guard let self, let downloads else { return }
                let now = downloads.items.contains { $0.state == .running }
                guard now != downloading else { return }
                downloading = now
                // Its button is going, and the pointer's exit may never come.
                if !now { hover?.dismiss() }
                needsLayout = true
            }
            read()
            // Fires before the change lands: read it on the next turn.
            downloadsWatch = downloads.objectWillChange.sink { _ in DispatchQueue.main.async { read() } }
        }
        needsLayout = true
    }

    private func observe(_ store: TabStore) {
        self.store = store
        storeWatch.removeAll()
        editingSpace = store.editingSpace
        // The editor `+` opens on a Space it made hangs off `+`.
        store.$editingSpace.dropFirst().sink { [weak self] id in
            guard let self, editingSpace != id else { return }
            editingSpace = id
            updateNewSpace()
        }.store(in: &storeWatch)
    }

    private func updateLibrary() {
        let inputs = NativeLibraryButtonHost.Inputs(store: store, hover: hover, hasPreviewItems: hasPreviewItems,
                                                    environment: environment)
        guard inputs != shownLibrary else { return }
        shownLibrary = inputs
        libraryHost.rootView = NativeLibraryButtonHost(inputs: inputs, preparePreview: { [weak self] in
            self?.preparePreview() ?? false
        })
    }

    private func updateNewSpace() {
        // Docked, Create is elsewhere, and the new Space's editor hangs off that one alone.
        let inputs = NativeNewSpaceButtonHost.Inputs(store: store?.isPrivate == false && !macDock ? store : nil,
                                                     editingSpace: editingSpace, environment: environment)
        guard inputs != shownNewSpace else { return }
        shownNewSpace = inputs
        newSpaceHost.rootView = NativeNewSpaceButtonHost(inputs: inputs)
    }

    // MARK: Layout

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    /// `[Library] [strip] [+]`, `Look.inset` apart; the strip a footer high in the middle of
    /// the buttons' square.
    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        let control = Look.footerControl
        let width = bounds.width
        libraryHost.frame = CGRect(x: 0, y: 0, width: control, height: control)
        libraryHost.isHidden = macDock && !downloading
        if macDock {
            // As wide as its Spaces, up to the whole footer, and centred in it.
            let left = downloading ? control + Look.inset : 0
            let available = max(0, width - left - Look.macCapsuleInset * 2)
            strip.availableWidth = available
            let fitted = min(available, strip.fittedWidth)
            let x = pixel(left + Look.macCapsuleInset + (available - fitted) / 2)
            placeDock(CGRect(x: x, y: (control - Look.footer) / 2, width: fitted, height: Look.footer))
            return
        }
        newSpaceHost.frame = CGRect(x: pixel(width - control), y: 0, width: control, height: control)
        let left = control + Look.inset
        strip.frame = CGRect(x: left, y: (control - Look.footer) / 2,
                             width: max(0, pixel(width - control - Look.inset) - left), height: Look.footer)
    }

    /// The strip and its glass together, sliding when a Space comes or goes.
    private func placeDock(_ frame: CGRect) {
        let slides = dockSlides && dockFrame != nil && window != nil
        dockSlides = false
        guard frame != dockFrame else { return }
        dockFrame = frame
        let glass = frame.insetBy(dx: -Look.macCapsuleInset, dy: 0)
        guard slides else {
            strip.frame = frame
            dockGlass?.frame = glass
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Look.quickSeconds
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            strip.animator().frame = frame
            dockGlass?.animator().frame = glass
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.landDock() }
        }
    }

    /// A resize during a slide moved the dock elsewhere, but the slide ran on.
    private func landDock() {
        guard let frame = dockFrame, strip.frame != frame else { return }
        strip.frame = frame
        dockGlass?.frame = frame.insetBy(dx: -Look.macCapsuleInset, dy: 0)
    }

    // The row's bare ground drags the window, as the SwiftUI row's empty stack let it.
    // Hidden, the sidebar keeps its native frame over the page (see `NativeAddressPillView`).
    override func hitTest(_ point: NSPoint) -> NSView? {
        if environment.inSidebar && LibrarySidebarCover.hidesSidebar(in: window) { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

// MARK: - The SwiftUI buttons

/// `LibraryButton`, in a host of its own: its download ring and fill follow the Library's
/// own objects, never the store.
struct NativeLibraryButtonHost: View {
    struct Inputs: Equatable {
        var store: TabStore?
        var hover: DownloadsHover?
        var hasPreviewItems = false
        var environment = NativeFooterEnvironment()

        static func == (a: Inputs, b: Inputs) -> Bool {
            a.store === b.store && a.hover === b.hover && a.hasPreviewItems == b.hasPreviewItems
                && a.environment == b.environment
        }
    }

    let inputs: Inputs
    let preparePreview: () -> Bool

    var body: some View {
        if let store = inputs.store, let hover = inputs.hover {
            LibraryButton(store: store, archive: Archive.shared(for: store.profileID),
                          downloads: DownloadLibrary.library(for: store.profileID),
                          hover: hover, hasPreviewItems: inputs.hasPreviewItems, preparePreview: preparePreview)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .nativeFooterEnvironment(inputs.environment, store: store)
        }
    }
}

/// `NewSpaceButton`, in a host of its own, handed the one store value it draws.
struct NativeNewSpaceButtonHost: View {
    struct Inputs: Equatable {
        var store: TabStore?
        var editingSpace: UUID?
        var environment = NativeFooterEnvironment()

        static func == (a: Inputs, b: Inputs) -> Bool {
            a.store === b.store && a.editingSpace == b.editingSpace && a.environment == b.environment
        }
    }

    let inputs: Inputs

    var body: some View {
        if let store = inputs.store {
            NewSpaceButton(store: store, editingSpace: inputs.editingSpace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .nativeFooterEnvironment(inputs.environment, store: store)
        }
    }
}

extension View {
    /// What the sidebar's environment held for the row, inside a host of its own: the
    /// row's font, the Space's chrome, and the window's objects its panels read.
    func nativeFooterEnvironment(_ environment: NativeFooterEnvironment, store: TabStore) -> some View {
        self
            .font(.system(size: 17, weight: .medium))
            .environment(\.spaceChromeTheme, environment.theme)
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.windowDragGroundInSidebar, environment.inSidebar)
            .environment(\.sidebarRetainsControls, environment.retainsControls)
            .environment(\.feel02PressFeedbackEnabled, environment.pressFeedback)
            .disabled(!environment.enabled)
            .tint(environment.theme.accent)
            .accentColor(environment.theme.accent)
            .vaneMotionPolicy()
            .environmentObject(store)
            .environmentObject(store.spaceGesture)
            .environmentObject(ProfileManager.shared)
    }
}

// MARK: - The strip

/// Which dot's panel is open: the icon picker, the theme editor or the Live Folder sheet.
/// *Which* dot, not whether one is: each dot presents its own.
@MainActor final class NativeSpaceDotPanels: ObservableObject {
    @Published var icons: UUID?
    @Published var theme: UUID?
    @Published var live: UUID?

    var anyOpen: Bool { icons != nil || theme != nil || live != nil }
    func open(for id: UUID) -> Bool { icons == id || theme == id || live == id }
}

/// The Spaces strip in its horizontal scroll view: the strip's dots, the pull's new dot, the
/// strip's scrolling to the Space on screen and its density (`SpaceStripLayout`).
@MainActor final class NativeSpaceStripView: NSView {
    let scroll = NativeSpaceStripScrollView()
    let content = NativeSpaceStripContent()
    let newDot = NativeNewSpaceDotView()
    let panels = NativeSpaceDotPanels()
    /// In the strip's order as drawn, a drag's preview order included.
    private(set) var dots: [NativeSpaceDotView] = []
    private var leaving: [NativeSpaceDotView] = []
    private(set) var layout = SpaceStripLayout(count: 0, availableWidth: 0)
    private(set) weak var store: TabStore?
    private weak var windowPresentation: SpaceFooterPresentation?
    /// Only outside a browser window (a test's bare host): one of the strip's own.
    private var ownPresentation: SpaceFooterPresentation?
    var presentation: SpaceFooterPresentation? { windowPresentation ?? ownPresentation }
    private(set) var environment = NativeFooterEnvironment()
    private(set) var currentSpaceID: UUID?
    /// The strip's order before any drag, which a dot reorder is measured against.
    private(set) var stripIDs: [UUID] = []
    private var creating = false
    private var lit = 0.0
    private var shownOrder: [UUID]?
    private var laidOutWidth: CGFloat = 0
    private var showIcons = true
    private var iconScale = 1.0
    private(set) var profileVisible = true
    private(set) var dragging = false
    private var configured = false
    private var scrolledInitially = false
    private var refreshQueued = false
    private var storeWatch: Set<AnyCancellable> = []
    private var windowWatch: AnyCancellable?
    private var appWatch: Set<AnyCancellable> = []
    /// In Mac style's dock: the strip is only as wide as its Spaces, inside a capsule, with
    /// a bubble behind the Space on screen.
    var docked = false {
        didSet {
            guard docked != oldValue else { return }
            layer?.cornerRadius = docked ? Look.footer / 2 : 0
            layer?.masksToBounds = docked
            if docked, bubble.superview == nil { content.addSubview(bubble, positioned: .below, relativeTo: nil) }
            else if !docked { bubble.removeFromSuperview() }
            if configured { refresh() }
        }
    }
    /// The room the dock has; its density follows this, not the width it ends up with.
    var availableWidth: CGFloat? {
        didSet { if availableWidth != oldValue, configured { refresh() } }
    }
    /// The slots' total width changed, so the dock around them must.
    var fitChanged: ((_ animated: Bool) -> Void)?
    private(set) var fittedWidth: CGFloat = 0
    /// The room the dock was last laid out for.
    private var laidOutRoom: CGFloat?
    /// Where a resize wanted the dock scrolled while a glide was still running.
    private var missedScroll: NSPoint?
    /// The width the dock settles at around `slots`, which it may still be sliding to.
    private func dockedWidth(_ slots: CGFloat) -> CGFloat { min(availableWidth ?? bounds.width, slots) }
    private var visibleWidth: CGFloat { docked ? dockedWidth(fittedWidth) : scroll.contentView.bounds.width }
    let bubble = MacSpaceBubbleView()

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: Look.footer))
        wantsLayer = true
        setAccessibilityElement(false)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.contentView.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.documentView = content
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Look.footer)
        content.addSubview(newDot)
        newDot.isHidden = true
        addSubview(scroll)

        NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: scroll.contentView)
            .sink { [weak self] _ in self?.reportTargets() }
            .store(in: &appWatch)
        // Search takes hover from everything behind it as it opens.
        NotificationCenter.default.publisher(for: SearchCover.opened)
            .sink { [weak self] _ in self?.dots.forEach { $0.endHover() } }
            .store(in: &appWatch)
        Dragging.shared.$tab.combineLatest(Dragging.shared.$folder)
            .map { $0 != nil || $1 != nil }
            .removeDuplicates()
            .sink { [weak self] in self?.dragging = $0; self?.refreshTooltips() }
            .store(in: &appWatch)
        panels.objectWillChange
            .sink { [weak self] in DispatchQueue.main.async { self?.panelsChanged() } }
            .store(in: &appWatch)
        KeyboardFocusVisibility.shared.$visible.dropFirst()
            .sink { [weak self] visible in self?.dots.forEach { $0.focusVisibilityChanged(visible) } }
            .store(in: &appWatch)
        let refresh: (Any) -> Void = { [weak self] _ in self?.queueRefresh() }
        ProfileManager.shared.$spacesRevision.dropFirst().sink(receiveValue: refresh).store(in: &appWatch)
        ProfileManager.shared.$spaceOrder.dropFirst().sink(receiveValue: refresh).store(in: &appWatch)
        ProfileManager.shared.$profiles.dropFirst().sink(receiveValue: refresh).store(in: &appWatch)
        SpaceDragging.shared.$order.dropFirst().sink(receiveValue: refresh).store(in: &appWatch)
        BatterySaver.shared.objectWillChange.sink(receiveValue: refresh).store(in: &appWatch)
        watchPrefs()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(store: TabStore, presentation: SpaceFooterPresentation?, environment: NativeFooterEnvironment) {
        var changed = false
        if self.store !== store {
            observe(store)
            ownPresentation?.activate(store)
            changed = true
        }
        if presentation !== windowPresentation || (presentation == nil && ownPresentation == nil) {
            windowPresentation = presentation
            if presentation == nil {
                let own = SpaceFooterPresentation()
                own.activate(store)
                ownPresentation = own
            } else {
                ownPresentation = nil
            }
            dots.forEach { $0.remount() }
        }
        if self.environment != environment {
            let mounts = self.environment.colorScheme != environment.colorScheme
                || self.environment.reduceMotion != environment.reduceMotion
            self.environment = environment
            for dot in dots { dot.environmentChanged(remount: mounts) }
            newDot.colorScheme = environment.colorScheme
            refreshTooltips()
            changed = true
        }
        if changed || !configured { refresh() }
        configured = true
    }

    func detach() {
        storeWatch.removeAll()
        for dot in dots + leaving { dot.retire() }
        dots.forEach { $0.removeFromSuperview() }
        leaving.forEach { $0.removeFromSuperview() }
        dots.removeAll()
        leaving.removeAll()
        if let gesture = store?.spaceGesture, gesture.scrollingFooter === scroll { gesture.scrollingFooter = nil }
        store = nil
        configured = false
    }

    private func observe(_ store: TabStore) {
        if let gesture = self.store?.spaceGesture, gesture.scrollingFooter === scroll { gesture.scrollingFooter = nil }
        self.store = store
        storeWatch.removeAll()
        profileVisible = store.profileVisible
        currentSpaceID = store.currentSpaceID
        store.$currentSpaceID.dropFirst().sink { [weak self] id in self?.select(id) }.store(in: &storeWatch)
        store.$profileVisible.dropFirst().sink { [weak self] visible in
            guard let self, profileVisible != visible else { return }
            profileVisible = visible
            dots.forEach { $0.updateShell() }
        }.store(in: &storeWatch)
        let refresh: (Any) -> Void = { [weak self] _ in self?.queueRefresh() }
        store.$creatingSpace.dropFirst().sink(receiveValue: refresh).store(in: &storeWatch)
        store.$previewSpace.dropFirst().sink(receiveValue: refresh).store(in: &storeWatch)
        store.$spaceRevision.dropFirst().sink(receiveValue: refresh).store(in: &storeWatch)
        // A swipe's captured strip, and the pull that makes a new dot.
        store.spaceGesture.$presentation.map { [$0.pull, $0.swiping ? 1 : 0] }.removeDuplicates().dropFirst()
            .sink(receiveValue: refresh).store(in: &storeWatch)
    }

    private func watchPrefs() {
        let (show, scale) = withObservationTracking {
            (ScreenPrefs.shared.value(for: SpaceFooterPreferences.showIconsKey, in: .vane) as? Bool ?? true,
             ScreenPrefs.shared.value(for: SpaceFooterPreferences.iconScaleKey, in: .vane) as? Double ?? 1)
        } onChange: { [weak self] in
            // Fires before the write lands: read it on the next turn.
            DispatchQueue.main.async { self?.watchPrefs() }
        }
        guard show != showIcons || scale != iconScale else { return }
        showIcons = show
        iconScale = scale
        if configured { refresh() }
    }

    /// Once after the turn: the published values have landed by then.
    private func queueRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshQueued = false
            refresh()
        }
    }

    // MARK: Contents

    /// The strip (the swipe's captured one while it runs) in a drag's
    /// preview order, and the pull's dot after it.
    private func refresh() {
        guard let store, !store.isPrivate else { return }
        let gesture = store.spaceGesture
        let strip = store.swipeStrip
        let order = SpaceDragging.shared.order
        let list = SpaceDragging.arranged(strip, by: order)
        let creating = store.creatingSpace || gesture.pull > 0
        let lit = store.creatingSpace ? 1 : Double(min(1, gesture.pull / Spaces.Swipe.pullFull))
        let layout = SpaceStripLayout(count: strip.count + (creating ? 1 : 0),
                                      availableWidth: docked ? availableWidth ?? bounds.width : bounds.width,
                                      showIcons: showIcons, iconScale: iconScale)
        // `.animation(value:)` on the layout, the pull's dot and a drag's order; not as the
        // strip is first put up. A dock given more or less room follows it at once, so it
        // keeps up with the sidebar's edge as that is dragged.
        let resized = docked && availableWidth != laidOutRoom
        laidOutRoom = availableWidth
        let animated = window != nil && environment.animates && laidOutWidth > 0 && !dots.isEmpty && !resized
            && (layout != self.layout || creating != self.creating || order != shownOrder)
        laidOutWidth = bounds.width
        let layoutChanged = layout != self.layout
        let creatingChanged = creating != self.creating
        let ids = list.map(\.id)
        let idsChanged = ids != dots.map(\.space.id)
        self.layout = layout
        self.creating = creating
        self.lit = lit
        shownOrder = order
        stripIDs = strip.map(\.id)

        var next: [NativeSpaceDotView] = []
        var existing = Dictionary(dots.map { ($0.space.id, $0) }, uniquingKeysWith: { a, _ in a })
        for space in list {
            if let dot = existing.removeValue(forKey: space.id) {
                dot.update(space: space, layout: layout)
                next.append(dot)
            } else if let index = leaving.firstIndex(where: { $0.space.id == space.id }) {
                let dot = leaving.remove(at: index)
                dot.returning()
                dot.update(space: space, layout: layout)
                next.append(dot)
            } else {
                let dot = NativeSpaceDotView(space: space, strip: self, layout: layout)
                content.addSubview(dot, positioned: .below, relativeTo: newDot)
                // SwiftUI's insertion: a fade where it stands.
                dot.arriving = animated
                dot.remount()
                next.append(dot)
            }
        }
        for dot in existing.values { remove(dot, animated: animated) }
        dots = next
        if idsChanged { presentation?.retain(Set(ids), owner: store) }
        for dot in dots { dot.here = dot.space.id == currentSpaceID }
        newDot.update(layout: layout, lit: lit, shown: creating, creatingSpace: store.creatingSpace,
                      colorScheme: environment.colorScheme)
        place(animated: animated)
        let fitted = layout.itemWidth * CGFloat(dots.count + (creating ? 1 : 0))
        if fitted != fittedWidth {
            fittedWidth = fitted
            fitChanged?(animated)
        }
        // The swipe leaves an overflowing strip's scrolling alone.
        if layout.scrolls { gesture.scrollingFooter = scroll }
        else if gesture.scrollingFooter === scroll { gesture.scrollingFooter = nil }
        scroll.scrolls = layout.scrolls
        if !scrolledInitially, window != nil, bounds.width > 0 {
            // `.defaultScrollAnchor(.center)`, then the Space on screen.
            scrolledInitially = true
            scrollToCurrent(animated: false)
        } else if layoutChanged || creatingChanged || resized {
            let glides = environment.animates && !resized
            if creating { scrollToNewDot(animated: glides) } else { scrollToCurrent(animated: glides) }
        }
        refreshTooltips()
        reportTargets()
    }

    private func remove(_ dot: NativeSpaceDotView, animated: Bool) {
        dot.retire()
        guard animated else { dot.removeFromSuperview(); return }
        leaving.append(dot)
        dot.fadeOut { [weak self, weak dot] in
            guard let self, let dot, let index = leaving.firstIndex(where: { $0 === dot }) else { return }
            leaving.remove(at: index)
            dot.removeFromSuperview()
        }
    }

    /// The HStack's frames: one slot each, centred in a strip at least as wide as the view.
    private func place(animated: Bool) {
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        let item = layout.itemWidth
        let count = dots.count + (creating ? 1 : 0)
        // An overflowing HStack sits centred in a scroll content of whole pixels.
        // Docked, the strip is sliding to its Spaces' width: lay them out for where it stops.
        let width = max(docked ? dockedWidth(item * CGFloat(count)) : bounds.width, (item * CGFloat(count) * scale).rounded(.up) / scale)
        let start = (width - item * CGFloat(count)) / 2
        let contentFrame = NSRect(x: 0, y: 0, width: width, height: Look.footer)
        if content.frame != contentFrame { content.frame = contentFrame }
        func slot(_ i: Int) -> CGRect {
            let left = pixel(start + CGFloat(i) * item)
            return CGRect(x: left, y: 0, width: pixel(start + CGFloat(i + 1) * item) - left, height: Look.spaceDotHit)
        }
        for (i, dot) in dots.enumerated() {
            dot.exactMinX = start + CGFloat(i) * item
            dot.place(in: slot(i), animated: animated)
        }
        newDot.place(in: slot(dots.count), animated: animated)
        placeBubble(animated: animated)
    }

    /// Mac style's bubble under the Space on screen, as a tab bar marks its tab.
    private func placeBubble(animated: Bool) {
        guard docked else { return }
        guard let dot = dots.first(where: { $0.space.id == currentSpaceID }) else { bubble.isHidden = true; return }
        let frame = dot.slot.insetBy(dx: MacSpaceBubbleView.inset, dy: MacSpaceBubbleView.inset)
        let slides = animated && window != nil && !bubble.isHidden && !bubble.frame.isEmpty
        bubble.isHidden = false
        guard bubble.frame != frame else { return }
        if slides {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Look.quickSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bubble.animator().frame = frame
            }
        } else {
            bubble.frame = frame
        }
    }

    // MARK: Selection and scrolling

    private func select(_ id: UUID?) {
        guard currentSpaceID != id else { return }
        currentSpaceID = id
        for dot in dots { dot.here = dot.space.id == id }
        placeBubble(animated: environment.animates)
        // `onChange(of: currentSpaceID)`: the Space on screen to the strip's centre.
        scrollToCurrent(animated: environment.animates)
    }

    private func scrollToCurrent(animated: Bool) {
        guard let dot = dots.first(where: { $0.space.id == currentSpaceID }) else { return }
        scroll(to: dot.slot.midX - visibleWidth / 2, animated: animated)
    }

    private func scrollToNewDot(animated: Bool) {
        scroll(to: newDot.slot.maxX - visibleWidth, animated: animated)
    }

    /// `ScrollViewReader.scrollTo`, which stops at the strip's ends.
    private func scroll(to x: CGFloat, animated: Bool) {
        let clip = scroll.contentView
        let limit = docked && !layout.scrolls ? 0 : max(0, content.frame.width - visibleWidth)
        let target = NSPoint(x: min(limit, max(0, x)), y: 0)
        guard abs(clip.bounds.origin.x - target.x) > 0.01 else { return }
        if animated && window != nil {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Look.quickSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                clip.animator().setBoundsOrigin(target)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.landMissedScroll() }
            }
            missedScroll = nil
        } else {
            clip.setBoundsOrigin(target)
            if docked, abs(clip.bounds.origin.x - target.x) > 0.01 { missedScroll = target }
        }
        scroll.reflectScrolledClipView(clip)
    }

    /// The clip ignores a resize's scroll while it glides, so it is made once the glide ends.
    private func landMissedScroll() {
        guard let missed = missedScroll else { return }
        missedScroll = nil
        scroll.contentView.setBoundsOrigin(missed)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: Shared state

    private func panelsChanged() {
        dots.forEach { $0.updateShell() }
        refreshTooltips()
    }

    func refreshTooltips() {
        dots.forEach { $0.refreshTooltip() }
    }

    /// Where each dot is in the window, for the command bar's scrim (`SpaceFooterTargets`).
    func reportTargets() {
        dots.forEach { $0.reportTarget() }
    }

    // MARK: Layout

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        guard widthChanged, configured else { return }
        // The dock's density follows the room it has, not the width it slides through.
        if docked, scrolledInitially { reportTargets() } else { refresh() }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        reportTargets()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A taller or shorter window moves the footer within it, but not within its row.
        windowWatch = window.map {
            NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: $0)
                .sink { [weak self] _ in self?.reportTargets() }
        }
        if window != nil, configured {
            dots.forEach { $0.remount() }
            refresh()
        }
    }

    // Only the dots take the pointer; the strip's bare ground drags the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let node = view, node !== self {
            if node is NativeSpaceDotView { return hit }
            view = node.superview
        }
        return nil
    }
}

/// The strip's scroll view: `.scrollDisabled(!layout.scrolls)` passes the wheel on.
@MainActor final class NativeSpaceStripScrollView: NSScrollView {
    var scrolls = false
    override func scrollWheel(with event: NSEvent) {
        if scrolls { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
    }
}

/// The dots' row: `.accessibilityElement(children: .contain)` labelled "Spaces".
@MainActor final class NativeSpaceStripContent: NSView {
    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Spaces" }
    /// In the strip's order: a dragged or added dot keeps its old place among the subviews.
    /// A dot fading out is no longer a Space. By slot, as a frame may still be sliding there.
    override func accessibilityChildren() -> [Any]? {
        func place(_ view: NSView) -> CGFloat {
            ((view as? NativeSpaceDotView)?.slot ?? (view as? NativeNewSpaceDotView)?.slot ?? view.frame).minX
        }
        return NSAccessibility.unignoredChildren(from: subviews
            .filter { !$0.isHidden && ($0 as? NativeSpaceDotView)?.retired != true }
            .sorted { place($0) < place($1) })
    }
}

// MARK: - A dot

/// One Space in the strip, as SwiftUI's dot drew and handled it: its marker (the window's
/// `SpaceFooterPresentation` ink), the hover and drop ground, the press, the tooltip, a
/// click to switch, the keyboard, a drag to reorder and a tab dropped on it. Its menu,
/// popovers and sheet are SwiftUI's, in a host that takes only the secondary click.
@MainActor final class NativeSpaceDotView: NSView, NSDraggingSource {
    private(set) var space: Space
    private weak var strip: NativeSpaceStripView?
    private var layout: SpaceStripLayout
    /// Where the strip puts it, whatever is on screen mid-animation.
    private(set) var slot = CGRect.zero
    let marker = NativeSpaceFooterMarkerView()
    private let ground = NativeFooterShapeView()
    private let pressGround = NativeFooterShapeView()
    private let dropRing = NativeFooterShapeView()
    private let focusRing = NativeFooterShapeView()
    private let pressAnchor = Feel02PressAnchorView(frame: .zero)
    let tooltip = TabTooltipAnchorView()
    let shell: NativeSpaceDotShellHost
    private let token = UUID()
    private var tracking: NSTrackingArea?
    fileprivate private(set) var retired = false

    var here = false
    private(set) var hovered = false
    private(set) var dropTarget = false
    private(set) var pressed = false
    private(set) var focused = false
    private var mounted: (icon: String, layout: SpaceStripLayout, hovered: Bool)?
    private var mouseIsDown = false
    private var downAt = NSPoint.zero
    private var dragStarted = false
    private var shownShell: NativeSpaceDotShell.Inputs?

    override var isFlipped: Bool { true }

    init(space: Space, strip: NativeSpaceStripView, layout: SpaceStripLayout) {
        self.space = space
        self.strip = strip
        self.layout = layout
        shell = NativeSpaceDotShellHost(rootView: NativeSpaceDotShell(inputs: .init(), panels: strip.panels))
        super.init(frame: NSRect(x: 0, y: 0, width: layout.itemWidth, height: Look.spaceDotHit))
        wantsLayer = true
        focusRingType = .none
        for view in [ground, pressGround, dropRing, focusRing] as [NSView] {
            view.alphaValue = 0
            addSubview(view)
        }
        ground.radius = Look.chipRadius
        pressGround.radius = Look.chipRadius
        // `KeyboardFocusOutline`: the accent's 2 pt border, 1 pt in from the slot's edge.
        focusRing.radius = Look.pillRadius
        focusRing.borderWidth = 2
        // The compact strip's drop target: a 1 pt ring around the marker.
        dropRing.circular = true
        dropRing.borderWidth = 1
        addSubview(pressAnchor, positioned: .below, relativeTo: ground)
        // The ground, the marker, the press's tint over both.
        addSubview(marker, positioned: .above, relativeTo: ground)
        tooltip.frame = bounds
        tooltip.autoresizingMask = [.width, .height]
        addSubview(tooltip)
        shell.sizingOptions = []
        shell.safeAreaRegions = []
        shell.setAccessibilityElement(false)
        shell.frame = bounds
        shell.autoresizingMask = [.width, .height]
        addSubview(shell)
        pressAnchor.changed = { [weak self] pressed in self?.setPressed(pressed) }
        Feel02PressMonitor.shared.register(pressAnchor)
        registerForDraggedTypes([.string, NSPasteboard.PasteboardType(UTType.plainText.identifier)])
        layoutParts()
        environmentChanged(remount: false)
        updateShell()
        refreshTooltip()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var environment: NativeFooterEnvironment { strip?.environment ?? NativeFooterEnvironment() }
    private var store: TabStore? { strip?.store }
    private var controlEnabled: Bool { environment.enabled }
    /// `Feel02PressFeedback`'s interactive: a button ground to press, in an enabled sidebar.
    private var pressInteractive: Bool {
        layout.showsButtonBackground && controlEnabled && environment.pressFeedback
    }

    // MARK: Contents

    func update(space: Space, layout: SpaceStripLayout) {
        let renamed = space.name != self.space.name
        let changed = space != self.space || layout != self.layout
        self.space = space
        self.layout = layout
        guard changed else { return }
        layoutParts()
        mount()
        updateGrounds(animated: false)
        updateShell()
        if renamed { refreshTooltip() }
    }

    func environmentChanged(remount: Bool) {
        let scheme = environment.colorScheme
        ground.colorScheme = scheme
        pressGround.colorScheme = scheme
        dropRing.colorScheme = scheme
        focusRing.accent = NSColor(environment.theme.accent)
        pressAnchor.enabled = pressInteractive
        if !controlEnabled {
            cancelPress()
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
        if remount { mount(force: true) }
        updateGrounds(animated: false)
        registerNavigation()
        updateShell()
    }

    /// A window, a presentation or the window's backing changed under the marker.
    func remount() { mount(force: true) }

    private func mount(force: Bool = false) {
        guard !retired, let strip, let store = strip.store, let presentation = strip.presentation else { return }
        let icon = space.icon ?? "cloud"
        if !force, let mounted, mounted.icon == icon, mounted.layout == layout, mounted.hovered == hovered,
           marker.presentation === presentation { return }
        mounted = (icon, layout, hovered)
        marker.presentation = presentation
        presentation.mount(marker, owner: store, id: space.id, icon: icon, layout: layout, hovered: hovered,
                           scheme: environment.colorScheme, reduced: environment.reduceMotion)
    }

    /// New in an animated change: fades in at its slot.
    var arriving = false
    /// The slot's unrounded origin: SwiftUI rounds each part once, from where the HStack put it.
    var exactMinX: CGFloat = 0

    func place(in frame: CGRect, animated: Bool) {
        slot = frame
        if arriving {
            arriving = false
            self.frame = frame
            layoutParts()
            guard animated, window != nil else { return }
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Look.quickSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1
            }
            return
        }
        guard self.frame != frame else { return layoutParts() }
        if animated, window != nil {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Look.quickSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                self.animator().frame = frame
            }
        } else {
            self.frame = frame
        }
        layoutParts()
    }

    /// The button square in the slot, and the marker in the button.
    private func layoutParts() {
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        let size = NSSize(width: slot.isEmpty ? layout.itemWidth : slot.width, height: Look.spaceDotHit)
        let origin = slot.isEmpty ? 0 : exactMinX
        let item = slot.isEmpty ? size.width : layout.itemWidth
        func centred(_ side: CGFloat) -> CGRect {
            let minX = origin + (item - side) / 2
            let x = pixel(minX) - slot.minX
            return CGRect(x: x, y: pixel((size.height - side) / 2),
                          width: pixel(minX + side) - slot.minX - x, height: side)
        }
        // Mac style's dock: the hover and press take the current Space's bubble shape, not
        // the flat strip's rounded square, which ran into the capsule's top and bottom.
        let docked = strip?.docked == true
        ground.circular = docked
        pressGround.circular = docked
        focusRing.circular = docked
        let button = docked
            ? CGRect(origin: .zero, size: size).insetBy(dx: MacSpaceBubbleView.inset, dy: MacSpaceBubbleView.inset)
            : centred(layout.buttonSize)
        for view in [ground, pressGround, pressAnchor] as [NSView] where view.frame != button { view.frame = button }
        let icon = centred(layout.iconSize)
        if marker.frame != icon {
            marker.frame = icon
            marker.needsLayout = true
        }
        if dropRing.frame != icon { dropRing.frame = icon }
        let ring = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
        if focusRing.frame != ring { focusRing.frame = ring }
    }

    /// Removed from the strip: no hover, press, focus or target is left behind.
    func retire() {
        guard !retired else { return }
        retired = true
        cancelPress()
        endHover()
        setDropTarget(false)
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        NativeSidebarNavigation.unregisterOuter(token: token)
        Feel02PressMonitor.shared.remove(pressAnchor)
        marker.presentation?.detach(marker)
        mounted = nil
        tooltip.tooltip.dismiss(for: tooltip)
        if let window = store?.window { SpaceFooterTargets.set(nil, for: space.id, in: window) }
        unregisterDraggedTypes()
    }

    /// Back in the strip before its fade-out finished.
    func returning() {
        guard retired else { return }
        retired = false
        layer?.removeAllAnimations()
        alphaValue = 1
        Feel02PressMonitor.shared.register(pressAnchor)
        registerForDraggedTypes([.string, NSPasteboard.PasteboardType(UTType.plainText.identifier)])
        mount(force: true)
        registerNavigation()
    }

    func fadeOut(completion: @escaping @MainActor () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Look.quickSeconds
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { completion() }
        }
    }

    // MARK: Grounds

    /// The hover or drop ground behind the marker, the press's tint over it, and the
    /// compact strip's drop ring.
    private func updateGrounds(animated: Bool, hoverChanged: Bool = false) {
        let buttons = layout.showsButtonBackground
        // `chromeTheme.selected` under a drop, `chromeTheme.hovered` under the pointer.
        ground.alpha = dropTarget ? Look.selectedAlpha : Look.hoveredAlpha
        let lit = buttons && (dropTarget || hovered)
        ground.fade(to: lit ? 1 : 0, duration: hoverChanged && animated && environment.animates ? Look.quickSeconds : nil)
        dropRing.alpha = 0.8
        dropRing.fade(to: !buttons && dropTarget ? 1 : 0, duration: nil)
    }

    func endHover() {
        guard hovered else { return }
        hovered = false
        updateGrounds(animated: false, hoverChanged: true)
        mount()
    }

    private func setHovered(_ on: Bool) {
        guard hovered != on else { return }
        hovered = on
        updateGrounds(animated: true, hoverChanged: true)
        // The marker brightens under the pointer (`SpaceFooterPresentation`).
        mount()
    }

    /// `Feel02PressFeedback`: the ink's 5.5 % at once, gone with the feedback's ease.
    private func setPressed(_ on: Bool) {
        guard pressed != on else { return }
        pressed = on
        let show = on && pressInteractive
        pressGround.alpha = 0.8 * 0.055
        pressGround.fade(to: show ? 1 : 0,
                         duration: show || !environment.animates || !pressInteractive ? nil : UIAnimation.feedback.duration(0.12))
    }

    private func cancelPress() {
        mouseIsDown = false
        dragStarted = false
        setPressed(false)
    }

    private func setDropTarget(_ on: Bool) {
        guard dropTarget != on else { return }
        dropTarget = on
        updateGrounds(animated: false)
    }

    // MARK: Menu, popovers and sheet

    func updateShell() {
        guard let strip, let store = strip.store, !retired else { return }
        var environment = strip.environment
        // The Space's theme only reaches the panel that is open: a Space switch repaints
        // no closed dot's host.
        if !strip.panels.open(for: space.id) { environment.theme = SpaceChromeTheme() }
        let inputs = NativeSpaceDotShell.Inputs(store: store, space: space, profileVisible: strip.profileVisible,
                                                environment: environment)
        guard inputs != shownShell else { return }
        shownShell = inputs
        shell.rootView = NativeSpaceDotShell(inputs: inputs, panels: strip.panels)
    }

    // MARK: Tooltip and accessibility

    func refreshTooltip() {
        guard let strip else { return }
        let open = !strip.panels.anyOpen && !strip.dragging && controlEnabled
        tooltip.configure(title: space.name, hint: "Click to switch · Right-click to customize", shortcut: nil,
                          centered: true, enabled: open, theme: environment.theme, inSidebar: environment.inSidebar)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { space.name }
    override func accessibilityHelp() -> String? { "Switches to this space." }
    override func isAccessibilitySelected() -> Bool { here }
    override func isAccessibilityEnabled() -> Bool { controlEnabled }
    override func accessibilityPerformPress() -> Bool {
        guard controlEnabled else { return false }
        activate()
        return true
    }
    /// VoiceOver's Show Menu: the Space's context menu, as a right-click on the dot opens it.
    override func accessibilityPerformShowMenu() -> Bool {
        guard controlEnabled, let (menu, event) = contextMenu() else { return false }
        NSMenu.popUpContextMenu(menu, with: event, for: shell)
        return true
    }

    func contextMenu() -> (NSMenu, NSEvent)? {
        guard let window else { return nil }
        let location = shell.convert(NSPoint(x: shell.bounds.midX, y: shell.bounds.midY), to: nil)
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1),
              let menu = shell.menu(for: event), !menu.items.isEmpty else { return nil }
        return (menu, event)
    }

    /// `gesture.monitor.select`: what a click, a key and VoiceOver all do.
    func activate() {
        guard let store, !retired else { return }
        store.spaceGesture.monitor.select(space, in: store)
    }

    // MARK: Keyboard

    /// The sidebar's outer key loop knows the dot; its geometry is the slot.
    private func registerNavigation() {
        guard !retired, window != nil else { return }
        let enabled = controlEnabled
        NativeSidebarNavigation.registerOuter(token: token, anchor: self, enabled: enabled) { [weak self] in
            guard let self, let window, enabled, acceptsFirstResponder else { return }
            KeyboardFocusVisibility.shared.showForKeyboard()
            window.makeFirstResponder(self)
        }
    }

    /// Keyboard navigation reaches it; a click does not take the keyboard from the page.
    override var acceptsFirstResponder: Bool {
        controlEnabled && !retired && NSApp.isFullKeyboardAccessEnabled && NSApp.currentEvent?.type != .leftMouseDown
    }
    /// Nor in a hidden sidebar, which is only slid away: Tab would stop on nothing visible.
    override var canBecomeKeyView: Bool {
        acceptsFirstResponder && !isHiddenOrHasHiddenAncestor
            && !(environment.inSidebar && LibrarySidebarCover.hidesSidebar(in: window))
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in self?.syncFocus() }
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in self?.syncFocus() }
        return true
    }

    private func syncFocus() {
        let now = window?.firstResponder === self
        guard focused != now else { return }
        focused = now
        NativeSidebarNavigation.outerFocusChanged(now, token: token)
        updateFocusRing()
    }

    func focusVisibilityChanged(_ visible: Bool) { if focused { updateFocusRing() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelPress()
            endHover()
            setDropTarget(false)
        } else {
            registerNavigation()
        }
    }

    /// Drawn only in the key window, as AppKit's focus rings are.
    private func updateFocusRing() {
        let shown = focused && KeyboardFocusVisibility.shared.visible && window?.isKeyWindow == true
        focusRing.fade(to: shown ? 1 : 0, duration: environment.animates && !Motion.reduced ? Look.quickSeconds : nil)
    }

    /// The sidebar stays enabled hidden and under the Library: a key then acts on nothing.
    private var inert: Bool { environment.inSidebar && LibrarySidebarCover.hidesSidebar(in: NSApp.keyWindow) }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if [36, 49, 76].contains(event.keyCode) {
            guard modifiers.isEmpty, controlEnabled, !inert else { return super.keyDown(with: event) }
            KeyboardFocusVisibility.shared.showForKeyboard()
            InteractionSounds.play(.press)
            activate()
            return
        }
        if event.keyCode == 48, modifiers.subtracting(.shift).isEmpty {
            let backwards = modifiers.contains(.shift)
            if !NativeSidebarNavigation.moveOuter(from: token, backwards: backwards) {
                if backwards { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            }
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Pointer

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !retired, !isHidden, alphaValue > 0, frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        return shell.hitTest(local) ?? self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking != nil { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    /// SwiftUI's hover reaches only what its hit testing reaches: not a sidebar that is
    /// sliding, under the Library or behind something drawn over it.
    private func reachable(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        return content.hitTest(point)?.isDescendant(of: self) ?? false
    }

    override func mouseEntered(with event: NSEvent) {
        guard !retired, reachable(event) else { return }
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func mouseDown(with event: NSEvent) {
        guard !retired else { return }
        mouseIsDown = true
        dragStarted = false
        downAt = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseIsDown, !dragStarted, !retired else { return }
        // `onDrag`: the dot itself, once the pointer has really moved.
        guard hypot(event.locationInWindow.x - downAt.x, event.locationInWindow.y - downAt.y) > 3 else { return }
        dragStarted = true
        beginDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseIsDown else { return }
        let fire = !dragStarted && bounds.contains(convert(event.locationInWindow, from: nil))
        mouseIsDown = false
        dragStarted = false
        // `onTapGesture`: a click that ends over the dot.
        if fire { activate() }
    }

    // MARK: Dragging the dot

    private func beginDrag(with event: NSEvent) {
        let id = space.id
        let item = NSDraggingItem(pasteboardWriter: id.uuidString as NSString)
        item.setDraggingFrame(bounds, contents: snapshot())
        // Next turn, not now, as `spaceDragPayload`: the strip previews the order it makes.
        DispatchQueue.main.async { SpaceDragging.shared.start(id) }
        beginDraggingSession(with: [item], event: event, source: self)
    }

    private func snapshot() -> NSImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy, .generic] : .copy
    }

    // MARK: A drop on the dot

    /// `SpaceDrop`: a tab moves into this Space, a dot reorders the strip.
    private var drop: SpaceDrop? {
        guard let store, let strip else { return nil }
        return SpaceDrop(store: store, space: space, strip: strip.stripIDs,
                         over: Binding(get: { [weak self] in self?.dropTarget ?? false },
                                       set: { [weak self] in self?.setDropTarget($0) }))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !retired, let drop, drop.validate() else { return [] }
        drop.entered()
        return .move
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !retired, let drop, drop.validate() else { return [] }
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { drop?.exited() }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !retired && drop?.validate() == true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        drop?.perform() ?? false
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) { setDropTarget(false) }

    // MARK: Targets

    func reportTarget() {
        guard !retired, let store, let window, let root = window.contentView else { return }
        let rect = convert(bounds, to: nil)
        // `.global`: the window's content, from its top-left corner.
        SpaceFooterTargets.set(CGRect(x: rect.minX, y: root.frame.height - rect.maxY, width: rect.width,
                                      height: rect.height), for: space.id, in: store.window)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        reportTarget()
    }
}

/// The dot's SwiftUI panels in their host, which takes only the secondary click: the
/// dot itself takes every other, its hover and drag and drop.
@MainActor final class NativeSpaceDotShellHost: NSHostingView<NativeSpaceDotShell> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        let secondary = switch event.type {
        case .rightMouseDown, .rightMouseUp: true
        case .leftMouseDown, .leftMouseUp: event.modifierFlags.contains(.control)
        default: false
        }
        return secondary ? super.hitTest(point) : nil
    }
}

/// The pull's dot: a dot like the others — it has no icon yet — that brightens as the pull
/// fills, and on the form is simply the one you are on.
@MainActor final class NativeNewSpaceDotView: NSView {
    private let base = CAShapeLayer()
    private let fill = CAShapeLayer()
    private(set) var slot = CGRect.zero
    private var layout = SpaceStripLayout(count: 0, availableWidth: 0)
    private var creatingSpace = false
    private var shown = false
    var colorScheme = ColorScheme.dark { didSet { if colorScheme != oldValue { recolor() } } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(base)
        layer?.addSublayer(fill)
        recolor()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(layout: SpaceStripLayout, lit: Double, shown: Bool, creatingSpace: Bool, colorScheme: ColorScheme) {
        self.layout = layout
        self.creatingSpace = creatingSpace
        self.colorScheme = colorScheme
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.opacity = Float(lit)
        CATransaction.commit()
        self.shown = shown
    }

    /// In and out as SwiftUI's insertion did: a fade where it stands.
    func place(in frame: CGRect, animated: Bool) {
        slot = frame
        let animated = animated && window != nil
        if shown {
            if isHidden {
                isHidden = false
                self.frame = frame
                alphaValue = animated ? 0 : 1
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animated ? Look.quickSeconds : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = animated
                (animated ? self.animator() : self).frame = frame
                (animated ? self.animator() : self).alphaValue = 1
            }
        } else if !isHidden {
            guard animated else { isHidden = true; return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Look.quickSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.shown else { return }
                    self.isHidden = true
                }
            }
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = layout.dotSize
        let dot = CGRect(x: (frame.width - size) / 2, y: (frame.height - size) / 2, width: size, height: size)
        for shape in [base, fill] {
            shape.frame = dot
            shape.path = CGPath(ellipseIn: CGRect(origin: .zero, size: dot.size), transform: nil)
        }
        CATransaction.commit()
    }

    private func recolor() {
        let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        appearance?.performAsCurrentDrawingAppearance {
            base.fillColor = Look.nsInk(0.2).cgColor
            fill.fillColor = Look.nsInk(0.8).cgColor
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { creatingSpace && !isHidden }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { "New Space" }
}

/// A rounded ground or ring in the ink of the window's appearance (`Look.nsInk`), or the
/// accent's, faded by its view's opacity.
@MainActor final class NativeFooterShapeView: NSView {
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }
    var circular = false { didSet { if circular != oldValue { needsDisplay = true } } }
    /// A border this wide instead of a fill.
    var borderWidth: CGFloat = 0 { didSet { needsDisplay = true } }
    var alpha = 1.0 { didSet { if alpha != oldValue { needsDisplay = true } } }
    var accent: NSColor? { didSet { if accent != oldValue { needsDisplay = true } } }
    var colorScheme = ColorScheme.dark { didSet { if colorScheme != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        // A circle, or a capsule when wider than tall.
        layer.cornerRadius = circular ? min(bounds.width, bounds.height) / 2 : radius
        layer.cornerCurve = circular ? .circular : .continuous
        var color: CGColor?
        NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            color = (accent ?? Look.nsInk(alpha)).cgColor
        }
        if borderWidth > 0 {
            layer.backgroundColor = nil
            layer.borderWidth = borderWidth
            layer.borderColor = color
        } else {
            layer.borderWidth = 0
            layer.backgroundColor = color
        }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if circular { needsDisplay = true }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Plays from what is on screen now; nil sets it at once.
    func fade(to value: CGFloat, duration: TimeInterval?) {
        guard let layer else { alphaValue = value; return }
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        alphaValue = value
        if let duration, abs(CGFloat(from) - value) > 0.001 {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = from
            animation.toValue = Float(value)
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animation.pinToDisplayRate(of: window?.screen)
            layer.add(animation, forKey: "opacity")
        } else {
            layer.removeAnimation(forKey: "opacity")
        }
        CATransaction.commit()
    }
}
