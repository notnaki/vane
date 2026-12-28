import AppKit
import Combine
import Observation
import SwiftUI

/// The sidebar's address pill, held by AppKit: `ActiveAddressPill` → `AddressPill` →
/// `PillBody` as the sidebar draws them, without the toolbar, Little Vane and split faces.
///
/// The SwiftUI pill observed the store, so every tab opened, switched or archived and every
/// Space switch re-evaluated it inside the window's one big update. This view follows the
/// selected tab itself and hands its small SwiftUI parts (the ground and label, and the
/// hover glyphs) new values only when what they draw changes; the representable only hands
/// down what the environment knows. Text, glyphs and the popover stay SwiftUI's, in hosts
/// of their own, so they are the pixels the SwiftUI pill drew.
struct NativeAddressPill: NSViewRepresentable {
    let store: TabStore
    let pointer: SidebarPointer
    let dragPreview: SidebarDragPreview?
    @Environment(\.spaceChromeTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.windowDragGroundInSidebar) private var inSidebar
    @Environment(\.sidebarWindowWidth) private var available
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> NativeAddressPillView { NativeAddressPillView() }

    func updateNSView(_ view: NativeAddressPillView, context: Context) {
        view.configure(store: store, pointer: pointer, dragPreview: dragPreview,
                       environment: .init(theme: theme, colorScheme: colorScheme, inSidebar: inSidebar,
                                          enabled: enabled),
                       available: available)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeAddressPillView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? Look.sidebarWidth - Look.inset * 2
        return CGSize(width: width, height: Look.pillHeight)
    }

    static func dismantleNSView(_ view: NativeAddressPillView, coordinator: ()) { view.detach() }
}

/// What the sidebar's environment says, handed to the pill's SwiftUI parts.
struct NativePillEnvironment: Equatable {
    var theme = SpaceChromeTheme()
    var colorScheme = ColorScheme.dark
    var inSidebar = false
    var enabled = true
}

/// Site Controls' popover, shared by the hover glyph and the narrow pill's menu.
@MainActor final class NativePillSiteControls: ObservableObject {
    @Published var shown = false
}

@MainActor final class NativeAddressPillView: NSView {
    private weak var store: TabStore?
    private weak var pointer: SidebarPointer?
    private weak var dragPreview: SidebarDragPreview?
    private var environment = NativePillEnvironment()
    private var available = CGFloat.infinity

    /// The selected tab, as `ActiveAddressPill` handed it down, and what is drawn of it.
    private(set) var tab: Tab?
    private(set) var host = ""
    private(set) var address = ""
    private(set) var zoom: String?
    private(set) var site = SiteControlModel()
    private var copied = false
    private var profileVisible = true

    private(set) var hovering = false
    private var pillFocused = false
    private var pointerInside = false
    private var focusVisible = false
    private var glyphsShown = false
    private var glyphsWidth: CGFloat = 0
    /// Where the hosts' own controls are, in this view's coordinates: the clicks they take.
    private var chipFrame: CGRect?
    private var menuFrame: CGRect?
    /// The glyphs themselves: a click between them is the pill's.
    private(set) var glyphHitFrames: [CGRect] = []
    private var holdingBar = false

    let siteControls: NativePillSiteControls
    /// The keyboard and VoiceOver endpoint, as `addressKeyboardAction` mounts it.
    let endpoint = MountedAddressButton(frame: .zero)
    private let token = UUID()
    private let navigationAnchor = NativeSidebarNavigationControl.Anchor(frame: .zero)
    private let dragAnchor = SidebarDragAnchor.Anchor()
    let contentHost: NSHostingView<NativePillContent>
    let glyphHost: NSHostingView<NativePillGlyphs>
    private var shownContent: NativePillContent.Inputs?
    private var shownGlyphs: NativePillGlyphs.Inputs?

