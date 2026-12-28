import AppKit
import SwiftUI

/// Arc's toasts: a small pill that slides up from the bottom of the sidebar to say what just
/// happened — "Archived Swift Forums", "Copied URL" — sometimes with one verb beside it,
/// usually Undo. It goes on its own after `Look.toastDuration`; a pointer resting on it holds
/// it there, because the verb is the point and a moving target is not a button.
///
/// One store app-wide rather than one per window: there is one pointer, one keyboard and so
/// one event at a time worth telling the user about. `owner` remembers which window it
/// happened in, and only that window draws it.
/// ponytail: no toast history and no stack — one ordinary toast at a time, replaced by
/// whatever happens next, because the verb on the newest is the only one anybody is
/// reaching for. Ceiling: a Notification-Center-style drawer of past toasts, which Arc
/// does not have either.
@MainActor package final class Toasts: ObservableObject {
    package struct Toast: Identifiable {
        /// Settable so a toast that changes its mind — "Downloading… 42%", then "…43%" —
        /// keeps one identity and rewrites the pill in place instead of sliding a new one
        /// up from the sidebar's edge on every tick.
        package var id = UUID()
        /// Rewriting a stable slot still replaces its action, even when its title is unchanged.
        var actionGeneration = UUID()
        let text: String
        let action: (title: String, run: @MainActor () -> Void)?
        /// A sticky toast is up because something is still true, not because something just
        /// happened: no clock, and an × of its own. The updater is the only thing with one.
        var sticky = false
        /// The updater, from offer through failure or finished install: drawn as Arc's
        /// "New Version Available" pill, which a resting pointer opens into a card holding
        /// the verb (Update, Restart and Update) or the progress.
        var updateReady = false
        /// In that card, where the update got to ("Downloading… 42%", "Update failed"):
        /// the closed pill's title, and a line above the verb when open. `nil` when the
        /// title alone says it.
        var status: String? = nil
        /// The first launch after an update: Arc's "Update Complete" card, whose verb shimmers.
        var updateComplete = false
        /// The update card's title ("New Vane Nightly Available"), set by the updater from
        /// the release on offer.
        var title: String? = nil
        /// The window it happened in, so only that window draws it. On the toast
        /// rather than the store: a toast from a second window must not drag the one
        /// already showing into the wrong sidebar. `nil` means every window, which is what a
        /// toast about the app itself rather than about a page wants.
        var owner: ObjectIdentifier? = nil
        /// Set for a toast a page caused (a blocked pop-up): its verb ignores a click until
        /// then, so a page can't put "Allow" under a click it is expecting.
        var armedAt: ContinuousClock.Instant? = nil
        /// The mark before the text; `nil` takes the kind's own (none for `.normal`).
        var icon: Icon? = nil
        var kind: Kind = .normal
        /// A dimmer second line under a semibold title, wrapping to two lines; such a toast
        /// stays up longer, because there is more of it to read.
        var detail: String? = nil
        /// What VoiceOver reads in place of the title, for a toast whose short text drops a
        /// name the pill does not show ("Tab archived" is "Archived Swift Forums").
        var spoken: String? = nil
    }

    /// The mark at a toast's leading edge.
    package enum Icon {
        case symbol(String)
        /// A page's own icon, captured when the toast went up: an archived tab is gone by
        /// the time the pill draws.
        case favicon(NSImage)
        /// Still going: the toast that a result will replace.
        case spinner
    }

    /// What the toast is saying. Sets the icon's ink, and the icon when none is given.
    package enum Kind {
        case normal, error, info

        var defaultIcon: Icon? {
            switch self {
            case .normal: nil
            case .error: .symbol("exclamationmark.triangle")
            case .info: .symbol("info.circle")
            }
        }
    }

    /// The pure part: what is on screen and in what order.
    package struct Queue {
        /// The ordinary toast on screen. There is only ever one: a second thing happening
        /// is not a pile to read, it is the news, and it takes the pill.
        private(set) var latest: Toast?
        /// The sticky one, kept apart because it does not age out and must not be the thing
        /// an ordinary toast replaces. It sits above: it has been there longest.
        package private(set) var sticky: Toast?

        /// Top to bottom as drawn: the notice that is still true above, the thing that just
        /// happened below it and nearest the footer. Two pills is the most there can be.
        var showing: [Toast] { [sticky, latest].compactMap { $0 } }
        var current: Toast? { latest ?? sticky }

        /// Puts a toast up and hands back whichever one it pushed off, so the caller can
        /// stop that one's clock — a replaced toast must not come back to dismiss its
        /// successor three seconds later.
        @discardableResult mutating func push(_ toast: Toast) -> Toast? {
            defer { latest = toast }
            return latest
        }

        mutating func dismiss(_ id: UUID) {
            if latest?.id == id { latest = nil }
            if sticky?.id == id { sticky = nil }
        }

        /// One sticky toast at a time: the second is the same update saying something newer,
        /// never a second thing to read.
        mutating func stick(_ toast: Toast) { sticky = toast }
    }

    package static let shared = Toasts()

    @Published package private(set) var queue = Queue()
    /// Which pills the pointer is resting on. Per toast rather than one flag: holding the
    /// ordinary toast you are reaching for must not freeze the sticky notice above it.
    @Published private(set) var hovering: Set<UUID> = []
    /// One clock per toast, because each has its own `Prefs.toastSeconds`. Cancelled when
    /// it goes — including when a newer toast takes its place.
    private var timers: [UUID: Task<Void, Never>] = [:]

    deinit { timers.values.forEach { $0.cancel() } }

    var current: Toast? { queue.current }
    var showing: [Toast] { queue.showing }

    /// `store` is the window the event happened in; the menus pass nothing and get the key
    /// window, which is where the shortcut was pressed.
    /// Automatic page notices may fill an empty ordinary slot, but must not replace an
    /// action the user can still take — including one held past its expiry by hovering.
    /// `spoken` replaces the title for VoiceOver when the text leaves out a name.
    /// False when `replacingCurrent` was off and another toast kept its place.
    @discardableResult
    package static func show(_ text: String, icon: Icon? = nil, kind: Kind = .normal, detail: String? = nil,
                     spoken: String? = nil, action: (title: String, run: @MainActor () -> Void)? = nil,
                     in store: TabStore? = Windows.current, replacingCurrent: Bool = true,
                     raisedByPage: Bool = false) -> Bool {
        // A pill owned by a window that has closed is drawn nowhere; it must not hold off
        // a page notice in the windows that are left (an Undo waits for ever under VoiceOver).
        let blocking = shared.queue.latest.map { toast in
            toast.owner.map { owner in
                TabStore.all.contains { !$0.isParked && ObjectIdentifier($0) == owner }
            } ?? true
        } ?? false
        guard replacingCurrent || !blocking else { return false }
        shared.put(Toast(text: text, action: action,
                         owner: store.map(ObjectIdentifier.init),
                         armedAt: raisedByPage ? .now + SitePermissionPrompt.armDelay : nil,
                         icon: icon, kind: kind, detail: detail, spoken: spoken))
        return true
    }

    /// Up it goes, and whatever was showing goes with it — clock, hover and all. Dropping
    /// the old one's timer here is the point: left running, it would wake up on the pill
    /// that replaced it and take *that* one away early.
    private func put(_ toast: Toast) {
        if let gone = queue.push(toast) {
            timers.removeValue(forKey: gone.id)?.cancel()
            hovering.remove(gone.id)
        }
        schedule(toast)
        announce(toast)
    }

    /// The pill is a small thing far from the VoiceOver cursor: say it, and that it has a button.
    private func announce(_ toast: Toast) {
        axAnnounce([toast.spoken ?? Self.spoken(toast.text), toast.detail, toast.action.map { "\($0.title) button" }]
            .compactMap { $0 }.joined(separator: ". "))
    }

    /// A toast with no clock, showing until its × or its verb takes it away. `id` is the
    /// caller's, so the same pill can be rewritten as its news changes.
    package static func stick(_ text: String, id: UUID,
                      action: (title: String, run: @MainActor () -> Void)? = nil,
                      updateReady: Bool = false, updateComplete: Bool = false, status: String? = nil,
                      title: String? = nil) {
        let previous = shared.queue.sticky
        if let previous, previous.id != id { shared.dismiss(previous) }
        let toast = Toast(id: id, text: text, action: action, sticky: true, updateReady: updateReady,
                          status: status, updateComplete: updateComplete, title: title)
        shared.queue.stick(toast)
        // Once: the same notice is rewritten on every percent of a download. And again when
        // it has something new to press: the download is ready, or failed.
        if previous?.id != id || (action != nil && previous?.action?.title != action?.title) { shared.announce(toast) }
    }

    /// Only the toast that put it there can take it back, by id — a stale caller must not
    /// clear a notice that has since been replaced.
    static func unstick(_ id: UUID) {
        guard let toast = shared.queue.sticky, toast.id == id else { return }
        shared.dismiss(toast)
    }

    /// A toast's text as it is read out: the same sentence with its emphasis markers gone,
    /// so VoiceOver never says "star star v zero point two star star".
    nonisolated static func spoken(_ text: String) -> String {
        (try? AttributedString(markdown: text)).map { String($0.characters) } ?? text
    }

    func hover(_ toast: Toast, _ inside: Bool) {
        guard queue.showing.contains(where: { $0.id == toast.id }) else { return }
        if inside {
            hovering.insert(toast.id)
            timers.removeValue(forKey: toast.id)?.cancel()
        } else if hovering.remove(toast.id) != nil {
            schedule(toast)
        }
    }

    /// The pill was pressed: take the toast away, then run the verb — "Undo" twice is not a
    /// thing, and the toast is what stops it being one. Away first, because a verb that puts
    /// a new toast up (the updater's "Update" does) would otherwise have it removed out from
    /// under it a line later.
    func act(_ toast: Toast) {
        guard let current = queue.showing.first(where: { $0.id == toast.id }),
              current.actionGeneration == toast.actionGeneration,
              current.armedAt.map({ ContinuousClock.now >= $0 }) ?? true else { return }
        dismiss(current)
        current.action?.run()
    }

    package func dismiss(_ toast: Toast) {
        timers.removeValue(forKey: toast.id)?.cancel()
        hovering.remove(toast.id)
        queue.dismiss(toast.id)
    }

    /// A sticky toast has no clock: it is there until the × or the verb, and a timer that
    /// took it away would be the one bug this kind of toast exists to not have.
    private func schedule(_ toast: Toast) {
        guard !toast.sticky, queue.latest?.id == toast.id,
              !hovering.contains(toast.id) else { return }
        timers[toast.id]?.cancel()
        // The VoiceOver cursor cannot cross the window in three seconds, and it holds nothing
        // the way a resting pointer does: a button waits until the next toast.
        if toast.action != nil, NSWorkspace.shared.isVoiceOverEnabled { return }
        // A second line is more to read: half as long again.
        let seconds = Prefs.toastSeconds * (toast.detail == nil ? 1 : 1.5)
        timers[toast.id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled, !hovering.contains(toast.id) else { return }
            dismiss(toast)
        }
    }
}

