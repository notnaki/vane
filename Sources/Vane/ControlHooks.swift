// Hooks the VaneControl module fills (`ControlServer.install()`); see docs/agents/modules.md.
import Foundation

/// Settings ▸ Advanced ▸ "Allow agents to control Vane" (docs/CLI.md).
@MainActor package enum ControlHooks {
    /// The switch's preference. Here so Settings and the backup restore (which drops it, so
    /// a restored file never turns agent control on) can name it without the control module.
    nonisolated package static let allowKey = "allowAgentControl"
    /// The switch: persists it and starts or ends the socket to match.
    package static var setAgentControl: (Bool) -> Void = { UserDefaults.vane.set($0, forKey: allowKey) }
}
