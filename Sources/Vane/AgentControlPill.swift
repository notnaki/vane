import SwiftUI
import WebKit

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
    /// The tab the agent's last request drove. Native UI that would strand the agent (a
    /// file chooser) is held for it only in this tab and only during the hold.
    private var tab: UUID?
    /// Requests still running: a long `wait` outlasts the hold.
    package var requests = 0

    /// Assigns only what changes: every request lands here, and each assignment of a
    /// `@Published` value redraws every window's pill.
    package func touch(acting: Bool, in store: TabStore?, tab: UUID? = nil) {
        let acting = acting || (active && self.acting), owner = store.map(ObjectIdentifier.init)
        if self.acting != acting { self.acting = acting }
        if self.owner != owner { self.owner = owner }
        if !active { active = true }
        if stopped { stopped = false }
        if let tab { self.tab = tab }
        clear(after: Self.hold)
    }

    /// Stop: the pill says so where it was showing (else in `store`'s window), then fades.
    package func end(stopped store: TabStore?) {
        if !active, let store { owner = ObjectIdentifier(store) }
        if active { active = false }
        if acting { acting = false }
        stopped = true
        releaseChoosers()
        clear(after: Self.stoppedHold)
    }

    private func clear(after delay: Duration) {
        clear?.cancel()
        clear = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            if active { active = false }
            if acting { acting = false }
            if stopped { stopped = false }
            if requests == 0 { releaseChoosers() }
        }
    }

    // MARK: Native UI while an agent acts

    /// Whether native UI for `tabID` should not open now: an agent is driving that tab.
    package func drives(_ tabID: UUID) -> Bool { (active || requests > 0) && tab == tabID }

    /// A page's file chooser, held instead of an open panel while an agent drives its tab.
    /// `answer` resolves WebKit's request (nil cancels); `present` shows the ordinary panel.
    package struct HeldChooser {
        package let multiple: Bool
        package let directories: Bool
        package let answer: @MainActor ([URL]?) -> Void
        let present: @MainActor () -> Void
    }
    package private(set) var choosers: [UUID: HeldChooser] = [:]

    /// True when the chooser is held for the agent; false means show it as always.
    func hold(_ parameters: WKOpenPanelParameters, tabID: UUID, answer: @escaping @MainActor ([URL]?) -> Void,
              present: @escaping @MainActor () -> Void) -> Bool {
        guard drives(tabID) else { return false }
        if choosers[tabID] != nil { answer(nil); return true }
        choosers[tabID] = HeldChooser(multiple: parameters.allowsMultipleSelection,
                                      directories: parameters.allowsDirectories, answer: answer, present: present)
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

    /// Once the agent is done (or stopped), a chooser it never answered becomes the panel a
    /// person sees, so a chooser the user opened during the hold is never lost.
    private func releaseChoosers() {
        let held = choosers
        choosers = [:]
        held.values.forEach { $0.present() }
    }

    /// One-line notes for the agent's next action output, such as a picker that was refused.
    private var notes: [UUID: [String]] = [:]
    package func note(_ tabID: UUID, _ text: String) { notes[tabID, default: []].append(text) }
    package func takeNotes(_ tabID: UUID) -> [String] { notes.removeValue(forKey: tabID) ?? [] }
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
