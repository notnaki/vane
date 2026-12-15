import SwiftUI

/// Data export, Clear Browsing Data and Erase Everything live in VaneTools, which vane
/// cannot import; `ToolsHooks.install()` there fills these at launch. All are menu items or
/// buttons in Settings, never per frame.
@MainActor package enum ToolsHooks {
    package static var export: (_ kind: Export.Kind, _ profileID: UUID) -> Void = { _, _ in }
    package static var eraseEverything: () -> Void = {}
    package static var clearDataSheet: (_ profileID: UUID, _ profileName: String) -> AnyView = { _, _ in AnyView(EmptyView()) }
}
