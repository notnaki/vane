import SwiftUI
import WebKit

/// How an agent is using a tab, for its sidebar row (`Tab.agentUse`).
package enum AgentUse { case reading, acting }

/// What an agent driving Vane through the `vane` CLI (VaneControl) is doing right now.
/// Each request touches it; it clears `hold` after the agent's last one. Stop turns it into
/// "Agent control stopped" for `stoppedHold`, in the same place, before it goes.
/// The hold spans an agent's thinking between commands, so the pill stays put while a task
/// runs instead of blinking in and out with every command.
@MainActor package final class AgentControlActivity: ObservableObject {
    package static let shared = AgentControlActivity()
    static let hold: Duration = .seconds(20)
    static let stoppedHold: Duration = .seconds(2.5)

    @Published private(set) var active = false
    /// Acting outranks reading for the rest of the hold: a snapshot after a click doesn't
    /// soften the pill back to "reading".
    @Published private(set) var acting = false
    @Published private(set) var owner: ObjectIdentifier?
    @Published private(set) var stopped = false
    /// Set by VaneControl: closes every connection and turns agent control off.
    package var stop: @MainActor () -> Void = {}
    private var clear: Task<Void, Never>?
    /// Requests still running: a long `wait` outlasts the hold.
    package var requests = 0

    /// Assigns only what changes: every request lands here, and each assignment of a
    /// `@Published` value redraws every window's pill.
    package func touch(acting: Bool, in store: TabStore?) {
        let acting = acting || (active && self.acting), owner = store.map(ObjectIdentifier.init)
        if self.acting != acting { self.acting = acting }
        if self.owner != owner { self.owner = owner }
        if !active { active = true }
        if stopped { stopped = false }
        clear(after: Self.hold)
    }

    /// Stop: the pill says so where it was showing (else in `store`'s window), then fades.
    package func end(stopped store: TabStore?) {
        if !active, let store { owner = ObjectIdentifier(store) }
        if active { active = false }
        if acting { acting = false }
        stopped = true
        actingRequests = [:]
        settleUntil = [:]
        notes = [:]
        epoch += 1
        unmarkTabs()
        releaseChoosers()
        clear(after: Self.stoppedHold)
    }

    private func clear(after delay: Duration) {
        clear?.cancel()
        clear = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            // A long `wait --fn` or upload copy is still the agent acting: keep the pill up.
            if requests > 0, !stopped { clear(after: Self.hold); return }
            if active { active = false }
            if acting { acting = false }
            if stopped { stopped = false }
            unmarkTabs()
            if requests == 0 { releaseChoosers() }
        }
    }

    // MARK: Native UI while an agent acts

    /// How long after an acting request ends its tab still counts as driven: a click's
    /// chooser can open a moment after the click returns.
    package static let settle: TimeInterval = 2
    /// Acting requests running per tab, and when each tab's settle window ends.
    private var actingRequests: [UUID: Int] = [:]
    private var settleUntil: [UUID: Date] = [:]
    /// Bumped by Stop, so a request that ends after it counts for nothing.
    private var epoch = 0

    /// One acting request on a tab, from `beginActing` to `endActing`.
    package struct Acting { let tab: UUID; let epoch: Int }

    package func beginActing(_ tab: UUID) -> Acting {
        actingRequests[tab, default: 0] += 1
        return Acting(tab: tab, epoch: epoch)
    }

    package func endActing(_ acting: Acting, now: Date = .now) {
        guard acting.epoch == epoch, let count = actingRequests[acting.tab] else { return }
        actingRequests[acting.tab] = count > 1 ? count - 1 : nil
        settleUntil = settleUntil.filter { $0.value > now }
        if count == 1 {
            settleUntil[acting.tab] = now + Self.settle
            if let tab = marked[acting.tab]?.tab, tab.agentUse == .acting { tab.agentUse = .reading }
        }
    }

    // MARK: Tabs in use

    private struct WeakTab { weak var tab: Tab? }
    /// Tabs the agent used during this hold: their rows show `AgentTabGlyph` until it ends.
    private var marked: [UUID: WeakTab] = [:]

    /// A request on `tab` is starting. Acting outranks reading until that action ends; only
    /// a change is assigned, so only that row redraws.
    package func mark(_ tab: Tab, acting: Bool) {
        let use: AgentUse = acting || tab.agentUse == .acting ? .acting : .reading
        if tab.agentUse != use { tab.agentUse = use }
        marked[tab.id] = WeakTab(tab: tab)
    }

    private func unmarkTabs() {
        marked.values.forEach { $0.tab?.agentUse = nil }
        marked = [:]
    }

    /// Whether native UI for `tabID` should not open now: an agent's acting request on that
    /// tab is running or just ended. A chooser or picker the user opens at any other time,
    /// even while the agent works in another tab or reads this one, is theirs as always.
    package func drives(_ tabID: UUID, now: Date = .now) -> Bool {
        !stopped && (actingRequests[tabID, default: 0] > 0 || settleUntil[tabID].map { now < $0 } == true)
    }

    /// A page's file chooser, held instead of an open panel while an agent drives its tab.
    /// `answer` resolves WebKit's request (nil cancels), exactly once: whoever takes it out
    /// of `choosers` calls it.
    package struct HeldChooser {
        package let multiple: Bool
        package let answer: @MainActor ([URL]?) -> Void
    }
    package private(set) var choosers: [UUID: HeldChooser] = [:]

    /// True when the chooser is held for the agent; false means show it as always.
    func hold(_ parameters: WKOpenPanelParameters, tabID: UUID, answer: @escaping @MainActor ([URL]?) -> Void) -> Bool {
        guard drives(tabID) else { return false }
        if choosers[tabID] != nil { answer(nil); return true }
        choosers[tabID] = HeldChooser(multiple: parameters.allowsMultipleSelection, answer: answer)
        return true
    }

    /// Answers the held chooser (nil cancels it). False when none is held for the tab.
    package func answerChooser(_ tabID: UUID, with urls: [URL]?) -> Bool {
        guard let held = choosers.removeValue(forKey: tabID) else { return false }
        held.answer(urls)
        return true
    }

    /// Navigation or teardown ends the page's request.
    func dropChooser(_ tabID: UUID) { _ = answerChooser(tabID, with: nil) }

    /// Once the agent has gone quiet (or is stopped), a chooser it never answered is
    /// cancelled. Only the agent's own actions open one, so no panel pops up later.
    private func releaseChoosers() {
        let held = choosers
        choosers = [:]
        held.values.forEach { $0.answer(nil) }
    }

    /// One-line notes for the agent's next action output, such as a picker that was refused.
    private var notes: [UUID: [String]] = [:]
    package func note(_ tabID: UUID, _ text: String) { notes[tabID, default: []].append(text) }
    package func takeNotes(_ tabID: UUID) -> [String] { notes.removeValue(forKey: tabID) ?? [] }
}

