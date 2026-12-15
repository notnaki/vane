// Hooks into VaneAI's Tidy features, filled by `TidyHooks.install()` there. See docs/agents/modules.md.
// All run on a user action or when a download starts or finishes, never per frame.
import SwiftUI
import WebKit

@MainActor package enum TidyHooks {
    // Tidy Downloads (Sources/VaneAI/TidyDownloads.swift).
    package static var downloadsEnabled: () -> Bool = { false }
    package static var setDownloadsEnabled: (Bool) -> Void = { _ in }
    package static var rememberDownload: (_ download: WKDownload, _ pageTitle: String?) -> Void = { _, _ in }
    package static var tidyDownload: (_ download: WKDownload, _ downloads: Downloads) -> Void = { _, _ in }
    package static var canUndoDownloadRename: (Downloads.Item) -> Bool = { _ in false }
    package static var undoDownloadRename: (_ item: Downloads.Item, _ downloads: Downloads) -> Bool = { _, _ in false }
    // Tidy Tabs' review sheet (Sources/VaneAI/TidyPreviewSheet.swift).
    // Tidy Tabs' planning (Sources/VaneAI/TidyTabsPlan.swift), from a Tidy click.
    package static var plan: @MainActor @Sendable (_ store: TabStore) async -> [TidyTabs.Group]? = { _ in nil }
    // Tidy Titles' model half (Sources/VaneAI/TidyTitlesModel.swift): when a row is pinned,
    // filed, or gets its first real title, and from Regenerate Title. Not per frame.
    package static var refreshTitle: (Tab) -> Void = { _ in }
    package static var regenerateTitle: @MainActor @Sendable (Tab) async -> Void = { _ in }
    package static var previewSheet: (_ store: TabStore, _ preview: TidyPreview) -> AnyView = { _, _ in AnyView(EmptyView()) }
}