/// Slots preserve the sidebar's media-player spacing and the Library's footer placement
/// without mounting a second copy of the live toast or its accessibility actions.
struct ToastBounds: PreferenceKey {
    package enum Target: Hashable { case page, sidebar, library, sidebarCovered }
    static let defaultValue: [Target: Anchor<CGRect>] = [:]
    /// The page's bottom-left corner, 16pt in from the card on both sides, or a gap above
    /// the download box while that is there. The host adds `Look.inset` on each side itself.
    static func corner(of page: CGRect, sidebarWidth: CGFloat, downloadsVisible: Bool) -> CGRect {
        let box = DownloadFeedbackBounds.destination(page: page, bucket: nil, chrome: false)
        let bottom = downloadsVisible ? (box?.minY ?? page.maxY) - Look.inset : page.maxY - 16
        return CGRect(x: page.minX + 16 - Look.inset, y: page.minY,
                      width: min(sidebarWidth, max(0, page.width - 32 + 2 * Look.inset)),
                      height: max(0, bottom - page.minY))
    }
    static func reduce(value: inout [Target: Anchor<CGRect>],
                       nextValue: () -> [Target: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ToastAnchor: View {
    let target: ToastBounds.Target
    var covered = false

    var body: some View {
        Color.clear.frame(height: 0)
            .anchorPreference(key: ToastBounds.self, value: .bounds) {
                covered ? [target: $0, .sidebarCovered: $0] : [target: $0]
            }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Keep one host alive through docking, hiding, edge reveal and Library navigation.
/// Moving its layout slot preserves the current pill, hover hold and action generation.
struct ToastPresentation: ViewModifier {
    @ChromeObserved var store: TabStore
    let sidebarWidth: CGFloat
    @EnvironmentObject private var downloads: DownloadFeedback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(ToastBounds.self) { bounds in
            ToastSlot(store: store, gesture: store.libraryGesture, bounds: bounds, sidebarWidth: sidebarWidth,
                      downloadsVisible: downloads.start != nil)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick,
                       value: downloads.start?.id)
        }
    }
}

/// Its own view, so a swipe's start and end re-render the pill alone.
private struct ToastSlot: View {
    @ChromeObserved var store: TabStore
    @ObservedObject var gesture: LibraryGesture
    let bounds: [ToastBounds.Target: Anchor<CGRect>]
    let sidebarWidth: CGFloat
    let downloadsVisible: Bool
    /// Where the Library was when its open/close slide last landed. The slide plays on the
    /// render server (`LibrarySlideAnimator`) while SwiftUI lays out the destination at
    /// once, so a pill drawn mid-slide jumps to the footer the panel has not reached yet.
    @State private var settledOpen: Bool?
    /// A slide is still playing, even one toggled back to where it started.
    @State private var settling = false

    var body: some View {
        // Out at the click, back at its new slot once the slide lands, like a swipe.
        let sliding = settling || (settledOpen.map { $0 != store.libraryOpen } ?? false)
        GeometryReader { geometry in
            let sidebarVisible = store.sidebarShown || store.sidebarPeeking
            let chrome = store.libraryOpen || sidebarVisible
            let anchor = store.libraryOpen ? bounds[.library]
                : sidebarVisible ? bounds[.sidebar] : bounds[.page]
            if let anchor {
                let slot = geometry[anchor]
                let target = chrome ? slot : ToastBounds.corner(
                    of: slot, sidebarWidth: sidebarWidth, downloadsVisible: downloadsVisible)
                let covered = store.palette != nil ||
                    (!store.libraryOpen && sidebarVisible && bounds[.sidebarCovered] != nil)
                ToastHost(alignment: chrome ? .center : .leading)
                    .frame(width: target.width, alignment: chrome ? .center : .leading)
                    .padding(.leading, target.minX)
                    .padding(.bottom, max(0, geometry.size.height - target.maxY))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    // A swipe's landing moves the pill while it is faded out, not on screen.
                    .transaction(value: gesture.progress == nil) { $0.animation = nil }
                    .transaction(value: sliding) { $0.animation = nil }
                    .opacity(sliding ? 0 : 1)
                    .transaction(value: sliding) { t in
                        // Out at once, even inside a swipe's own fade back in.
                        if sliding { t.animation = nil; t.disablesAnimations = true; return }
                        guard !Motion.spaceReduced else { return }
                        t.animation = Look.quick
                        t.disablesAnimations = false
                    }
                    // Out under a finger, back at its new slot once the swipe lets go:
                    // carried between the two, its resizing read as a glitch.
                    .opacity(gesture.progress == nil ? 1 : 0)
                    .transaction(value: gesture.progress == nil) { t in
                        guard !Motion.spaceReduced else { return }
                        t.animation = Look.quick
                        t.disablesAnimations = false
                    }
                    .opacity(covered ? 0 : 1)
                    .disabled(covered)
                    .allowsHitTesting(!covered && !sliding && gesture.progress == nil)
                    .accessibilityHidden(covered)
            }
        }
        .task(id: store.libraryOpen) {
            let open = store.libraryOpen
            if settledOpen != nil, !Motion.spaceReduced {
                // A newer open/close cancels this one and starts its own wait, leaving
                // `settling` up. Long enough for a click's slide and a swipe's landing.
                settling = true
                let wait = max(Look.appearDuration, Look.spaceSlideDuration)
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
            settling = false
            settledOpen = open
        }
    }
}

/// The toasts of a one-page window, which has no sidebar for them to sit in. Bottom right:
/// the hovered link's address and Little Vane's downloads use the left corner.
struct OnePageToasts: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            ToastHost(ownOnly: true, alignment: .trailing)
                .frame(width: Look.sidebarWidth, alignment: .trailing)
                .padding(.trailing, 16 - Look.inset).padding(.bottom, 16)
        }
    }
}

/// The pills, drawn once in their owning window. The presentation follows the sidebar
/// or Library footer when visible, and the page corner when all chrome is hidden.
/// Dark whatever the appearance, like the command bar, with the space's colour washed over it.
struct ToastHost: View {
    var stickyOnly = false
    /// A Little Vane or a Peek: only its own page's news. News about the app itself is
    /// already on the browser window.
    var ownOnly = false
    /// Over the sidebar or Library a short pill centres under a full-width update card
    /// rather than hugging its left edge; at the page corner it keeps to the corner.
    var alignment: HorizontalAlignment = .leading
    @EnvironmentObject var store: TabStore
    @ObservedObject private var toasts = Toasts.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    var body: some View {
        // Grows upward from the footer: the thing that just happened is the pill nearest
        // it, and the sticky notice — when there is one — rises above. A ZStack put them in
        // depth, where the second one is simply invisible.
        VStack(alignment: alignment, spacing: Look.rowGap) {
            // Keep each of the two slots stable when its news changes. Rapid actions
            // rewrite the existing pill rather than accumulating departing toast views.
            ForEach(mine, id: \.sticky) { toast in
                if toast.updateReady {
                    UpdateReadyPill(toast: toast, tint: tint)
                } else if toast.updateComplete {
                    UpdateCompleteCard(toast: toast)
                } else {
                    ToastPill(toast: toast, tint: tint)
                }
            }
        }
        // Never wider than the rows above it. The pill takes this width and lays itself out
        // inside it; nothing here is a fixed height, so a two-line toast is taller and the
        // sidebar's overlay simply has more of it to draw.
        .padding(.horizontal, Look.inset)
        .animation(reduced ? nil : .spring(duration: UIAnimation.surfaces.duration(0.22), bounce: 0.08), value: mine.map(\.id))
        .vaneMotionPolicy()
        // Keep the shadow outside the stack's layout bounds. Clipping here cuts its
        // top and bottom flush with the pill, leaving a hard rectangular edge.
    }

