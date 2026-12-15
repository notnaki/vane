import SwiftUI
import vane

extension TidyHooks {
    /// Connects `vane`'s Tidy hooks to the features here. Called by `installFeatures()`.
    package static func install() {
        downloadsEnabled = { TidyDownloads.enabled }
        setDownloadsEnabled = { TidyDownloads.enabled = $0 }
        rememberDownload = { TidyDownloads.remember($0, pageTitle: $1) }
        tidyDownload = { TidyDownloads.tidy($0, in: $1) }
        canUndoDownloadRename = { TidyDownloads.canUndo($0) }
        undoDownloadRename = { TidyDownloads.undo($0, in: $1) }
        plan = { await TidyTabs.plan(for: $0) }
        refreshTitle = { _ = TidyTitles.refresh($0) }
        regenerateTitle = { await TidyTitles.regenerate($0) }
        previewSheet = { AnyView(TidyPreviewSheet(store: $0, preview: $1)) }
    }
}
