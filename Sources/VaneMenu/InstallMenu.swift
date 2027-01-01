import AppKit
import SwiftUI
import vane

extension MenuHooks {
    /// Called by `installFeatures()` before launch builds the first menu bar.
    package static func install() {
        rebuild = { NSApp.mainMenu = buildMenu() }
        ControlHooks.agentTools = AddToDock.agentTools
        organizationSheet = { AnyView(TabOrganizationSheet(store: $0)) }
    }
}
