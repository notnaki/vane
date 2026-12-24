import AppKit
import Combine
import SwiftUI

/// The sidebar's `TopRow` drawn by AppKit: the lights' gap, the sidebar toggle and the
/// page's back, forward and reload, laid out and painted as `TopRowContent` does.
///
/// SwiftUI's row observed the store, so every tab opened, switched or archived and every
/// Space switch re-evaluated it inside the window's one big update. This view follows the
/// selected tab and the window itself, so those publications never reach SwiftUI here;
/// the representable only hands down what the environment knows. The SwiftUI row stays
/// for the welcome sample and the toolbar strip.
struct NativeTopRow: NSViewRepresentable {
    let store: TabStore
    /// Off while View › Show Toolbar has the page's buttons; the lights and toggle stay.
    var showsNavigation = true
    @Environment(\.spaceChromeTheme) private var theme
    @Environment(\.windowDragGroundInSidebar) private var inSidebar
    @Environment(\.sidebarWindowWidth) private var available
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> NativeTopRowView { NativeTopRowView() }

    func updateNSView(_ view: NativeTopRowView, context: Context) {
        let transaction = context.transaction
        view.configure(store: store, showsNavigation: showsNavigation, theme: theme, inSidebar: inSidebar,
                       available: available, enabled: enabled,
                       animated: transaction.animation != nil && !transaction.disablesAnimations)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeTopRowView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? nsView.idealWidth
        return CGSize(width: width, height: Look.topRow)
    }

    static func dismantleNSView(_ view: NativeTopRowView, coordinator: ()) { view.detach() }
}

@MainActor final class NativeTopRowView: NSView {
    let toggle = NativeTopRowButton(symbols: ["sidebar.left"])
    let back = NativeTopRowButton(symbols: ["arrow.left"])
    let forward = NativeTopRowButton(symbols: ["arrow.right"])
    let overflow = NativeTopRowButton(symbols: ["ellipsis"])
    let reload = NativeTopRowButton(symbols: ["arrow.clockwise", "xmark"])
    private let overflowMenu = ChromeMenuAnchor()

