import SwiftUI
import vane
import VaneSettingsKit

/// Settings ▸ Advanced ▸ Developer: one click puts the `vane` command and the agents' skill in
/// place (docs/CLI.md). Apart from the switch above it: that one is the permission.
struct AgentToolsRow: View {
    /// Nil until Vane has looked; the button waits for that, so it never changes its word at once.
    @State private var state: ControlHooks.AgentTools?
    @State private var looked = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        SettingsRow("Command and skill for agents", icon: "square.and.arrow.down", tint: .blue) {
            if state == .installed {
                Label("Installed", systemImage: "checkmark").foregroundStyle(Look.inkSecondary)
            } else {
                Button(working ? "Installing…" : state == .outdated ? "Update" : "Install", action: install)
                    .disabled(working || !looked).opacity(looked ? 1 : 0)
            }
        }
        .task {
            let found = await ControlHooks.agentTools(false)
            guard !looked else { return }
            state = found.state
            problem = found.error.map { "Couldn’t check whether they are installed: \($0)" }
            looked = true
        }
        if let problem { Footnote(problem) }
        Footnote("Adds the vane command to ~/.local/bin and a skill that teaches Claude Code, Codex and other agents to use it. They still need the switch above to be on.")
    }

    private func install() {
        working = true
        Task {
            let answer = await ControlHooks.agentTools(true)
            Motion.animate(Look.quick) {
                working = false
                state = answer.state ?? state
                problem = answer.state == .installed ? nil
                    : "Couldn’t install them: \(answer.error ?? "Vane looked afterwards and they weren’t there.")"
            }
            axAnnounce(problem ?? "Installed")
        }
    }
}
