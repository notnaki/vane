import SwiftUI
import vane

extension ToolsHooks {
    /// Called once at launch (and by the test bundle) from `installFeatures()`.
    package static func install() {
        export = { Export.chooseAndExport($0, profileID: $1) }
        eraseEverything = { EraseEverything.ask() }
        clearDataSheet = { AnyView(ClearDataSheet(profileID: $0, profileName: $1)) }
        quitDialog = { QuitPrompt.ask(over: $0) }
        printPage = { PagePrinting.run(for: $0) }
        viewSource = { tab, store in tab.showSource(into: store) }
        pageMenu = { originals, tab, web in
            guard let menu = PageContextMenu(originals: originals, tab: tab, web: web) else { return nil }
            return { menu.populate($0, originals: $1) }
        }
        pageRecovery = { AnyView(PageRecoveryView(tab: $0)) }
        httpsOnlyConfirm = { HTTPSOnlyPrompts.confirmAndRemember($0, profileID: $1) }
        httpsOnlyInterstitial = { HTTPSOnlyPrompts.interstitial(for: $0, sentinel: $1) }
        certificateWarning = { await CertificatePrompts.warning(host: $0, fault: $1, hints: $2, fingerprint: $3,
                                                                present: $4, refuse: $5) }
        signIn = { await CertificatePrompts.signIn(site: $0, realm: $1, insecure: $2, retry: $3, present: $4) }
        chooseClientCertificate = { await CertificatePrompts.chooseClientCertificate(display: $0, isPrivate: $1,
                                                                                     titles: $2, present: $3) }
    }
}
