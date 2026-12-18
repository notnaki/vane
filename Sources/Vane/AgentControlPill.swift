import SwiftUI

/// What an agent driving Vane through the `vane` CLI (VaneControl) is doing right now.
/// Each request touches it; it clears `hold` after the agent's last one, or at once on Stop.
/// The hold spans an agent's thinking between commands, so the pill stays put while a task
/// runs instead of blinking in and out with every command.
@MainActor package final class AgentControlActivity: ObservableObject {
    package static let shared = AgentControlActivity()
    package static let hold: Duration = .seconds(20)

    @Published private(set) var active = false
    /// Acting outranks reading for the rest of the hold: a snapshot after a click doesn't
    /// soften the pill back to "reading".
    @Published private(set) var acting = false
    @Published private(set) var owner: ObjectIdentifier?
    /// Set by VaneControl: closes every connection and turns agent control off.
    package var stop: @MainActor () -> Void = {}
    private var clear: Task<Void, Never>?

    package func touch(acting: Bool, in store: TabStore?) {
        self.acting = acting || (active && self.acting)
        owner = store.map(ObjectIdentifier.init)
        active = true
        clear?.cancel()
        clear = Task { [weak self] in
            try? await Task.sleep(for: Self.hold)
            guard !Task.isCancelled else { return }
            self?.end()
        }
    }

    package func end() {
        clear?.cancel()
        active = false
        acting = false
    }
}

/// "Agent is controlling Vane · Stop", centred at the top of the page in the window the
/// agent is driving. The toast's surface, so it reads as Vane's own chrome.
struct AgentControlPill: View {
    @ObservedObject var store: TabStore
    @ObservedObject private var activity = AgentControlActivity.shared
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    private static let surface = RoundedRectangle(cornerRadius: Look.toastHeight / 2, style: .circular)
    private var ink: Color { Look.mac ? BarInk.text : Look.barSelectedText }
    private var shown: Bool { activity.active && (activity.owner == nil || activity.owner == ObjectIdentifier(store)) }

    var body: some View {
        ZStack {
            if shown { pill.transition(.opacity.combined(with: .offset(y: -6))) }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : .easeOut(duration: 0.2), value: shown)
    }

    private var pill: some View {
        HStack(spacing: Look.inset) {
            Image(systemName: "cursorarrow.motionlines")
                .font(Look.rowGlyph)
                .foregroundStyle(ink)
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                .symbolEffect(.pulse, isActive: activity.acting && !reduceMotion && !batterySaver.isActive)
                .accessibilityHidden(true)
            Text(activity.acting ? "Agent is controlling Vane" : "Agent is reading Vane")
                .lineLimit(1)
                .foregroundStyle(ink)
            Button("Stop") { activity.stop() }
                .buttonStyle(TactileButtonStyle(scales: false))
                .font(Look.Typography.shortcut.font)
                .foregroundStyle(Look.mac ? Color.accentColor : Color.accentColor.mix(with: .white, by: 0.35))
                .padding(.horizontal, Look.inset / 2)
                .frame(minHeight: Look.control)
                .contentShape(.rect)
        }
        .fixedSize()
        .padding(.leading, Look.pillInset)
        .padding(.trailing, Look.inset / 2)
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
        .accessibilityLabel(activity.acting ? "Agent is controlling Vane" : "Agent is reading Vane")
    }
}
