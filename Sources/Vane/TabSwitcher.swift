import AppKit
import SwiftUI

/// Arc's Recent Tab Switcher. ⌃⇥ lays the window's five most recently used tabs out in a
/// row over the page, the showing tab first and the one before it highlighted. Every ⇥ while
/// ⌃ is still down moves the highlight along, ⇧⇥ moves it back, ⌃W closes it, letting go of
/// ⌃ switches to it and Escape leaves everything as it was. A quick tap — down and up before
/// the row has had time to draw — is the classic "back to the tab I was just on".
///
/// The state is a plain value; `TabSwitching`
/// holds one while ⌃ is down and does the AppKit part.
package struct TabSwitcher: Equatable {
    /// Most recently used first: `ids[0]` is the tab that was showing when ⌃⇥ was pressed.
    private(set) var ids: [UUID]
    /// The highlighted slot.
    private(set) var index: Int

    /// The first press: ⌃⇥ (`delta` +1) lands on the previous tab, ⌃⇧⇥ (−1) on the oldest,
    /// and with no tab showing either lands on the most recent. nil when there is nothing to
    /// move to — a lone tab is not a choice in either direction, unless nothing is showing
    /// and it is the one thing there is to show.
    init?(recent ids: [UUID], current: UUID?, delta: Int) {
        guard !ids.isEmpty, ids.count > 1 || current == nil else { return nil }
        self.ids = ids
        index = current == nil ? 0 : (delta > 0 ? 1 : ids.count - 1)
    }

    var highlighted: UUID { ids[index] }

    /// Wraps at both ends, the way ⌃⇥ in Arc comes back round to the current tab.
    mutating func advance(by delta: Int) { index = (index + delta % ids.count + ids.count) % ids.count }

    /// The highlighted tab is going (⌃W). The highlight keeps its slot, so the next card
    /// slides under it; off the end it steps back one. False when the row is now empty.
    /// `id` may no longer be the highlighted one: its page was asked first.
    mutating func remove(_ id: UUID) -> Bool {
        guard let at = ids.firstIndex(of: id) else { return true }
        ids.remove(at: at)
        guard !ids.isEmpty else { return false }
        if at < index { index -= 1 }
        index = min(index, ids.count - 1)
        return true
    }

    /// The window's tabs in MRU order: the showing tab first, then by `lastActive`, newest
    /// first, capped. The showing tab is placed by hand rather than sorted into place because
    /// selecting a tab stamps both it *and* the one it replaced `.now`, and the replaced one is
    /// stamped a hair later — by the clock alone the previous tab would come first.
    package nonisolated static func recent(_ tabs: [(id: UUID, lastActive: Date)], current: UUID?,
                                   limit: Int = 5) -> [UUID] {
        guard limit > 0 else { return [] }
        let first = [current].compactMap { $0 }
        let count = limit - first.count
        guard count > 0 else { return first }
        // The switcher wants five cards, not a sorted copy of the entire strip.
        // Keep ties in source order, matching the full stable sort used by search.
        let candidates = tabs.filter { $0.id != current }
        if count >= candidates.count {
            return first + candidates.enumerated().sorted {
                $0.element.lastActive == $1.element.lastActive ? $0.offset < $1.offset
                    : $0.element.lastActive > $1.element.lastActive
            }.map { $0.element.id }
        }
        var best: [(id: UUID, lastActive: Date)] = []
        for tab in candidates {
            let slot = best.firstIndex { $0.lastActive < tab.lastActive } ?? best.count
            guard slot < count else { continue }
            best.insert(tab, at: slot)
            if best.count > count { best.removeLast() }
        }
        return first + best.map(\.id)
    }
}

