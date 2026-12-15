// Hooks the VaneEasel module fills (`EaselHooks.install()`); see docs/agents/modules.md.
import AppKit
import SwiftUI

@MainActor package enum EaselHooks {
    /// The editor shown in an Easel tab's page card (`EaselTabPage`).
    package static var page: (EaselSession, TabStore) -> NSView = { _, _ in NSView() }
    package static var libraryPane: () -> AnyView = { AnyView(EmptyView()) }
    package static var capture: (Tab?, Bool) -> Void = { _, _ in }
    package static var captureChecks: () -> [(String, Bool)] = { [] }
    package static var screenshotsOn: () -> Bool = { false }
    package static var chooseScreenshots: () -> URL? = { nil }
    package static var turnOffScreenshots: () -> Void = {}
    /// Capture to Easel: the page's viewport saved to a board (`EaselWindow.capture`).
    package static var captureToEasel: (TabStore?) -> Void = { _ in }
}

/// The view `EaselHooks.page` returns: it hosts one session's editor.
@MainActor package protocol EaselPageHost: NSView {
    var session: EaselSession { get }
    func update(_ session: EaselSession, browser: TabStore)
}

@MainActor package enum PageCapture {
    package static func available(_ tab: Tab?) -> Bool {
        guard let tab, tab.easelID == nil, !tab.needsRecovery,
              let web = tab.existingWeb else { return false }
        return web.window != nil && !web.isHiddenOrHasHiddenAncestor
            && !web.isLoading && web.url != nil && !web.bounds.isEmpty
    }
}