    private weak var store: TabStore?
    private var showsNavigation = true
    private var available = CGFloat.infinity
    private var controlEnabled = true
    private var theme = SpaceChromeTheme()
    private var inSidebar = false
    private var dragging = false
    private var fullScreen = false
    private var laidOutOverflow: Bool?
    private var configured = false
    /// The selected tab, held as `LiveNavButtons` held it, and what is drawn of it.
    private var tab: Tab?
    private var canGoBack = false
    private var canGoForward = false
    private var loading = false
    private var storeWatch: Set<AnyCancellable> = []
    private var tabWatch: Set<AnyCancellable> = []
    private var appWatch: Set<AnyCancellable> = []
    private var recheckQueued = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Look.sidebarWidth - Look.inset * 2, height: Look.topRow))
        wantsLayer = true
        setAccessibilityElement(false)
        // Reading order, as the row's HStack gives it.
        for button in [toggle, back, forward, overflow, reload] { addSubview(button) }
        overflow.isHidden = true
        overflowMenu.attach(overflow, theme: theme)

        toggle.label = "Toggle Sidebar"
        toggle.value = { [weak self] in self?.store.map { $0.sidebarShown ? "Shown" : "Hidden" } }
        toggle.action = { [weak self] in self?.store?.toggleSidebar() }
        back.label = "Back"
        back.action = { [weak self] in self?.tab?.back() }
        forward.label = "Forward"
        forward.action = { [weak self] in self?.tab?.forward() }
        overflow.label = "Navigation Actions"
        overflow.action = { [weak self] in self?.showOverflow() }
        reload.action = { [weak self] in
            guard let self, let tab else { return }
            if loading { tab.stop() } else { tab.reload() }
        }

        // Search takes hover from everything behind it as it opens.
        NotificationCenter.default.publisher(for: SearchCover.opened)
            .sink { [weak self] _ in self?.buttons.forEach { $0.searchOpened() } }
            .store(in: &appWatch)
        NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification),
                   NotificationCenter.default.publisher(for: VaneWindow.fullScreenFailed))
            .sink { [weak self] in self?.syncFullScreen($0) }
            .store(in: &appWatch)
        SidebarWidth.shared.$width.dropFirst()
            .sink { [weak self] _ in self?.needsLayout = true }
            .store(in: &appWatch)
        Dragging.shared.$tab.combineLatest(Dragging.shared.$folder)
            .map { $0 != nil || $1 != nil }
            .removeDuplicates()
            .sink { [weak self] in self?.dragging = $0; self?.refreshTooltips() }
            .store(in: &appWatch)
        NotificationCenter.default.publisher(for: Keybindings.changed)
            .sink { [weak self] _ in self?.refreshTooltips() }
            .store(in: &appWatch)
        refreshEnabled()
        refreshTooltips()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var buttons: [NativeTopRowButton] { [toggle, back, forward, overflow, reload] }

    var idealWidth: CGFloat {
        let layout = chromeLayout
        return (fullScreen ? 0 : Look.trafficLights + layout.headerSpacing) + Look.control * 4 + layout.navigationSpacing * 2
    }

    func configure(store: TabStore, showsNavigation: Bool, theme: SpaceChromeTheme, inSidebar: Bool,
                   available: CGFloat, enabled: Bool, animated: Bool) {
        if self.store !== store { observe(store) }
        if self.theme != theme || self.inSidebar != inSidebar {
            self.theme = theme
            self.inSidebar = inSidebar
            overflowMenu.attach(overflow, theme: theme)
            refreshTooltips()
        }
        if controlEnabled != enabled {
            controlEnabled = enabled
            if !enabled { dismissOverflow() }
            refreshEnabled()
        }
        if self.available != available {
            self.available = available
            needsLayout = true
        }
        if self.showsNavigation != showsNavigation {
            self.showsNavigation = showsNavigation
            if configured { place(animated: animated) } else { needsLayout = true }
        }
        configured = true
    }

    func detach() {
        dismissOverflow()
        storeWatch.removeAll()
        tabWatch.removeAll()
        appWatch.removeAll()
        tab = nil
        store = nil
        back.history = nil
        forward.history = nil
    }

    // MARK: Observation

    private func observe(_ store: TabStore) {
        self.store = store
        storeWatch.removeAll()
        // The new values, as they are published: the selection and the tabs it is among.
        store.$current.sink { [weak self, weak store] id in
            guard let self, let store else { return }
            follow(Self.active(id, in: store.tabs, store: store))
        }.store(in: &storeWatch)
        store.$tabs.dropFirst().sink { [weak self, weak store] tabs in
            guard let self, let store else { return }
            follow(Self.active(store.current, in: tabs, store: store))
        }.store(in: &storeWatch)
        // Anything else that can change `active` (a lock): checked once after the turn.
        store.objectWillChange.sink { [weak self] in self?.queueRecheck() }.store(in: &storeWatch)
        // A parked profile has no window and misses its window's transitions, so re-read on
        // every return to view.
        store.$profileVisible.sink { [weak self] _ in self?.syncFullScreen() }.store(in: &storeWatch)
    }

    private static func active(_ id: Tab.ID?, in tabs: [Tab], store: TabStore) -> Tab? {
        guard let id else { return nil }
        return tabs.first { $0.id == id && !store.isTabLocked($0.id) }
    }

    private func queueRecheck() {
        guard !recheckQueued else { return }
        recheckQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            recheckQueued = false
            if let store { follow(store.active) }
        }
    }

    private func follow(_ next: Tab?) {
        guard next !== tab else { return }
        // `NavGlyphs` dismisses the overflow menu as the tab changes under it.
        dismissOverflow()
        tab = next
        tabWatch.removeAll()
        // Reload's enabling and the history menus are about this tab.
        refreshEnabled()
        guard let next else {
            apply(back: false, forward: false, loading: false)
            return
        }
        // Each publishes its new value as it is set, and its current one now.
        next.$canGoBack.sink { [weak self] in self?.apply(back: $0) }.store(in: &tabWatch)
        next.$canGoForward.sink { [weak self] in self?.apply(forward: $0) }.store(in: &tabWatch)
        next.$loading.sink { [weak self] in self?.apply(loading: $0) }.store(in: &tabWatch)
    }

    private func apply(back: Bool? = nil, forward: Bool? = nil, loading: Bool? = nil) {
        var enabling = false
        if let back, back != canGoBack { canGoBack = back; enabling = true }
        if let forward, forward != canGoForward { canGoForward = forward; enabling = true }
        if enabling { refreshEnabled() }
        if let loading, loading != self.loading {
            self.loading = loading
            dismissOverflow()
            // The crossfade runs on any change, a tab switch included, as SwiftUI's
            // `.animation(value: loading)` did; not while the row is first put up.
            reload.show(glyph: loading ? 1 : 0, animated: window != nil)
            refreshTooltips()
        }
    }

    private func refreshEnabled() {
        // `.disabled` on each glyph, inside whatever the sidebar's environment says.
        toggle.setEnabled(controlEnabled)
        back.setEnabled(controlEnabled && canGoBack)
        forward.setEnabled(controlEnabled && canGoForward)
        overflow.setEnabled(controlEnabled)
        reload.setEnabled(controlEnabled && tab != nil)
        let tab = tab
        // Arc: hold it, or right-click it, for the pages behind this one.
        func history(_ back: Bool) -> @MainActor () -> NSMenu? {
            { tab.flatMap { NavHistory.menu(for: $0, back: back) } }
        }
        back.history = canGoBack && controlEnabled ? history(true) : nil
        forward.history = canGoForward && controlEnabled ? history(false) : nil
    }

    private func refreshTooltips() {
        let open = !dragging
        func set(_ button: NativeTopRowButton, _ title: String, hint: String? = nil, shortcut: String? = nil) {
            button.configureTooltip(title: title, hint: hint, shortcut: shortcut, enabled: open,
                                    theme: theme, inSidebar: inSidebar)
        }
        set(toggle, "Toggle Sidebar", shortcut: Keybindings.binding(for: .toggleSidebar).display)
        set(back, "Back", hint: "Hold for recent pages", shortcut: Keybindings.binding(for: .back).display)
        set(forward, "Forward", hint: "Hold for recent pages", shortcut: Keybindings.binding(for: .forward).display)
        set(overflow, "Navigation Actions", hint: "Reload and toggle sidebar")
        set(reload, loading ? "Stop Loading" : "Reload Page", shortcut: loading ? nil : Keybindings.binding(for: .reload).display)
        reload.label = loading ? "Stop Loading" : "Reload Page"
    }

    private func showOverflow() {
        guard let store else { return }
        overflowMenu.show(NavigationOverflow.items(tab: tab, toggleSidebar: { [weak store] in store?.toggleSidebar() }),
                          title: "Navigation Actions", showsPointer: true)
    }

    private func dismissOverflow() {
        if overflowMenu.isPresented { ChromeMenu.shared.dismiss() }
    }

    // MARK: Full screen

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { dismissOverflow() } else { syncFullScreen() }
    }

    /// Full screen hides the traffic lights, so the toggle takes their corner.
    private func syncFullScreen(_ note: Notification? = nil) {
        // A parked profile follows the window it is parked in, so a swipe pre-renders it right.
        guard let store, let window = store.window ?? store.parkedIn else { return }
        let now: Bool
        // On `will…` the transition is what is about to show, whatever the mask says yet.
        switch (note?.object as? NSWindow === window) ? note?.name : nil {
        case NSWindow.willEnterFullScreenNotification?: now = true
        case NSWindow.willExitFullScreenNotification?: now = false
        default: now = window.styleMask.contains(.fullScreen)
        }
        guard fullScreen != now else { return }
        fullScreen = now
        needsLayout = true
    }

    // MARK: Layout

    private var chromeLayout: SidebarChromeLayout {
        SidebarChromeLayout(width: SidebarWidth.fitting(SidebarWidth.shared.width, in: available), fullScreen: fullScreen)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    /// `TopRowContent`'s HStack: [lights] [toggle] Spacer [back forward reload|…], its
    /// header spacing between every pair; the glyphs' own HStack inside the last.
    private func place(animated: Bool) {
        let layout = chromeLayout
        let overflowChanged = laidOutOverflow.map { $0 != layout.usesOverflow } ?? false
        laidOutOverflow = layout.usesOverflow
        // The row animates its overflow change itself (`.animation(value: usesOverflow)`);
        // a toolbar flip follows its transaction.
        let animated = (animated || overflowChanged) && window != nil && !Motion.reduced
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        let y = pixel((bounds.height - Look.control) / 2)
        func slot(_ x: CGFloat) -> CGRect { CGRect(x: pixel(x), y: y, width: Look.control, height: Look.control) }

        var x: CGFloat = 0
        if !fullScreen { x += Look.trafficLights + layout.headerSpacing }
        let showsToggle = !layout.usesOverflow || !showsNavigation
        let gap = layout.navigationSpacing
        let navX = bounds.width - (Look.control * 3 + gap * 2)
        let nav: (CGFloat) -> CGRect? = { [showsNavigation] i in
            showsNavigation ? slot(navX + i * (Look.control + gap)) : nil
        }
        let frames: [(NativeTopRowButton, CGRect?)] = [
            (toggle, showsToggle ? slot(x) : nil),
            (back, nav(0)), (forward, nav(1)),
            (overflow, layout.usesOverflow ? nav(2) : nil),
            (reload, layout.usesOverflow ? nil : nav(2)),
        ]
        let duration = Look.quickSeconds
        for (button, frame) in frames {
            if let frame {
                let appearing = button.isHidden || button.leaving
                button.leaving = false
                if button.isHidden {
                    button.frame = frame
                    button.isHidden = false
                    if animated { button.alphaValue = 0 }
                }
                if animated {
                    if appearing { button.fade(to: 1, duration: duration) }
                    if button.frame != frame {
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = duration
                            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            context.allowsImplicitAnimation = true
                            button.animator().frame = frame
                        }
                    }
                } else {
                    if appearing { button.fade(to: 1, duration: 0) }
                    button.frame = frame
                }
            } else if !button.isHidden, !button.leaving {
                if button === overflow { dismissOverflow() }
                button.endInteraction()
                if animated {
                    button.leaving = true
                    button.fade(to: 0, duration: duration) { [weak button] in
                        guard let button, button.leaving else { return }
                        button.leaving = false
                        button.isHidden = true
                        button.alphaValue = 1
                    }
                } else {
                    button.isHidden = true
                }
            }
        }
    }

    // Only the glyphs take the pointer: the row's bare ground drags the window, as the
    // SwiftUI row's empty stack let it.
    // Hidden, the sidebar keeps its native frame over the page (see `NativeAddressPillView`).
    override func hitTest(_ point: NSPoint) -> NSView? {
        if inSidebar && LibrarySidebarCover.hidesSidebar(in: window) { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// One of the row's glyph buttons, as `TactileButtonStyle` and `NavigationTarget` draw it:
/// a 24 pt target with the hover fill, the press's scale and opacity, a tooltip and a
/// hold/right-click menu where there is one.
@MainActor final class NativeTopRowButton: NSView {
    var label = ""
    var value: (() -> String?)?
    var action: () -> Void = {}
    /// Back and forward with somewhere to go: press-and-hold, right-click and a VoiceOver action.
    var history: (@MainActor () -> NSMenu?)?
    /// Fading out of the row; takes no pointer.
    var leaving = false
    private(set) var enabled = true

    /// The label, scaled and dimmed together as SwiftUI's was: the fill under the glyphs.
    private let surface = NSView()
    private let fill = NativeTopRowFill()
    /// Each glyph is SwiftUI's own, in a host of its own that nothing re-evaluates: a glyph
    /// rasterized elsewhere lands a fraction of a pixel off the one SwiftUI draws in place.
    private let glyphs: [NSView]
    private var shown = 0
    private let tooltip = TabTooltipAnchorView()
    private var tooltipHint: String?
    private var tooltipShortcut: String?
    private var tracking: NSTrackingArea?
    /// Under the pointer (scale), and under it with search closed (fill).
    private var hovered = false
    private var hovering = false
    private var pressed = false
    private var mouseIsDown = false
    private var holdFired = false
    private var downAt = NSPoint.zero
    private var holding = false

    init(symbols: [String]) {
        glyphs = symbols.map { symbol in
            let host = NSHostingView(rootView: NativeTopRowGlyph(symbol: symbol))
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.setAccessibilityElement(false)
            return host
        }
        super.init(frame: NSRect(x: 0, y: 0, width: Look.control, height: Look.control))
        wantsLayer = true
        for view in [surface, fill] + glyphs {
            view.wantsLayer = true
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
        }
        fill.alphaValue = 0
        surface.addSubview(fill)
        for (i, glyph) in glyphs.enumerated() {
            glyph.alphaValue = i == 0 ? 1 : 0
            surface.addSubview(glyph)
        }
        addSubview(surface)
        tooltip.frame = bounds
        tooltip.autoresizingMask = [.width, .height]
        addSubview(tooltip)
        focusRingType = .default
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var reduced: Bool { Motion.reduced }

    // MARK: Drawing

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endInteraction() }
    }

    /// The reload button's crossfade to Stop and back: both glyphs stay, by opacity.
    func show(glyph index: Int, animated: Bool) {
        guard index != shown, glyphs.indices.contains(index) else { return }
        shown = index
        for (i, glyph) in glyphs.enumerated() {
            fade(glyph, to: i == index ? 1 : 0, animated && !reduced ? .easeOut(Look.quickSeconds) : nil)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if !enabled { cancelPress() }
        updateFill()
        updateSurface(nil)
        refreshTooltip()
        if !enabled, window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    /// Hover lit as search opens goes out at once.
    func searchOpened() {
        guard hovering else { return }
        hovering = false
        updateFill(animated: false)
    }

    /// Leaving the row: no press or hover carries over to its return.
    func endInteraction() {
        cancelPress()
        hovered = false
        hovering = false
        updateFill(animated: false)
        updateSurface(nil)
    }

    private func updateFill(animated: Bool = true) {
        fade(fill, to: enabled && hovering ? 1 : 0, animated && !reduced ? .easeOut(Look.quickSeconds) : nil)
    }

    /// `Feel09TactileSurface`: pressed 0.97 and 0.8, hovered 1.012; still when disabled or
    /// when the user asked for less motion, apart from the press's opacity.
    private func updateSurface(_ timing: LayerTiming?) {
        let still = reduced || !enabled
        let scale: CGFloat = still ? 1 : pressed ? 0.97 : hovered ? 1.012 : 1
        let opacity: CGFloat = pressed && enabled ? 0.8 : 1
        let timing = still || pressed ? nil : timing
        guard let layer else { return }
        // On this view's sublayers, about the target's centre: AppKit owns the transform
        // of a view's own layer, not the one it applies to the layers inside.
        let anchor = CGPoint(x: layer.bounds.width * layer.anchorPoint.x, y: layer.bounds.height * layer.anchorPoint.y)
        let dx = bounds.midX - anchor.x, dy = bounds.midY - anchor.y
        var transform = CATransform3DMakeTranslation(dx, dy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -dx, -dy, 0)
        animate(layer, "sublayerTransform", to: NSValue(caTransform3D: transform), timing) {
            layer.sublayerTransform = transform
        }
        fade(surface, to: opacity, timing)
    }

    private enum LayerTiming {
        case easeOut(TimeInterval)
        case spring(TimeInterval, CGFloat)
    }

    private func fade(_ view: NSView, to value: CGFloat, _ timing: LayerTiming?) {
        guard let layer = view.layer else { view.alphaValue = value; return }
        animate(layer, "opacity", to: NSNumber(value: Float(value)), timing) { view.alphaValue = value }
    }

    /// Sets the model value, then plays from what is on screen now to it, if it moves.
    private func animate(_ layer: CALayer, _ keyPath: String, to value: NSValue, _ timing: LayerTiming?,
                         set: () -> Void) {
        let from = layer.presentation()?.value(forKeyPath: keyPath) as? NSValue
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        set()
        if let timing, let from, !from.isEqual(value) {
            let animation: CABasicAnimation
            switch timing {
            case .easeOut(let duration):
                animation = CABasicAnimation(keyPath: keyPath)
                animation.duration = duration
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            case .spring(let duration, let bounce):
                let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
                spring.keyPath = keyPath
                spring.duration = spring.settlingDuration
                animation = spring
            }
            animation.fromValue = from
            animation.toValue = value
            animation.pinToDisplayRate(of: window?.screen)
            layer.add(animation, forKey: keyPath)
        } else {
            layer.removeAnimation(forKey: keyPath)
        }
        CATransaction.commit()
    }

    // MARK: Tooltip and accessibility

    func configureTooltip(title: String, hint: String?, shortcut: String?, enabled: Bool,
                          theme: SpaceChromeTheme, inSidebar: Bool) {
        let shortcut = shortcut == "" || shortcut == Keybinding.unassigned.display ? nil : shortcut
        tooltipHint = hint
        tooltipShortcut = shortcut
        tooltipTitle = title
        tooltipOpen = enabled
        tooltipTheme = theme
        tooltipInSidebar = inSidebar
        refreshTooltip()
    }
    private var tooltipTitle = ""
    private var tooltipOpen = true
    private var tooltipTheme = SpaceChromeTheme()
    private var tooltipInSidebar = false

    private func refreshTooltip() {
        tooltip.configure(title: tooltipTitle, hint: tooltipHint, shortcut: tooltipShortcut, centered: true,
                          enabled: tooltipOpen && enabled, theme: tooltipTheme, inSidebar: tooltipInSidebar)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { label }
    override func accessibilityHelp() -> String? {
        [tooltipTitle, tooltipHint, tooltipShortcut].compactMap { $0 }.joined(separator: ". ")
    }
    override func accessibilityValue() -> Any? { value?() }
    override func isAccessibilityEnabled() -> Bool { enabled }
    override func accessibilityPerformPress() -> Bool {
        guard enabled else { return false }
        action()
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        // Only where there is a history to show.
        guard history != nil else { return nil }
        return [NSAccessibilityCustomAction(name: "Show History") { [weak self] in
            self?.popMenu() ?? false
        }]
    }
    /// The same menu, where VoiceOver and Full Keyboard Access look for a right-click's.
    override func accessibilityPerformShowMenu() -> Bool { history != nil && popMenu() }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformShowMenu) { return history != nil }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    // MARK: Keyboard

    /// Keyboard navigation reaches it; a click does not take the keyboard from the page.
    override var acceptsFirstResponder: Bool {
        enabled && NSApp.isFullKeyboardAccessEnabled && NSApp.currentEvent?.type != .leftMouseDown
    }
    /// Nor in a hidden sidebar, which is only slid away: Tab would stop on nothing visible.
    override var canBecomeKeyView: Bool {
        acceptsFirstResponder && !isHiddenOrHasHiddenAncestor
            && !(tooltipInSidebar && LibrarySidebarCover.hidesSidebar(in: window))
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Look.cardRadius, yRadius: Look.cardRadius).fill()
    }
    override func keyDown(with event: NSEvent) {
        if enabled, event.charactersIgnoringModifiers == " " { action() } else { super.keyDown(with: event) }
    }

    // MARK: Pointer

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !leaving, !isHidden, alphaValue > 0 else { return nil }
        return frame.contains(point) ? self : nil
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
        hovered = true
        hovering = !SearchCover.blocksHover(onSearchSurface: false)
        updateFill()
        updateSurface(.easeOut(UIAnimation.feedback.duration(0.12)))
    }

    override func mouseExited(with event: NSEvent) {
        guard hovered || hovering else { return }
        hovered = false
        hovering = false
        updateFill()
        updateSurface(.easeOut(UIAnimation.feedback.duration(0.12)))
    }

    private func setPressed(_ next: Bool) {
        guard next != pressed else { return }
        pressed = next
        if next {
            InteractionSounds.play(.press)
            updateSurface(nil)
        } else {
            updateSurface(.spring(UIAnimation.feedback.duration(0.16), 0.08))
        }
    }

    private func cancelPress() {
        cancelHold()
        mouseIsDown = false
        setPressed(false)
    }

    private func cancelHold() {
        guard holding else { return }
        holding = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hold), object: nil)
    }

    private func inside(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        // Control-click is the secondary click on every Mac with one button.
        if event.modifierFlags.contains(.control) {
            if history != nil { _ = popMenu() }
            return
        }
        holdFired = false
        guard enabled else { return }
        mouseIsDown = true
        downAt = event.locationInWindow
        setPressed(true)
        // `holdMenu`'s long press, beside the click.
        guard history != nil else { return }
        holding = true
        perform(#selector(hold), with: nil, afterDelay: Look.holdDelay, inModes: [.common])
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseIsDown else { return }
        // A hold that wanders off is a drag, not a hold (the long press's 10 pt).
        if hypot(event.locationInWindow.x - downAt.x, event.locationInWindow.y - downAt.y) > 10 { cancelHold() }
        setPressed(inside(event))
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseIsDown else { return }
        let fire = inside(event) && enabled && !holdFired
        cancelPress()
        if fire { action() }
    }

    @objc private func hold() {
        holding = false
        guard mouseIsDown, pressed, history != nil else { return }
        holdFired = true
        cancelPress()
        _ = popMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        if history != nil { _ = popMenu() } else { super.rightMouseDown(with: event) }
    }

    /// Under the glyph, the way a pop-up button drops its list (`HoldTarget`).
    @discardableResult private func popMenu() -> Bool {
        guard let menu = history?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -Look.rowGap), in: self)
        return true
    }
}

/// A glyph as `TopRowContent` drew it: `Look.icon` in `Look.inkSecondary`, centred in its target.
struct NativeTopRowGlyph: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(Look.icon)
            .foregroundStyle(Look.inkSecondary)
            .frame(width: Look.control, height: Look.control)
            .accessibilityHidden(true)
    }
}

/// `NavigationTarget`'s hover fill: `chromeTheme.hovered` (the same at every Space) in the
/// card's rounded square, resolved for the window's appearance.
@MainActor final class NativeTopRowFill: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = Look.cardRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = Look.nsInk(Look.hoveredAlpha).cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