    private var storeWatch: Set<AnyCancellable> = []
    private var tabWatch: Set<AnyCancellable> = []
    private var appWatch: Set<AnyCancellable> = []
    private var refreshQueued = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init() {
        let frame = NSRect(x: 0, y: 0, width: Look.sidebarWidth - Look.inset * 2, height: Look.pillHeight)
        let controls = NativePillSiteControls()
        siteControls = controls
        contentHost = NSHostingView(rootView: NativePillContent(inputs: .init(), store: nil, siteControls: controls,
                                                                report: { _, _ in }))
        glyphHost = NSHostingView(rootView: NativePillGlyphs(inputs: .init(), store: nil, siteControls: controls,
                                                             copyLink: {}, report: { _ in }, shown: { _ in },
                                                             hits: { _ in }))
        super.init(frame: frame)
        wantsLayer = true
        contentHost.sizingOptions = []
        glyphHost.sizingOptions = []
        contentHost.safeAreaRegions = []
        glyphHost.safeAreaRegions = []
        for view in [navigationAnchor, dragAnchor, endpoint, contentHost, glyphHost] as [NSView] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }

        KeyboardFocusVisibility.shared.$visible
            .sink { [weak self] visible in
                guard let self, focusVisible != visible else { return }
                focusVisible = visible
                updateContent()
            }
            .store(in: &appWatch)
        SiteChanges.shared.$revision.dropFirst()
            .sink { [weak self] _ in self?.queueRefresh(read: true) }
            .store(in: &appWatch)
        SidebarWidth.shared.$width.dropFirst()
            // Across the compact width the glyphs come or go with the face.
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateContent(); self?.updateGlyphs() } }
            .store(in: &appWatch)
        // Search takes hover from everything behind it as it opens.
        NotificationCenter.default.publisher(for: SearchCover.opened)
            .sink { [weak self] _ in self?.setHovering(false) }
            .store(in: &appWatch)
        siteControls.$shown.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                // After the publication lands, as `onChange(of: showingSiteControls)` ran.
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.holdBar(self.siteControls.shown)
                }
            }
            .store(in: &appWatch)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(store: TabStore, pointer: SidebarPointer, dragPreview: SidebarDragPreview?,
                   environment: NativePillEnvironment, available: CGFloat) {
        if self.store !== store { observe(store) }
        if self.pointer !== pointer {
            self.pointer = pointer
            watchPointer()
        }
        if let dragPreview, self.dragPreview !== dragPreview || dragPreview.pill !== dragAnchor {
            self.dragPreview = dragPreview
            dragAnchor.preview = dragPreview
            dragPreview.pill = dragAnchor
        }
        if self.available != available { self.available = available }
        if self.environment != environment {
            let wasEnabled = self.environment.enabled
            self.environment = environment
            if wasEnabled != environment.enabled { syncEndpoint() }
        }
        updateContent()
        updateGlyphs()
    }

    func detach() {
        holdBar(false)
        storeWatch.removeAll()
        tabWatch.removeAll()
        appWatch.removeAll()
        endpoint.retire()
        navigationAnchor.detach()
        dismissSiteControls()
        tab = nil
        store = nil
    }

    // MARK: Observation

    private func observe(_ store: TabStore) {
        if self.store != nil { endpoint.retire() }
        self.store = store
        storeWatch.removeAll()
        profileVisible = store.profileVisible
        // The new values, as they are published: the selection and the tabs it is among. A
        // tab not found yet (being added) or none waits for the turn to end, as SwiftUI's
        // pill only ever saw the settled `active`.
        store.$current.sink { [weak self, weak store] id in
            guard let self, let store else { return }
            followNow(Self.active(id, in: store.tabs, store: store))
        }.store(in: &storeWatch)
        store.$tabs.dropFirst().sink { [weak self, weak store] tabs in
            guard let self, let store else { return }
            followNow(Self.active(store.current, in: tabs, store: store))
        }.store(in: &storeWatch)
        // Anything else that can change `active` (a lock): checked once after the turn.
        store.objectWillChange.sink { [weak self] in self?.queueRefresh(read: false) }.store(in: &storeWatch)
        store.$profileVisible.dropFirst().sink { [weak self] visible in
            guard let self, profileVisible != visible else { return }
            profileVisible = visible
            updateGlyphs()
        }.store(in: &storeWatch)
        store.feedback.$copiedURL.sink { [weak self] url in
            guard let self else { return }
            pendingCopiedURL = url
            applyCopied()
        }.store(in: &storeWatch)
        store.$chromeFocusRequested.dropFirst().sink { [weak store] requested in
            guard requested else { return }
            DispatchQueue.main.async { store?.mountedAddressEndpoint?.scheduleRequestedFocus() }
        }.store(in: &storeWatch)
        syncEndpoint()
        registerNavigation()
    }
    private var pendingCopiedURL: String?

    private func applyCopied() {
        let now = pendingCopiedURL != nil && pendingCopiedURL == address
        guard copied != now else { return }
        copied = now
        updateGlyphs()
    }

    private static func active(_ id: Tab.ID?, in tabs: [Tab], store: TabStore) -> Tab? {
        guard let id else { return nil }
        return tabs.first { $0.id == id && !store.isTabLocked($0.id) }
    }

    private func watchPointer() {
        guard let pointer else { return }
        let inside = withObservationTracking { pointer.inside } onChange: { [weak self] in
            // Fires before the write lands: read it on the next turn.
            DispatchQueue.main.async { self?.watchPointer() }
        }
        guard inside != pointerInside else { return }
        pointerInside = inside
        updateGlyphs()
    }

    private func followNow(_ next: Tab?) {
        if let next { follow(next) } else { queueRefresh(read: false) }
    }

    /// Once after the turn: whether the selection moved, and, after a change to the page or
    /// a site setting, what is drawn of it.
    private func queueRefresh(read: Bool) {
        if read { readQueued = true }
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshQueued = false
            let reads = readQueued
            readQueued = false
            guard let store else { return }
            if store.active !== tab { follow(store.active) } else if reads { self.read() }
        }
    }
    private var readQueued = false

    private func follow(_ next: Tab?) {
        guard next !== tab else { return }
        let previousID = tab?.id
        tab = next
        tabWatch.removeAll()
        // Any change to the page: its address, zoom, connection and permissions are read
        // again after it lands, as `AddressPill`'s `tabRevision` re-read them.
        next?.objectWillChange.sink { [weak self] _ in self?.queueRefresh(read: true) }.store(in: &tabWatch)
        if previousID != next?.id { dismissSiteControls() }
        read()
    }

    /// `AddressPill.host` and what `PillBody` is handed, from the tab as it is now.
    private func read() {
        let tab = tab
        let address = tab?.address ?? ""
        let host: String
        if let tab {
            if tab.easelID != nil { host = "Local Easel" }
            else if let label = Files.pillLabel(tab.currentURL) { host = label }
            else { host = tab.address.isEmpty ? "Search or Enter URL" : tab.address }
        } else {
            host = ""
        }
        let zoom = PillState.zoomLabel(tab?.zoom ?? 1)
        // Only the glyphs show the site; nothing to read while there are none.
        let site = tab != nil && !address.isEmpty ? SiteControlModel(tab) : SiteControlModel()
        if address != self.address { dismissSiteControls() }
        let changed = host != self.host || address != self.address || zoom != self.zoom || site != self.site
        self.host = host
        self.address = address
        self.zoom = zoom
        self.site = site
        applyCopied()
        if changed { syncEndpoint() }
        updateContent()
        updateGlyphs()
    }

    private func dismissSiteControls() {
        if siteControls.shown { siteControls.shown = false }
    }

    // MARK: Hosts

    private var compact: Bool {
        SidebarChromeLayout(width: SidebarWidth.fitting(SidebarWidth.shared.width, in: available)).compact
    }

    private var revealed: Bool { hovering || pillFocused || pointerInside }

    private var contentInputs: NativePillContent.Inputs {
        let compact = compact
        // The tab only where a part acts on it: the zoom chip and the narrow pill's menu.
        let actsOnTab = compact || zoom != nil
        return .init(tab: actsOnTab ? tab : nil, host: host, address: address, zoom: zoom, compact: compact,
                     hovering: hovering, ringShown: pillFocused && focusVisible, glyphsShown: glyphsShown,
                     glyphsWidth: glyphsWidth, profileVisible: profileVisible, environment: environment)
    }

    private func makeContent(inputs: NativePillContent.Inputs) -> NativePillContent {
        NativePillContent(inputs: inputs, store: store, siteControls: siteControls,
                          copyLink: { [weak self] in self?.copyLink() },
                          report: { [weak self] part, frame in self?.report(part, frame) })
    }

    private func updateContent() {
        let inputs = contentInputs
        guard inputs != shownContent else { return }
        shownContent = inputs
        if inputs.zoom == nil || inputs.compact { chipFrame = nil }
        if !inputs.compact { menuFrame = nil }
        contentHost.rootView = makeContent(inputs: inputs)
    }

    private var glyphInputs: NativePillGlyphs.Inputs {
        // The narrow pill has no glyphs: its menu has them.
        let full = !compact
        return .init(full: full, tab: full ? tab : nil, address: full ? address : "",
                     site: full ? site : SiteControlModel(), copied: copied, revealed: revealed,
                     profileVisible: profileVisible, environment: environment)
    }

    private func updateGlyphs() {
        let inputs = glyphInputs
        guard inputs != shownGlyphs else { return }
        shownGlyphs = inputs
        if !inputs.full {
            glyphsShown = false
            glyphHitFrames = []
        }
        glyphHost.rootView = NativePillGlyphs(inputs: inputs, store: store, siteControls: siteControls,
                                              copyLink: { [weak self] in self?.copyLink() },
                                              report: { [weak self] frame in self?.reportGlyphs(frame) },
                                              shown: { [weak self] shown in self?.setGlyphsShown(shown) },
                                              hits: { [weak self] frames in self?.glyphHitFrames = frames })
    }

    private func report(_ part: NativePillContent.Part, _ frame: CGRect) {
        switch part {
        case .chip: chipFrame = frame
        case .menu: menuFrame = frame
        }
    }

    private func reportGlyphs(_ frame: CGRect) {
        guard glyphsWidth != frame.width else { return }
        glyphsWidth = frame.width
        // Out of SwiftUI's update, as `onGeometryChange` hands it.
        DispatchQueue.main.async { [weak self] in self?.updateContent() }
    }

    private func setGlyphsShown(_ shown: Bool) {
        guard glyphsShown != shown else { return }
        glyphsShown = shown
        DispatchQueue.main.async { [weak self] in self?.updateContent() }
    }

    // MARK: Actions

    /// With a page, the bar opens on its address; with none, on nothing — and what is
    /// submitted becomes the window's first tab.
    private func open() {
        guard let store else { return }
        if let tab, tab !== store.active { store.focusPane(tab.id) }
        store.palette = tab == nil ? .newTab : .address
    }

    private func copyLink() {
        guard let store, let u = tab?.currentURL else { return }
        CleanLink.copy(u)
        store.feedback.copied(u)
        Toasts.show("Copied URL", icon: .symbol("link"), in: store)
    }

    /// A peeking sidebar stays out while its Site Controls popover is open.
    private func holdBar(_ on: Bool) {
        guard on != holdingBar, let store else { return }
        holdingBar = on
        store.barHeld += on ? 1 : -1
    }

    // MARK: Keyboard and accessibility

    /// The address, and the two things the glyph and the chip say about it.
    private var axValue: String {
        var s = address.isEmpty ? "Empty" : address
        if site.insecure { s += ", not secure" }
        if let zoom { s += ", zoomed to \(zoom)" }
        return s
    }

    /// `MountedAddressSurface`'s update.
    private func syncEndpoint() {
        guard let store else { return }
        if endpoint.store !== store { endpoint.retire() }
        endpoint.store = store
        endpoint.token = token
        endpoint.isEnabled = environment.enabled
        endpoint.perform = { [weak self] in self?.open() }
        endpoint.focusChanged = { [weak self] focused in self?.setFocused(focused) }
        endpoint.addressValue = axValue
        endpoint.claims = true
        // Only those with something to act on: an offered action that does nothing reads as broken.
        var actions: [(String, () -> Void)] = []
        if !address.isEmpty { actions.append(("Copy Link", { [weak self] in self?.copyLink() })) }
        if let tab, tab.easelID == nil, !address.isEmpty {
            actions.append(("Site Controls", { [weak self] in self?.siteControls.shown = true }))
        }
        if zoom != nil {
            actions.append(("Actual Size", { [weak self] in
                guard let self, let tab = self.tab, self.zoom != nil else { return }
                Zoom.reset(tab)
            }))
        }
        endpoint.setAccessibilityCustomActions(actions.map { name, action in
            NSAccessibilityCustomAction(name: name) { [weak endpoint = self.endpoint] in
                endpoint?.performAccessibilityAction(action) ?? false
            }
        })
        endpoint.registerOwner()
        if !environment.enabled, endpoint.window?.firstResponder === endpoint {
            endpoint.window?.makeFirstResponder(nil)
        }
        registerNavigation()
    }

    private func setFocused(_ focused: Bool) {
        guard pillFocused != focused else { return }
        pillFocused = focused
        updateContent()
        updateGlyphs()
    }

    /// `NativeSidebarNavigationControl`'s outer registration: Tab's place for the pill.
    private func registerNavigation() {
        navigationAnchor.token = token
        let enabled = environment.enabled
        let token = token
        navigationAnchor.refresh = { [weak self, weak anchor = navigationAnchor] in
            guard let self, let anchor else { return }
            NativeSidebarNavigation.registerOuter(token: token, anchor: anchor, enabled: enabled) {
                [weak self] in
                guard let endpoint = self?.store?.mountedAddressEndpoint else { return }
                endpoint.takeFocus(from: endpoint.window?.firstResponder)
            }
        }
        navigationAnchor.refresh?()
    }

    // MARK: Pointer

    override var mouseDownCanMoveWindow: Bool { false }

    /// The hosts take only their own controls' clicks; everywhere else is the pill.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // A hidden sidebar is slid away by a render offset, not removed, so the pill keeps
        // its native frame over the page's top-left corner: it must not take the page's clicks.
        guard !isHidden, alphaValue > 0, frame.contains(point),
              !(environment.inSidebar && LibrarySidebarCover.hidesSidebar(in: window)) else { return nil }
        let local = convert(point, from: superview)
        if glyphsShown, glyphHitFrames.contains(where: { $0.contains(local) }) {
            return glyphHost.hitTest(convert(local, to: glyphHost.superview)) ?? glyphHost
        }
        if let chipFrame, chipFrame.contains(local) {
            return contentHost.hitTest(convert(local, to: contentHost.superview)) ?? contentHost
        }
        if let menuFrame, menuFrame.contains(local) {
            return contentHost.hitTest(convert(local, to: contentHost.superview)) ?? contentHost
        }
        return self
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
        guard reachable(event) else { return }
        setHovering(true)
    }

    override func mouseExited(with event: NSEvent) { setHovering(false) }

    private func setHovering(_ on: Bool) {
        guard hovering != on else { return }
        hovering = on
        updateContent()
        updateGlyphs()
    }

    private var clickStarted = false

    override func mouseDown(with event: NSEvent) {
        clickStarted = environment.enabled
    }

    override func mouseUp(with event: NSEvent) {
        guard clickStarted else { return }
        clickStarted = false
        // `onTapGesture`: a click that ends over the pill.
        guard environment.enabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        open()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            holdBar(false)
            hovering = false
            clickStarted = false
        } else {
            navigationAnchor.refresh?()
        }
    }

    // MARK: Accessibility

    // The pill is a group of its endpoint and its controls (`.accessibilityElement(children: .contain)`).
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Address" }
}

