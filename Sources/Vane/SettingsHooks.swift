// Hooks the VaneSettings module fills (`SettingsHooks.install()`); see docs/agents/modules.md.
import SwiftUI
import VaneCore

/// The Settings panes. Each runs when a pane is shown; never per frame.
@MainActor package enum SettingsHooks {
    package static var searchPane: (SettingsSelection) -> AnyView = { _ in AnyView(EmptyView()) }
    package static var privacyPane: (SettingsSelection) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Site controls' "Clear site data…": the Website Data window for one tab's store.
    package static var showWebsiteData: (_ host: String, _ tab: Tab) -> Void = { _, _ in }
    /// Private browsing ended: close the private Website Data windows (they hold its store).
    package static var closePrivateWebsiteData: () -> Void = {}
    /// A filter list's unsupported rules, after Import from Disk (Blocker.chooseAndAddList).
    package static var showBlockerReport: (_ report: BlockerReport, _ title: String) -> Void = { _, _ in }
    /// Open the settings window, at one tab when given (`SettingsWindow.show(tab:)`).
    package static var showSettings: (_ tab: String?) -> Void = { _ in }
}
