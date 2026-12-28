import SwiftUI
import vane

extension SettingsHooks {
    @MainActor package static func install() {
        showSettings = { SettingsWindowChrome.show(tab: $0) }
        SettingsTab.all = [
            .init(id: "general", title: "General", icon: "gearshape",
                  pane: { AnyView(GeneralPane(selection: $0)) }),
            .init(id: "profiles", title: "Profiles", icon: "person",
                  pane: { AnyView(ProfilesPane(selection: $0)) }),
            .init(id: "max", title: "Max", icon: "command",
                  pane: { _ in AnyView(MaxPane()) }),
            .init(id: "links", title: "Links", icon: "macwindow.on.rectangle",
                  pane: { _ in AnyView(LinksPane()) }),
            .init(id: "shortcuts", title: "Shortcuts", icon: "keyboard",
                  pane: { _ in AnyView(ShortcutsPane()) }),
            .init(id: "appearance", title: "Appearance", icon: "paintpalette",
                  pane: { AnyView(AppearancePane(selection: $0)) }),
            .init(id: "appearanceColors", title: "Colors", icon: "paintpalette", parent: "appearance",
                  pane: { AnyView(BrowserColorSettings(selection: $0)) }),
            .init(id: "icloud", title: "iCloud", icon: "icloud",
                  pane: { _ in SyncHooks.iCloudPane() }),
            .init(id: "advanced", title: "Advanced", icon: "slider.horizontal.3",
                  pane: { _ in AnyView(AdvancedPane()) }),
            .init(id: "animations", title: "UI Animations", icon: "waveform.path", parent: "appearance",
                  pane: { _ in AnyView(UIAnimationsPane()) }),
            .init(id: "previews", title: "Previews", icon: "rectangle.on.rectangle", parent: "general",
                  pane: { _ in AnyView(PreviewsPane()) }),
        ]

        searchPane = { AnyView(SearchPane(selection: $0)) }
        privacyPane = { AnyView(PrivacyPane(selection: $0)) }
        showWebsiteData = { WebsiteDataWindow.show(host: $0, tab: $1) }
        closePrivateWebsiteData = { WebsiteDataWindow.closePrivate() }
        showBlockerReport = { BlockerSettingsSection.showReport($0, title: $1) }
    }
}