// MARK: - SwiftUI parts

/// The pill's ground, label, zoom chip and focus ring — `PillBody.field` for the sidebar's
/// face, without its hover glyphs (`NativePillGlyphs`).
struct NativePillContent: View {
    struct Inputs: Equatable {
        var tab: Tab?
        var host = ""
        var address = ""
        var zoom: String?
        var compact = false
        var hovering = false
        var ringShown = false
        var glyphsShown = false
        var glyphsWidth: CGFloat = 0
        var profileVisible = true
        var environment = NativePillEnvironment()

        static func == (a: Inputs, b: Inputs) -> Bool {
            a.tab === b.tab && a.host == b.host && a.address == b.address && a.zoom == b.zoom
                && a.compact == b.compact && a.hovering == b.hovering && a.ringShown == b.ringShown
                && a.glyphsShown == b.glyphsShown && a.glyphsWidth == b.glyphsWidth
                && a.profileVisible == b.profileVisible && a.environment == b.environment
        }
    }
    enum Part { case chip, menu }

    let inputs: Inputs
    let store: TabStore?
    @ObservedObject var siteControls: NativePillSiteControls
    var copyLink: () -> Void = {}
    let report: (Part, CGRect) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    var body: some View {
        let theme = inputs.environment.theme
        content
            .buttonStyle(TactileButtonStyle())
            .font(Look.pillGlyph)
            .foregroundStyle(Look.inkSecondary)
            .padding(.horizontal, Look.pillInset)
            .frame(height: Look.pillHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if Look.mac {
                    // Mac style: Safari's address field, a quiet capsule.
                    MacAddressFill(hovering: inputs.hovering)
                } else {
                    RoundedRectangle(cornerRadius: Look.pillRadius)
                        .fill(inputs.hovering ? theme.selected : theme.pillFill)
                }
            }
            .animation(reduced ? nil : Look.quick, value: inputs.hovering)
            .animation(reduced ? nil : Look.quick, value: inputs.compact)
            .vaneMotionPolicy()
            .overlay {
                // `addressKeyboardAction`'s ring, shown only for the keyboard.
                // Mac style's pill is a capsule.
                RoundedRectangle(cornerRadius: Look.mac ? Look.pillHeight / 2 : Look.pillRadius)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .opacity(inputs.ringShown ? 1 : 0)
                    .padding(1).allowsHitTesting(false).accessibilityHidden(true)
            }
            .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: inputs.ringShown)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .nativePillEnvironment(inputs.environment, store: store)
            // The hosts fill the pill: frames reported in this space are the pill view's own.
            .coordinateSpace(.named(PillGlyphHitFrames.space))
    }

    @ViewBuilder private var content: some View {
        if inputs.compact {
            HStack(spacing: Look.pillGlyphGap) {
                if inputs.address.isEmpty {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    Text("Search").font(Look.heading).lineLimit(1).accessibilityHidden(true)
                } else {
                    FadingHost(host: inputs.host)
                        .accessibilityHidden(true)
                        .vaneTooltip(inputs.address)
                }
                Spacer(minLength: 0)
                if let store {
                    PillOverflowMenu(store: store, tab: inputs.tab, address: inputs.address, zoom: inputs.zoom,
                                     profileVisible: inputs.profileVisible, showingSiteControls: $siteControls.shown,
                                     copyLink: copyLink)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillGlyphHitFrames.space)) } action: { report(.menu, $0) }
                }
            }
        } else {
            HStack(spacing: Look.pillGlyphGap) {
                PillAddressLabel(address: inputs.address, host: inputs.host, reduced: reduced)
                if let zoom = inputs.zoom, let tab = inputs.tab {
                    ZoomChip(label: zoom, tab: tab)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillGlyphHitFrames.space)) } action: { report(.chip, $0) }
                }
            }
            // Hidden, the glyphs lend their width to the host, as in Arc.
            .padding(.trailing, inputs.glyphsShown && inputs.glyphsWidth > 0
                     ? inputs.glyphsWidth + Look.pillGlyphGap - Look.pillGlyphOutset : 0)
            // Paced with the glyphs' own fade rather than jumping under them as they go.
            .animation(reduced ? nil : Look.feedback, value: inputs.glyphsShown)
            .animation(reduced ? nil : Look.pillChange, value: inputs.address.isEmpty)
        }
    }
}