    /// The toasts this window is the one to draw: its own, plus the ones about the app
    /// itself, which have no window of their own.
    private var mine: [Toasts.Toast] {
        toasts.showing.filter {
            (!stickyOnly || $0.sticky) && ($0.owner == nil ? !ownOnly : $0.owner == ObjectIdentifier(store))
        }
    }

    /// The space's colour, or the profile's outside any space.
    private var tint: Color {
        Color(hex: store.currentSpace?.colorHex ?? ProfileManager.shared.active.colorHex) ?? .clear
    }
}

/// The toast surface, sized to the space its host offers.
struct ToastPill: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let toast: Toasts.Toast
    let tint: Color
    @ObservedObject private var toasts = Toasts.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var hovered = false

    /// Short toasts hug their content. Longer messages give up width to the controls,
    /// keeping the action beside the message at every sidebar width.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Look.inset) {
                icon(toast)
                text(toast)
                controls(toast, fixed: true)
            }
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: Look.inset) {
                icon(toast)
                text(toast)
                controls(toast, fixed: false)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, Look.pillInset)
        // A verb or an × is a padded target with its ink inset in it: half an inset here
        // leaves that ink looking inset rather than crowded against the pill's edge. Text
        // alone ends the pill as far in as it starts.
        .padding(.trailing, toast.action != nil || toast.sticky ? Look.inset / 2 : Look.pillInset)
        .padding(.vertical, Look.inset / 2)
        .frame(minHeight: Look.toastHeight)
        // A corner, not a capsule: a capsule on a two-line pill is a lozenge. At one line
        // this radius *is* the capsule, so the short toast is unchanged.
        // Mac style: Liquid Glass and the system's ink, following Light and Dark Mode.
        .floatingSurface(Self.surface) {
            $0.floatingGround(Self.surface, fill: chromeTheme.barFill, tint: tint.opacity(Look.toastTint))
                .overlay {
                    Self.surface
                        .strokeBorder(Look.barStroke, lineWidth: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .onHover { hovered = $0; toasts.hover(toast, $0) }
        .onChange(of: toast.id) { _, _ in
            // A stable slot can stay under a stationary pointer through replacement.
            if hovered { toasts.hover(toast, true) }
        }
        .onDisappear { toasts.hover(toast, false) }
        // Reduced insertion must be an identity transition, including its hit testing.
        // The modifier still observes policy changes inside a transition already running.
        .transition(reduceMotion || batterySaver.isActive ? .identity :
            .modifier(active: Feel09ToastTransition(progress: 0, id: toast.id),
                      identity: Feel09ToastTransition(progress: 1, id: toast.id)))
        .vaneMotionPolicy()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityText)
    }

    /// The title — or what it stands for, when it leaves a name out — then the detail.
    private var accessibilityText: String {
        [toast.spoken ?? Toasts.spoken(toast.text), toast.detail].compactMap { $0 }.joined(separator: ". ")
    }

    /// Circular, not continuous: at exactly half a one-line pill's height, continuous
    /// corners leave a flat sliver at each end that draws as a short vertical line.
    private static let surface = RoundedRectangle(cornerRadius: Look.toastHeight / 2, style: .circular)

    private var ink: Color { Look.mac ? BarInk.text : Look.barSelectedText }
    /// A step down from `ink`, on Arc's always-dark pill as on Mac style's glass.
    private var dimInk: Color { Look.mac ? BarInk.trailing : Look.barText.opacity(0.75) }

    @ViewBuilder private func icon(_ toast: Toasts.Toast) -> some View {
        switch toast.icon ?? toast.kind.defaultIcon {
        case .symbol(let name)?:
            Image(systemName: name)
                .font(Look.rowGlyph)
                .foregroundStyle(toast.kind == .error ? Look.warning : toast.kind == .info ? dimInk : ink)
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                .accessibilityHidden(true)
        case .favicon(let image)?:
            SiteIcon(icon: image, size: Look.rowIcon)
                .accessibilityHidden(true)
        case .spinner?:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.8)
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                .barColorScheme()
                .accessibilityHidden(true)
        case nil:
            EmptyView()
        }
    }

    private func text(_ toast: Toasts.Toast) -> some View {
        // No `.font` modifier on the title — a font on the view replaces the one a bold run
        // carries, and the version would stop being the bold half of "Vane v0.2.0";
        // `styled` sets both weights itself. Titles truncate on one line; persistent
        // update notices can use two lines to keep their status readable, and a detail
        // takes two lines of its own below.
        VStack(alignment: .leading, spacing: 1) {
            Text(styled(toast.text, emphasis: toast.sticky, strong: toast.detail != nil))
                .lineLimit(toast.sticky ? 2 : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(ink)
            if let detail = toast.detail {
                Text(detail)
                    .font(Look.Typography.caption.font)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(dimInk)
            }
        }
    }

    @ViewBuilder private func controls(_ toast: Toasts.Toast, fixed: Bool) -> some View {
        if let action = toast.action {
            // Plain tinted text, no chip: the accent alone says it can be pressed.
            Button(action.title) { toasts.act(toast) }
                .buttonStyle(TactileButtonStyle(scales: false))
                // Keep the surface stable, but cancel a press begun on a different action.
                .id(Feel09ToastControlID(toast: toast.id, action: toast.actionGeneration))
                .font(Look.Typography.shortcut.font)
                .lineLimit(2)
                .fixedSize(horizontal: fixed, vertical: true)
                // Lifted toward white on Arc's always-dark pill, where the accent's own
                // shade reads dim; Mac style's glass follows the appearance, as the accent does.
                .foregroundStyle(Look.mac ? Color.accentColor : Color.accentColor.mix(with: .white, by: 0.35))
                .padding(.horizontal, Look.inset / 2)
                .frame(minHeight: Look.control)
                .contentShape(.rect)
        }
        // Only a sticky toast has an ×: it has no clock, so it needs a way out. An ordinary
        // one goes on its own, and the pointer resting on it already stops that clock.
        if toast.sticky {
            Button { toasts.dismiss(toast) } label: {
                Image(systemName: "xmark")
                    .font(Look.rowGlyph)
                    .frame(width: Look.rowTarget, height: Look.rowTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(TactileButtonStyle(scales: false))
            .id(toast.id)
            .foregroundStyle(BarInk.text)
            .help("Dismiss")
            .accessibilityLabel("Dismiss \(Toasts.spoken(toast.text))")
        }
    }

    /// A toast's text, ready to draw. `emphasis` parses the one piece of markup a toast is
    /// allowed — `**bold**`, the version number on the updater's pill. Off for every other
    /// toast, because a page title is not markup and "5 * 3 * 2" is not an italic.
    /// `strong` sets the whole title semibold, over a detail line.
    private func styled(_ text: String, emphasis: Bool, strong: Bool = false) -> AttributedString {
        var out = emphasis ? ((try? AttributedString(markdown: text)) ?? AttributedString(text))
                           : AttributedString(text)
        out.font = strong ? Look.Typography.secondary.font.weight(.semibold) : Look.Typography.secondary.font
        for run in out.runs where run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
            out[run.range].font = Look.Typography.secondary.font.bold()
        }
        return out
    }
}

/// Arc's "New Arc Version Available": a quiet pill that, once the pointer has rested on it,
/// grows upward into a dark card with the automatic-updates checkbox and the relaunch.
/// The offer, download and install happen in it too, so the update is one surface from
/// first notice to relaunch. No ×, as in Arc.
struct UpdateReadyPill: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let toast: Toasts.Toast
    let tint: Color
    @ObservedObject private var toasts = Toasts.shared
    // The same store `Prefs.checkForUpdates` reads; the main window sets no `defaultAppStorage`.
    @AppStorage("checkForUpdates", store: .vane) private var autoUpdate = true
    private var title: String { toast.title ?? "New Vane Version Available" }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var expanded: Bool
    @State private var dwell: Task<Void, Never>?
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private var radius: CGFloat { expanded ? Look.toastHeight / 2.4 : Look.toastHeight / 2 }
    /// Concentric with the card: its corner less the padding between them.
    private var buttonRadius: CGFloat { Look.toastHeight / 2.4 - Look.inset / 2 }

    package init(toast: Toasts.Toast, tint: Color, expanded: Bool = false) {
        self.toast = toast
        self.tint = tint
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Closed, the pill says where the update got to: "Downloading… 42%", "Update failed".
            Text(expanded ? title : toast.status.map(Toasts.spoken) ?? title)
                .font(Look.Typography.secondary.font)
                .lineLimit(1).truncationMode(.tail)
                .monospacedDigit()
                .foregroundStyle(Look.barSelectedText)
                .frame(maxWidth: .infinity, minHeight: Look.toastHeight)
                // The pointer opens the card by resting on it; this is everyone else's way in.
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityAction { toggle() }
            if expanded {
                // Inset by the border's width: run to the edge and the two 1pt strokes
                // overlap, leaving a brighter pixel at each end.
                Rectangle().fill(Look.barStroke).frame(height: 1).padding(.horizontal, 1)
                VStack(spacing: Look.inset / 2) {
                    Toggle("Automatic Updates", isOn: $autoUpdate)
                        .toggleStyle(.checkbox)
                        .font(Look.Typography.secondary.font)
                        .foregroundStyle(Look.barText)
                        .onChange(of: autoUpdate) { UpdaterHooks.reschedule() }
                    if let status = toast.status {
                        Text(Toasts.spoken(status))
                            .font(Look.Typography.secondary.font)
                            .foregroundStyle(Look.barText)
                            .monospacedDigit()
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: toast.action == nil ? Look.control : nil)
                    }
                    if toast.action != nil {
                    Button { toasts.act(toast) } label: {
                        Text(toast.action?.title ?? "Restart and Update")
                            .font(Look.Typography.secondary.font)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: Look.control)
                            .contentShape(.rect)
                    }
                    .buttonStyle(TactileButtonStyle(scales: false))
                    .foregroundStyle(Look.barSelectedText)
                    .background(chromeTheme.barSelected, in: .rect(cornerRadius: buttonRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: buttonRadius)
                            .strokeBorder(Look.barStroke, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    }
                }
                .padding(Look.inset / 2)
                .transition(.opacity)
            }
        }
        .background(expanded ? AnyShapeStyle(Color.black) : AnyShapeStyle(chromeTheme.barFill),
                    in: .rect(cornerRadius: radius))
        .background(tint.opacity(expanded ? 0 : Look.toastTint), in: .rect(cornerRadius: radius))
        .background(Look.barMaterial, in: .rect(cornerRadius: radius))
        .overlay {
            RoundedRectangle(cornerRadius: radius)
                .strokeBorder(Look.barStroke, lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .clipShape(.rect(cornerRadius: radius))
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .contentShape(.rect(cornerRadius: radius))
        // Arc waits for the pointer to settle before opening, so passing over it on the
        // way to the footer does not throw a card up. Once open it stays up for a minute after
        // the pointer leaves: the next press is most likely Update.
        .onHover { inside in
            dwell?.cancel()
            guard inside else {
                guard expanded else { return }
                dwell = Task {
                    try? await Task.sleep(for: .seconds(60))
                    if !Task.isCancelled { setExpanded(false) }
                }
                return
            }
            dwell = Task {
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { setExpanded(true) }
            }
        }
        .onTapGesture { dwell?.cancel(); setExpanded(true) }
        .onDisappear { dwell?.cancel() }
        .transition(reduced ? .identity : .opacity.combined(with: .offset(y: 4)))
        .vaneMotionPolicy()
        .accessibilityElement(children: .contain)
        .accessibilityLabel([title, toast.status.map(Toasts.spoken)].compactMap { $0 }.joined(separator: ", "))
        // Downloading and installing have nothing to press; offering a verb there would
        // only dismiss the card.
        .accessibilityActions {
            if let action = toast.action {
                Button(action.title) { toasts.act(toast) }
            }
        }
    }

    private func toggle() {
        dwell?.cancel()
        setExpanded(!expanded)
    }

    private func setExpanded(_ value: Bool) {
        guard value != expanded else { return }
        withAnimation(reduced ? nil : .spring(duration: UIAnimation.surfaces.duration(0.24), bounce: 0.1)) {
            expanded = value
        }
    }
}

/// Arc's "Update Complete": on the first launch after an update the card rises out of the
/// footer already open, and its one verb shimmers a few times so the eye finds it. Sticky:
/// no clock, and other toasts go below it rather than replacing it; it stays until its × or verb.
struct UpdateCompleteCard: View {
    let toast: Toasts.Toast
    @ObservedObject private var toasts = Toasts.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var sweep: CGFloat = -1
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private let radius = Look.toastHeight / 2.4

    var body: some View {
        VStack(spacing: 0) {
            Text("Update Complete")
                .font(Look.Typography.secondary.font)
                .foregroundStyle(Look.barSelectedText)
                .frame(maxWidth: .infinity, minHeight: Look.toastHeight)
                .overlay(alignment: .trailing) {
                    Button { toasts.dismiss(toast) } label: {
                        Image(systemName: "xmark")
                            .font(Look.rowGlyph)
                            .frame(width: Look.rowTarget, height: Look.rowTarget)
                            .contentShape(.rect)
                    }
                    .buttonStyle(TactileButtonStyle(scales: false))
                    .foregroundStyle(Look.barText)
                    .padding(.trailing, Look.inset / 2)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss \(Toasts.spoken(toast.text))")
                }
            Rectangle().fill(Look.barStroke).frame(height: 1).padding(.horizontal, 1)
            Button { toasts.act(toast) } label: {
                Label(toast.action?.title ?? "See What’s New", systemImage: "heart.circle.fill")
                    .font(Look.Typography.secondary.font)
                    .foregroundStyle(Look.barText)
                    .overlay { shimmer }
                    .frame(maxWidth: .infinity, minHeight: Look.control, alignment: .leading)
                    .padding(.horizontal, Look.inset / 2)
                    .contentShape(.rect)
            }
            .buttonStyle(TactileButtonStyle(scales: false))
            .padding(Look.inset / 2)
        }
        .background(Color.black, in: .rect(cornerRadius: radius))
        .overlay {
            RoundedRectangle(cornerRadius: radius)
                .strokeBorder(Look.barStroke, lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .onHover { toasts.hover(toast, $0) }
        .onDisappear { toasts.hover(toast, false) }
        .transition(reduced ? .identity : .move(edge: .bottom).combined(with: .opacity))
        .task {
            guard !reduced else { return }
            // Let the card land before the verb catches the light.
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation(.easeInOut(duration: 0.9).repeatCount(2, autoreverses: false)) { sweep = 2 }
        }
        .vaneMotionPolicy()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Toasts.spoken(toast.text))
    }

    /// A band of white swept across the verb, masked to its glyphs.
    private var shimmer: some View {
        GeometryReader { proxy in
            LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: proxy.size.width * 0.5)
                .offset(x: sweep * proxy.size.width)
        }
        .mask {
            Label(toast.action?.title ?? "See What’s New", systemImage: "heart.circle.fill")
                .font(Look.Typography.secondary.font)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Arc's welcome back after an update: as the window comes up, a pale sheen runs down
/// the page card once, top to bottom, and is gone.
@MainActor package final class UpdateSheenTrigger: ObservableObject {
    package static let shared = UpdateSheenTrigger()
    @Published private(set) var run: UUID?
    private var playedAt: ContinuousClock.Instant?
    package func play() { run = UUID(); playedAt = .now }
    /// A page card that comes up shortly after `play` still gets it: restoring a real
    /// profile can take longer than the announcement's one-second wait, and `onChange`
    /// alone missed every card that was not on screen yet. A window opened later in the
    /// session must not replay it.
    /// ponytail: fixed grace window; a card re-created inside it plays again.
    var isFresh: Bool { playedAt.map { .now - $0 < .seconds(8) } ?? false }
}

struct UpdateSheen: View {
    @ObservedObject private var trigger = UpdateSheenTrigger.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    /// Where the band's top edge is, in card heights: parked above the card at rest.
    private static let parked: CGFloat = -0.6
    @State private var position = UpdateSheen.parked

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(colors: [.white.opacity(0), .white.opacity(0.35), .white.opacity(0)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: proxy.size.height * -UpdateSheen.parked)
                .offset(y: position * proxy.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { if trigger.isFresh { sweep() } }
        .onChange(of: trigger.run) { sweep() }
    }

    private func sweep() {
        guard !(reduceMotion || batterySaver.isActive) else { return }
        withAnimation(.easeInOut(duration: 0.7)) { position = 1 } completion: {
            Motion.instant { position = UpdateSheen.parked }
        }
    }
}

private struct Feel09ToastControlID: Hashable {
    let toast: UUID
    let action: UUID
}

/// The policy lives inside the running transition. Replacing `.transition` or removing
/// its animation only changes the next transition; it cannot finish one already in flight.
private struct Feel09ToastTransition: ViewModifier, Animatable {
    nonisolated var progress: Double
    let id: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @ObservedObject private var toasts = Toasts.shared
    @State private var policyStopped = false
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        // Once interrupted, stay at the semantic end state even if policy is restored
        // before the spring ends. A departing toast's end state is invisible.
        let present = toasts.showing.contains { $0.id == id }
        let visible = reduced || policyStopped ? (present ? 1.0 : 0.0) : progress
        content.opacity(visible).offset(y: (1 - visible) * 4)
            .onChange(of: reduced, initial: true) { _, reduced in
                if reduced { Motion.instant { policyStopped = true } }
            }
    }
}

// MARK: - check

// MARK: - ⌘W

extension TabStore {
    /// ⌘W with its toast: "Tab archived" beside the page's icon, and Undo brings the page back out of the
    /// archive. A favourite or a pinned tab is only parked by ⌘W — nothing has left the
    /// sidebar, so there is nothing to say and nothing to undo.
    /// Undo puts it back in the slot it left, folder included, with its back/forward list.
    /// ponytail: a Today folder goes with its last tab, and that one comes back at the end.
    func archiveWithToast() {
        guard let tab = active else { return }
        leaving(closingDrops(tab) ? [tab] : []) { [weak self] in self?.archiveWithToastNow(tab) }
    }

    private func archiveWithToastNow(_ tab: Tab) {
        let title = TidyTitles.title(for: tab), url = tab.currentURL, leaving = tab.kind == .today
        // Taken now: the tab, and its icon with it, is gone once archived.
        let icon = tab.favicon.map(Toasts.Icon.favicon) ?? .symbol("archivebox")
        let before = ClosedTabs.stack.last?.id
        let spot = todayShape.spot(of: tab.id.uuidString), space = currentSpaceID
        archiveNow(tab.id)
        guard leaving else { return }
        // The close behind the archive also left a ⇧⌘T entry. Undo brings the page back,
        // so that entry goes too, or ⇧⌘T would open the same page a second time.
        let reopenEntry = ClosedTabs.stack.last.flatMap { $0.id != before ? $0.id : nil }
        // Only what `archiveNow` actually wrote down can be brought back from the archive.
        let restorable = !isPrivate && TabAddress.restorable(url)
        var undo: (title: String, run: @MainActor () -> Void)?
        if restorable {
            undo = ("Undo", { [weak self] in
                guard let self, let url else { return }
                // Gone from the stack: ⇧⌘T already brought this page back, and Undo would
                // open it a second time.
                let closed = reopenEntry.flatMap { ClosedTabs.take($0) }
                if reopenEntry != nil, closed == nil { return }
                let reopened: Tab?
                if let entry = Archive.shared(for: profileID).entries
                    .first(where: { $0.url == url.absoluteString }) {
                    reopened = unarchive(entry, closed: closed)
                } else {
                    reopened = reopen(url, closed: closed)
                }
                guard let restored = reopened, let spot, currentSpaceID == space,
                      tabs.contains(where: { $0 === restored }),
                      spot.parent.map({ !self.isFolderLocked($0) }) ?? true else { return }
                Motion.list {
                    self.todayShape.put(restored.id.uuidString, at: spot)
                    self.applyOrder(.today)
                }
                savePins()
            })
        }
        // A private tab, or one with no page to bring back, is closed and not archived.
        Toasts.show(restorable ? "Tab archived" : "Tab closed", icon: icon,
                    spoken: "\(restorable ? "Archived" : "Closed") \(title)", action: undo, in: self)
    }
}
