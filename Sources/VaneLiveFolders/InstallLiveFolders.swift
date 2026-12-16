import SwiftUI
import vane

extension LiveFoldersHooks {
    package static func install() {
        sheet = { store, editing in
            editing.map { $0.live?.isFeed == true } ?? store.liveSheetIsFeed
                ? AnyView(FeedFolderSheet(store: store, editing: editing))
                : AnyView(LiveFolderSheet(store: store, editing: editing, live: LiveFolders.shared(for: store.profileID)))
        }
        askForLiveFolder = { store, kind, sheet in LiveFolders.shared(for: store.profileID).ask(kind, in: store, orShow: sheet) }
        finish = { profileID, url, tab, isMainFrame in
            LiveFolders.shared(for: profileID).finish(redirect: url, in: tab, isMainFrame: isMainFrame)
        }
        // `existing`, not `shared`: a closing tab is no reason to make a live folders
        // instance for a profile that never signed in.
        forgetAuthTab = { profileID, id in LiveFolders.existing(for: profileID)?.forget(authTab: id) }
        begin = { LiveFolders.shared(for: $0).begin() }
        forgetProfile = { LiveFolders.forget($0) }
        expanded = { LiveFolders.shared(for: $0).expanded($1) }
        refreshNow = { LiveFolders.shared(for: $0).refreshNow($1) }
        stopKeepingFilled = { LiveFolders.shared(for: $0).stopKeepingFilled($1, saying: $2) }
        forgetFolder = { LiveFolders.shared(for: $0).forget(folder: $1) }
    }
}
