import Foundation
import vane

extension WindowsHooks {
    @MainActor package static func install() {
        showAbout = { AboutWindow.show() }
        showHistory = { HistoryWindow.present(profileID: $0) }
        showBookmarks = { BookmarkManager.present(profileID: $0) }
        refreshBookmarks = { BookmarkManager.refreshVisible(profileID: $0) }
        showIssueReport = { IssueReportWindow.show(in: $0) }
        presentWelcome = { FirstLaunchFlow.present() }
    }
}
