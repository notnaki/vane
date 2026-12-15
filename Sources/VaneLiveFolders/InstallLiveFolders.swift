import SwiftUI
import vane

extension LiveFoldersHooks {
    package static func install() {
        sheet = { store, editing, live in AnyView(LiveFolderSheet(store: store, editing: editing, live: live)) }
        connect = { live, store, thenCreate in live.connect(in: store, thenCreate: thenCreate) }
        finish = { live, url, tab, isMainFrame in live.finish(redirect: url, in: tab, isMainFrame: isMainFrame) }
        fetchPullRequests = { await LiveFolders.fetch($0, token: $1) }
        fetchDetail = { url, token in
            guard case .success(let values) = await LiveFolders.ask(url, token: token, shape: {
                GitHub.detail($0).map { [$0] }
            }) else { return nil }
            return values.first
        }
        renewGitHubToken = GitHubTokenRenewal.request
    }
}
