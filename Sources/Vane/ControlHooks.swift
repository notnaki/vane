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
    /// A tab closed (`Tab.tearDown`): the files an agent uploaded to it go.
    package static var tabClosed: (UUID) -> Void = { _ in }
}
