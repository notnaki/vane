import Foundation
import WebKit
import vane

extension ReaderHooks {
    @MainActor package static func install() {
        saveForOffline = { await ReadingQueueCapture.shared.save(tab: $0, in: $1) }
        showSavedCopy = { SavedReaderWindow.show(articleID: $0, repository: $1, origin: $2, preparation: $3) }
        forgetSavedCopies = { SavedReaderWindow.forget(profileID: $0) }
        closeSavedCopy = { SavedReaderWindow.close(articleID: $0, profileID: $1) }
        openBoostEditor = { SiteBoostEditor.openNew(tab: $0) }
        enter = { Reader.enter($0) }
        isAvailable = { await Reader.isAvailable(in: $0) }
        extract = { await Reader.extract(from: $0) }
        installBoostScripts = { SiteBoostScripts.install(on: $0) }
        boostMessage = { SiteBoosts.receive($0, tab: $1) }
    }
}
