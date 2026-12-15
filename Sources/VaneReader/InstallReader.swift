import Foundation
import vane

extension ReaderHooks {
    @MainActor package static func install() {
        saveForOffline = { await ReadingQueueCapture.shared.save(tab: $0, in: $1) }
        showSavedCopy = { SavedReaderWindow.show(articleID: $0, repository: $1, origin: $2, preparation: $3) }
        forgetSavedCopies = { SavedReaderWindow.forget(profileID: $0) }
        closeSavedCopy = { SavedReaderWindow.close(articleID: $0, profileID: $1) }
        openBoostEditor = { SiteBoostEditor.openNew(tab: $0) }
    }
}