/// One session at a time, app-wide — there is one ⌃ key. Holds the value above from the
/// first ⌃⇥ until ⌃ comes up, and owns the two event monitors that make that work: a
/// `.flagsChanged` one to see ⌃ let go, and a `.keyDown` one for Escape and ⌃W. ⌃⇥ itself
/// keeps arriving through the ordinary keybinding route (`Menu.swift` → `step`).
@MainActor package final class TabSwitching: ObservableObject {
    package static let shared = TabSwitching()

    @Published private(set) var state: TabSwitcher?
    /// The row is drawn only once ⌃ has been held past `Look.switcherDelay`. A tap that is
    /// over before then still switches — that *is* the two-tab toggle — but nothing flashes.
    @Published private(set) var shown = false
    /// The window the session belongs to; its `WebCard` is the one that draws the row.
    private(set) weak var store: TabStore?
    private var monitors: [Any] = []
    private var resign: NSObjectProtocol?
    private var reveal: Task<Void, Never>?
    /// What is held down while the row is up: ⌃, or whatever the command is bound to.
    private var held: NSEvent.ModifierFlags = .control

    /// ⌃⇥ (+1) and ⌃⇧⇥ (−1): open on the first press, move on every one after.
    package func step(_ delta: Int) {
        if state != nil { state?.advance(by: delta); announce(); return }
        // The switcher walks a window's strip, and a Little Arc has one page and no strip.
        guard let s = Windows.commandTarget else { return }
        let ids = TabSwitcher.recent(s.accessibleTabs.map { ($0.id, $0.lastActive) }, current: s.current)
        guard let fresh = TabSwitcher(recent: ids, current: s.current, delta: delta) else { return }
        store = s
        state = fresh
        // ⇧ only says which way. Picked in the menu, or bound to a key alone, there is
        // nothing to let go of: go to the tab at once.
        held = Keybindings.binding(for: delta > 0 ? .tabSwitcher : .tabSwitcherBackwards)
            .menuModifierMask.subtracting(.shift)
        guard !held.isEmpty, NSEvent.modifierFlags.isSuperset(of: held) else { return commit() }
        reveal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Look.switcherDelay))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.reduced ? nil : Look.appear) { self?.shown = true }
            self?.announce()
        }
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                if let self, !event.modifierFlags.isSuperset(of: held) { commit() }
                return event
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, state != nil else { return event }
                // ⌃ was let go where no flagsChanged reached us (over another app's window,
                // say): the session is stale, so settle it and let the key through.
                guard NSEvent.modifierFlags.isSuperset(of: held), store != nil else {
                    commit()
                    return event
                }
                if event.charactersIgnoringModifiers == "\u{1b}" { cancel(); return nil }   // Escape
                if event.chordCharacters?.lowercased() == "w" { closeHighlighted(); return nil }
                return event
            },
        ].compactMap { $0 }
        // ⌘⇥ away while ⌃ is still down: the release happens in another app and this
        // process never hears it, so leaving is the release.
        resign = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.cancel() } }
    }

    /// ⌃ came up: go to the highlighted tab.
    func commit() {
        if let id = state?.highlighted, let store, store.accessibleTabs.contains(where: { $0.id == id }) {
            let previousPage = store.activePageResponder
            store.current = id
            store.focusPage(from: previousPage)
        }
        end()
    }

    func cancel() { end() }

    /// ⌃W with the row up: Arc's way of clearing out the tabs you were just in without
    /// leaving the switcher. Same rule as ⌘W, because it is the same call — a Today tab is
    /// archived and its card goes; a favourite keeps its tile; and a pinned tab takes the
    /// first of `TabRowGlyph`'s two steps, so ⌃W unloads its page and a second ⌃W on the same
    /// card takes the pin off, with an Undo. Either way the card stays where it is: the tab
    /// is still there to switch to.
    func closeHighlighted() {
        guard let id = state?.highlighted, let store,
              let tab = store.accessibleTabs.first(where: { $0.id == id }) else { return }
        let today = tab.kind == .today
        store.leaving(store.closingDrops(tab) ? [tab] : []) { [weak self] in
            store.archiveNow(id)
            guard let self, today, self.store === store else { return }
            guard state?.remove(id) == true else { return end() }
            announce()
        }
    }

    /// The VoiceOver cursor stays in the page, so the highlight has to be said.
    private func announce() {
        guard let state, let tab = store?.accessibleTabs.first(where: { $0.id == state.highlighted }) else { return }
        axAnnounce("\(TidyTitles.title(for: tab)), \(state.index + 1) of \(state.ids.count)")
    }

    private func end() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if let resign { NotificationCenter.default.removeObserver(resign) }
        resign = nil
        reveal?.cancel()
        withAnimation(Motion.reduced ? nil : Look.appear) {
            state = nil
            shown = false
        }
        store = nil
    }
}

// MARK: - The row

/// The cards over the page. Sits in `WebCard`'s overlay, so it is centred on the page and
/// not on the window; drawn only for the window the session was started in.
struct TabSwitcherOverlay: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject var store: TabStore
    @ObservedObject private var switching = TabSwitching.shared

    var body: some View {
        if switching.shown, switching.store === store, let state = switching.state {
            HStack(spacing: Look.inset) {
                ForEach(state.ids, id: \.self) { id in
                    if let tab = store.accessibleTabs.first(where: { $0.id == id }) {
                        SwitcherCard(tab: tab, highlighted: id == state.highlighted)
                    }
                }
            }
            .padding(Look.inset)
            .floatingSurface(.rect(cornerRadius: Look.barRadius)) {
                $0.floatingGround(.rect(cornerRadius: Look.barRadius), fill: chromeTheme.barFill)
                    .hairline(radius: Look.barRadius, Look.barStroke)
            }
            .shadow(color: BarInk.shadow, radius: Look.barShadowRadius, y: Look.barShadowY)
            .transition(.opacity.combined(with: .scale(scale: Look.appearScale)))
            .vaneMotionPolicy()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Recent tabs")
            .accessibilityHint("Keep holding Control and press Tab to move. Release Control to switch.")
        }
    }
}

private struct SwitcherCard: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var tab: Tab
    let highlighted: Bool
    @ScreenPref(SidebarToolPreferences.glassKey) private var glass: Bool? = nil
    /// A solid grey can match what shows through the glass; a lighter step never does.
    private var highlight: Color {
        glass == true && !Look.mac ? .white.opacity(0.18) : chromeTheme.floating.barHighlight
    }

    var body: some View {
        VStack(spacing: Look.inset) {
            SiteIcon(icon: tab.favicon, size: Look.switcherIcon)
            Text(TidyTitles.title(for: tab))
                .font(Look.small)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(highlighted ? BarInk.selectedText : BarInk.text)
        }
        .padding(.horizontal, Look.inset)
        .frame(width: Look.switcherCard, height: Look.switcherCardHeight)
        .background(highlighted ? highlight : .clear, in: .rect(cornerRadius: Look.pillRadius))
        .animation(Motion.reduced ? nil : Look.quick, value: highlighted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TidyTitles.title(for: tab))
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}

// MARK: - check
