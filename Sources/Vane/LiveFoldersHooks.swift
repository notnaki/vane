// Hooks the VaneLiveFolders module fills (`LiveFoldersHooks.install()`); see docs/agents/modules.md.
// All are user actions, navigation to `vane://oauth/github`, or the background refresh, never per frame.
import SwiftUI

@MainActor package enum LiveFoldersHooks {
    /// "New/Edit Live Folder…" (`LiveFolderSheet`); `editing` is nil for a new folder.
    package static var sheet: (_ store: TabStore, _ editing: Folder?, _ live: LiveFolders) -> AnyView = { _, _, _ in
        AnyView(EmptyView())
    }
    /// Opens GitHub's consent page in a tab (`LiveFolders.connect(in:thenCreate:)`).
    package static var connect: (_ live: LiveFolders, _ store: TabStore, _ thenCreate: Bool) -> Void = { _, _, _ in }
    /// The `vane://oauth/github` redirect, caught in `decidePolicyFor` (`LiveFolders.finish`).
    package static var finish: (_ live: LiveFolders, _ redirect: URL, _ tab: Tab, _ isMainFrame: Bool) -> Void = { _, _, _, _ in }
    /// One folder's GitHub search, every page (`LiveFolders.fetch`).
    package static var fetchPullRequests: (GitHubQuery, String) async -> Result<[GitHub.PR], GitHub.Trouble> = { _, _ in
        .failure(.offline)
    }
    /// A pull request's own state, for a row that left the search (`GitHub.detail`).
    package static var fetchDetail: @Sendable (URL, String) async -> GitHub.Row? = { _, _ in nil }
    /// Trades a refresh token for a new pair (`GitHubTokenRenewal.request`).
    package static var renewGitHubToken: GitHubTokenRenewal.Send = { _ in .failure(.offline) }
}
