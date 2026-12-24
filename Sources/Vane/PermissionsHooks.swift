// Hooks the VaneTools module fills (`PermissionsHooks.install()`); see docs/agents/modules.md.
import AppKit
import SwiftUI

@MainActor package enum PermissionsHooks {
    /// The Allow question inside a site permission bubble (`SitePermissionPrompt.present`):
    /// message, information, persistent-allow title, symbol, whether Allow Once makes sense, respond.
    /// Built when the bubble shows.
    package static var promptContent: (String, String, String, String, Bool,
                                       @escaping (NSApplication.ModalResponse) -> Void) -> AnyView = { _, _, _, _, _, _ in
        AnyView(EmptyView())
    }
}
