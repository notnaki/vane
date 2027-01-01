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
    /// The `vane` command and the agents' skill: in place, an older Vane's (or not for every
    /// agent here), or not there. The words of `vane install --check`.
    package enum AgentTools: String, Sendable { case installed, outdated, missing }
    /// Looks how they are, or puts them in place first. Filled by VaneMenu (`AddToDock`).
    package static var agentTools: (_ install: Bool) async -> (state: AgentTools?, error: String?) = { _ in (nil, nil) }
    /// A tab closed (`Tab.tearDown`): the files an agent uploaded to it go.
    package static var tabClosed: (UUID) -> Void = { _ in }
}
