import SwiftUI
import vane
import VaneSettingsKit

/// Settings ▸ Advanced ▸ Developer: one click puts the `vane` command and the agents' skill in
/// place (docs/CLI.md), for the agents ticked under it. Apart from the switch above it: that one
/// is the permission.
struct AgentToolsRow: View {
    @State var choice = AgentToolsChoice()

    var body: some View {
        SettingsRow("Command and skill for agents", icon: "square.and.arrow.down", tint: .blue) {
            HStack(spacing: Look.inset * 1.5) {
                Button(action: toggle) {
                    HStack(spacing: 5) {
                        Text(choice.summary)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(choice.expanded ? 180 : 0)).accessibilityHidden(true)
                    }
                    .foregroundStyle(Look.inkSecondary).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Agents")
                .accessibilityValue("\(choice.summary), \(choice.expanded ? "expanded" : "collapsed")")
                .help("Choose which agents get the skill")
                if let word = choice.button {
                    Button(word) { Task { await choice.install(); axAnnounce(choice.problem ?? "Installed") } }
                        .disabled(choice.working)
                } else {
                    Label("Installed", systemImage: "checkmark").foregroundStyle(Look.inkSecondary)
                }
            }
            .opacity(choice.looked ? 1 : 0).disabled(!choice.looked)
        }
        .contentShape(.rect)
        .onTapGesture { if choice.looked { toggle() } }
        .task { await choice.look() }
        if choice.expanded {
            tick(.claudeCode, "Claude Code")
            tick(.others, "Codex and other agents", "Cursor, Copilot, Antigravity and OpenCode read the same folder.")
        }
        if let problem = choice.problem { Footnote(problem) }
        Footnote("Adds the vane command to ~/.local/bin and a skill that teaches the agents you pick to use it. They still need the switch above to be on.")
    }

    private func toggle() { Motion.animate(Look.quick) { choice.expanded.toggle() } }

    private func tick(_ agent: AgentToolsChoice.Agent, _ name: String, _ detail: String? = nil) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Look.text).foregroundStyle(Look.inkPrimary)
                if let detail {
                    Text(detail).font(Look.footnote).foregroundStyle(Look.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .contentShape(.rect)
            .onTapGesture { choice.toggle(agent) }
            .accessibilityHidden(true)
            Toggle(name, isOn: Binding(get: { choice.ticked.contains(agent) },
                                       set: { _ in choice.toggle(agent) }))
                .labelsHidden().toggleStyle(.checkbox).accessibilityHint(detail ?? "")
        }
        .padding(.leading, Look.cardInset + Look.iconTile + Look.inset).padding(.trailing, Look.cardInset)
        .padding(.vertical, 4)
        .disabled(choice.working)
        .transition(.opacity)
    }
}

/// What the row shows: how things are on this Mac, and the ticks, which may be ahead of it.
@MainActor @Observable final class AgentToolsChoice {
    typealias Agent = ControlHooks.AgentTools.Agent
    /// Nil until Vane has looked; the button waits for that, so it never changes its word at once.
    private(set) var tools: ControlHooks.AgentTools?
    private(set) var ticked: Set<Agent> = []
    var expanded = false
    private(set) var looked = false
    private(set) var working = false
    private(set) var problem: String?

    /// What the button would do; nil when everything is as ticked.
    var button: String? {
        if tools?.state == .installed, tools?.agents == ticked { return nil }
        let new = tools == nil || tools?.state == .missing
        return working ? (new ? "Installing…" : "Updating…") : new ? "Install" : "Update"
    }

    var summary: String {
        switch (ticked.contains(.claudeCode), ticked.contains(.others)) {
        case (true, true): "Every agent"
        case (true, false): "Claude Code"
        case (false, true): "Codex and others"
        case (false, false): "No agents"
        }
    }

    func look() async {
        guard !looked else { return }
        let found = await ControlHooks.agentTools(nil)
        guard !looked else { return }  // the row came back meanwhile and looked again
        tools = found.tools
        ticked = found.tools?.agents ?? Set(Agent.allCases)
        problem = found.error.map { "Couldn’t check whether they are installed: \($0)" }
        looked = true
    }

    /// What went wrong was about the ticks as they were.
    func toggle(_ agent: Agent) {
        Motion.animate(Look.quick) { ticked.formSymmetricDifference([agent]); problem = nil }
    }

    /// Exactly the ticked agents have the skill afterwards, or the row says why not.
    func install() async {
        guard !working else { return }
        working = true
        let asked = ticked, answer = await ControlHooks.agentTools(asked)
        // It may have stopped halfway, so what is there now is looked up, not assumed.
        var now = answer.tools
        if now == nil { now = await ControlHooks.agentTools(nil).tools }
        Motion.animate(Look.quick) {
            working = false
            tools = now ?? tools
            problem = answer.tools == .init(state: .installed, agents: asked) ? nil
                : "Couldn’t install them: \(answer.error ?? "Vane looked afterwards and they weren’t there.")"
        }
    }
}
