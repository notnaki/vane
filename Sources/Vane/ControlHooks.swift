// Hooks the VaneControl module fills (`ControlServer.install()`); see docs/agents/modules.md.
import Foundation

/// Settings ▸ Advanced ▸ "Allow agents to control Vane" (docs/CLI.md).
@MainActor package enum ControlHooks {
    /// The switch's preference. Here so Settings and the backup restore (which drops it, so
    /// a restored file never turns agent control on) can name it without the control module.
    nonisolated package static let allowKey = "allowAgentControl"
    /// The switch: persists it and starts or ends the socket to match.
    package static var setAgentControl: (Bool) -> Void = { SecurityOptIn.set(allowKey, on: $0) }
    /// Whether the switch is on: the preference alone, written by another program, is not enough.
    package static var agentControlOn: Bool { SecurityOptIn.isOn(allowKey) }
    /// The `vane` command and the agents' skill, as `vane install --check` says it: in place, an
    /// older Vane's, or not there, and which agents have the skill (or, not there, would get it).
    package struct AgentTools: Equatable, Sendable {
        package enum State: String, Sendable { case installed, outdated, missing }
        /// By the names `vane install --only` has for them. `others` share one folder.
        package enum Agent: String, CaseIterable, Sendable { case claudeCode = "claude-code", others = "general" }
        package var state: State, agents: Set<Agent>
        package init(state: State, agents: Set<Agent>) { (self.state, self.agents) = (state, agents) }
        package init?(_ line: String) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let state = State(rawValue: parts[0]) else { return nil }
            self.init(state: state, agents: Set(parts[1].components(separatedBy: ", ").compactMap(Agent.init)))
        }
    }
    /// Looks how they are, or first puts them in place for exactly these agents. Filled by VaneMenu (`AddToDock`).
    package static var agentTools: (_ install: Set<AgentTools.Agent>?) async -> (tools: AgentTools?, error: String?) = { _ in (nil, nil) }
    /// A tab closed (`Tab.tearDown`): the files an agent uploaded to it go.
    package static var tabClosed: (UUID) -> Void = { _ in }
}