/// The pinned extensions, Copy Link and Site Controls: `PillBody.fullContent`'s trailing
/// overlay, laid over the content's host at the same place.
struct NativePillGlyphs: View {
    struct Inputs: Equatable {
        var full = true
        var tab: Tab?
        var address = ""
        var site = SiteControlModel()
        var copied = false
        var revealed = false
        var profileVisible = true
        var environment = NativePillEnvironment()

        static func == (a: Inputs, b: Inputs) -> Bool {
            a.full == b.full && a.tab === b.tab && a.address == b.address && a.site == b.site && a.copied == b.copied
                && a.revealed == b.revealed && a.profileVisible == b.profileVisible && a.environment == b.environment
        }
    }

    let inputs: Inputs
    let store: TabStore?
    @ObservedObject var siteControls: NativePillSiteControls
    let copyLink: () -> Void
    let report: (CGRect) -> Void
    let shown: (Bool) -> Void
    let hits: ([CGRect]) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    var body: some View {
        Group {
            if let store, inputs.full {
                HStack(spacing: Look.pillGlyphGap) {
                    PinnedExtensions(store: store, tab: inputs.tab, revealed: inputs.revealed, reduced: reduced)
                    if !inputs.address.isEmpty, let tab = inputs.tab, tab.easelID == nil {
                        PillHoverGlyphs(tab: tab, site: inputs.site, showingSiteControls: $siteControls.shown,
                                        copied: inputs.copied, profileVisible: inputs.profileVisible,
                                        address: inputs.address, revealed: inputs.revealed, copyLink: copyLink)
                            .transition(.opacity)
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillGlyphHitFrames.space)) } action: { report($0) }
                .onPreferenceChange(PillGlyphsShown.self) { shown($0) }
                .onPreferenceChange(PillGlyphHitFrames.self) { hits($0) }
            }
        }
        .buttonStyle(TactileButtonStyle())
        .font(Look.pillGlyph)
        .foregroundStyle(Look.inkSecondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .padding(.trailing, Look.pillInset - Look.pillGlyphOutset)
        .animation(reduced ? nil : Look.pillChange, value: inputs.address.isEmpty)
        .vaneMotionPolicy()
        .nativePillEnvironment(inputs.environment, store: store)
            // The hosts fill the pill: frames reported in this space are the pill view's own.
            .coordinateSpace(.named(PillGlyphHitFrames.space))
    }
}

private extension View {
    /// What the sidebar's environment held for the pill, inside a host of its own.
    @ViewBuilder func nativePillEnvironment(_ environment: NativePillEnvironment, store: TabStore?) -> some View {
        let view = self
            .environment(\.spaceChromeTheme, environment.theme)
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.windowDragGroundInSidebar, environment.inSidebar)
            .disabled(!environment.enabled)
            .tint(environment.theme.accent)
            .accentColor(environment.theme.accent)
        if let store { view.environmentObject(store) } else { view }
    }
}
