// Hooks the VaneSettings module fills (`SettingsHooks.install()`); see docs/agents/modules.md.
import SwiftUI

/// The Settings panes. Each runs when a pane is shown; never per frame.
@MainActor package enum SettingsHooks {
    package static var searchPane: () -> AnyView = { AnyView(EmptyView()) }
    package static var privacyPane: (SettingsSelection) -> AnyView = { _ in AnyView(EmptyView()) }
}
