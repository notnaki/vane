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
        printFrame = { PagePrinting.run(for: $0, web: $1, frame: $2, done: $3) }
        viewSource = { tab, store in tab.showSource(into: store) }
        pageMenu = { originals, tab, web in
            guard let menu = PageContextMenu(originals: originals, tab: tab, web: web) else { return nil }
            return { menu.populate($0, originals: $1) }
        }
        pageRecovery = { AnyView(PageRecoveryView(tab: $0)) }
        httpsOnlyConfirm = { HTTPSOnlyPrompts.confirmAndRemember($0, profileID: $1) }
        httpsOnlyInterstitial = { HTTPSOnlyPrompts.interstitial(for: $0, sentinel: $1, canGoBack: $2) }
        errorPageHTML = { ErrorPageContent.html(for: $0, url: $1) }
        presentPageDialog = { PageDialogSheets.present(message: $0, frame: $1, tab: $2, web: $3,
                                                       cancellable: $4, field: $5, completion: $6) }
        cancelPageDialog = { PageDialogSheets.cancel(tabID: $0, moved: $1) }
        askToLeave = { PageDialogSheets.askToLeave($0, names: $1, navigating: $2, completion: $3) }
        authChallenge = { await CertificateChallenges.handle(challenge: $0, tab: $1, web: $2) }
    }
}