/// A sidebar row's sign that an agent is using its tab: the pill's glyph, pulsing while an
/// action runs there. Beside the extension debugger's glyph, which says the same for an extension.
struct AgentTabGlyph: View {
    let use: AgentUse?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        let still = reduceMotion || batterySaver.isActive
        ZStack {
            if let use {
                Image(systemName: "cursorarrow.motionlines")
                    .font(Look.rowGlyph)
                    .symbolEffect(.pulse, isActive: use == .acting && !still)
                    .frame(width: Look.rowTarget, height: Look.rowTarget)
                    .vaneTooltip("An agent is using this tab")
                    .accessibilityLabel("Agent is using this tab")
                    .transition(.opacity)
            }
        }
        .animation(still ? nil : Look.appear, value: use == nil)
    }
}

/// "Agent is controlling Vane · Stop", centred at the top of the page in the window the
/// agent is driving, and "Agent control stopped" there for a moment after Stop. The
/// toast's surface, so it reads as Vane's own chrome.
struct AgentControlPill: View {
    /// The window's store, by identity: the pill needs nothing else of it.
    let owner: ObjectIdentifier
    @ObservedObject private var activity = AgentControlActivity.shared
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    private static let surface = RoundedRectangle(cornerRadius: Look.toastHeight / 2, style: .circular)
    private var ink: Color { Look.mac ? BarInk.text : Look.barSelectedText }
    private var shown: Bool {
        (activity.active || activity.stopped) && (activity.owner == nil || activity.owner == owner)
    }
    private var label: String {
        activity.stopped ? "Agent control stopped" : activity.acting ? "Agent is controlling Vane" : "Agent is reading Vane"
    }

    var body: some View {
        ZStack {
            if shown { pill.transition(.opacity.combined(with: .offset(y: -6))) }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : .easeOut(duration: 0.2), value: shown)
        .animation(reduceMotion || batterySaver.isActive ? nil : .easeOut(duration: 0.2), value: activity.stopped)
    }

    private var pill: some View {
        HStack(spacing: Look.inset) {
            Image(systemName: activity.stopped ? "hand.raised" : "cursorarrow.motionlines")
                .font(Look.rowGlyph)
                .foregroundStyle(ink)
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                .symbolEffect(.pulse, isActive: activity.acting && !reduceMotion && !batterySaver.isActive)
                .accessibilityHidden(true)
            Text(label)
                .lineLimit(1)
                .foregroundStyle(ink)
            if !activity.stopped {
                Button("Stop") { activity.stop() }
                    .buttonStyle(TactileButtonStyle(scales: false))
                    .font(Look.Typography.shortcut.font)
                    .foregroundStyle(Look.mac ? Color.accentColor : Color.accentColor.mix(with: .white, by: 0.35))
                    .padding(.horizontal, Look.inset / 2)
                    .frame(minHeight: Look.control)
                    .contentShape(.rect)
            }
        }
        .fixedSize()
        .padding(.leading, Look.pillInset)
        .padding(.trailing, activity.stopped ? Look.pillInset : Look.inset / 2)
        .padding(.vertical, Look.inset / 2)
        .frame(minHeight: Look.toastHeight)
        .floatingSurface(Self.surface) {
            $0.background(chromeTheme.barFill, in: Self.surface)
                .background(Look.barMaterial, in: Self.surface)
                .overlay {
                    Self.surface.strokeBorder(Look.barStroke, lineWidth: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}
