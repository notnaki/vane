// How `vane` reaches tab sharing in VaneMedia; see docs/agents/modules.md.
import AppKit
import WebKit

/// Filled by `TabShareService.install()`. Page loads, tab lifecycle and user actions only.
@MainActor package enum TabShareHooks {
    /// Adds the page scripts to a new web view configuration.
    package static var install: (WKUserContentController) -> Void = { _ in }
    /// Points the bridges at `web` for this tab.
    package static var attach: (Tab, WKWebView) -> Void = { _, _ in }
    /// The tab's document is gone: a commit, a suspension or a close.
    package static var documentEnded: (Tab) -> Void = { _ in }
    /// The tab let go of its page: a suspension or a close.
    package static var released: (Tab) -> Void = { _ in }
    /// The response for the tab's next main-frame document, for its Permissions Policy.
    /// Staged here; it applies when that document commits (`documentEnded`).
    package static var mainResponse: (Tab, HTTPURLResponse?) -> Void = { _, _ in }
    /// That response will commit no document: its navigation failed, or became a download.
    package static var responseAbandoned: (Tab) -> Void = { _ in }
    /// The tab-share picker up in a window, so no other site question stacks on it.
    package static var prompt: (NSWindow) -> SitePermissionPrompt? = { _ in nil }
}
