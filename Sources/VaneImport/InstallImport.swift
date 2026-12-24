import Foundation
import SwiftUI
import vane

extension ImportHooks {
    /// Called by `installFeatures()` in Sources/VaneApp/Features.swift.
    package static func install() {
        StorageHooks.installImport()
        choosePasswords = { PasswordImport.chooseAndImport(profileID: $0) }
        chooseBookmarks = { BookmarkImport.chooseAndImport(profileID: $0) }
        chooseBrowser = { BrowserImport.chooseAndImport() }
        chooseArc = { ArcImport.chooseAndImport() }
        chooseArcExport = { ArcExportFile.chooseAndImport() }
        welcome = { OnboardingImport(store: $0, home: $1) }
        selfCheck = {
            BrowserImport.check() + ArcImport.check() + ZenImport.check()
                + ChromiumSessions.check() + IndieImport.check()
        }
        arcCookie = { host, name, value in
            ArcImport.cookie(ArcImport.Vault.Cookie(host: host, name: name, path: "/", value: Data(), expires: 0,
                                                    secure: false, httpOnly: true, sameSite: 2), value: value)
        }
    }
}

extension OnboardingImport: WelcomeImport {
    package var isIdle: Bool { phase == .idle }
    package var isImporting: Bool { phase == .importing }
    package var isComplete: Bool { phase == .complete }
    package func view(palette: WelcomePalette) -> AnyView { AnyView(OnboardingImportView(flow: self, palette: palette)) }
}
