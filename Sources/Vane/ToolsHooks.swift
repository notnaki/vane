import AppKit
import SwiftUI
import WebKit

/// Data export, Clear Browsing Data and Erase Everything live in VaneTools, which vane
/// cannot import; `ToolsHooks.install()` there fills these at launch. All are menu items or
/// buttons in Settings, never per frame.
@MainActor package enum ToolsHooks {
    package static var export: (_ kind: Export.Kind, _ profileID: UUID) -> Void = { _, _ in }
    package static var eraseEverything: () -> Void = {}
    package static var clearDataSheet: (_ profileID: UUID, _ profileName: String) -> AnyView = { _, _ in AnyView(EmptyView()) }
    /// File ▸ Print… and the page menu's Print (VaneTools' `PagePrinting`).
    package static var printPage: (_ web: WKWebView) -> Void = { _ in }
    /// The page's own `print()`, for the frame that called it; the page waits for `done`.
    package static var printFrame: (_ tab: Tab, _ web: WKWebView, _ frame: AnyObject, _ done: @escaping @MainActor () -> Void)
        -> Void = { _, _, _, done in done() }
    /// ⌥⌘U and the page menu's View Page Source (VaneTools' `Tab.showSource`).
    package static var viewSource: (_ tab: Tab, _ store: TabStore) -> Void = { _, _ in }
    /// The browser commands a right-click on an ordinary page adds (VaneTools'
    /// `PageContextMenu`). Built when a menu opens, never per frame. Returns the menu's
    /// populate step, which retains the menu's page identity; nil keeps WebKit's own items.
    package static var pageMenu: (_ originals: [NSMenuItem], _ tab: Tab, _ web: WKWebView)
        -> ((NSMenu, [NSMenuItem]) -> Void)? = { _, _, _ in nil }
    /// The paused page shown after a content-process crash (VaneTools' `PageRecoveryView`).
    /// Only while a tab needs recovery, never per frame.
    package static var pageRecovery: (_ tab: Tab) -> AnyView = { _ in AnyView(EmptyView()) }
    /// ⌘Q's "Quit Vane?" card (VaneTools' `QuitPrompt`). `QuitDialog.ask` keeps `isUp`
    /// around it. Without VaneTools nothing asks, and the quit goes ahead.
    package static var quitDialog: (_ host: NSWindow?) -> QuitDialog.Answer = { _ in .quit }

    // HTTPS-only's interstitial page and its "Load Insecurely" alert (VaneTools'
    // `HTTPSOnlyPrompts`). Only after an https attempt failed or the user clicked through,
    // never per frame. The defaults refuse: a blank stop page and no exception written.
    package static var httpsOnlyConfirm: (_ url: URL, _ profileID: UUID) -> Bool = { _, _ in false }
    package static var httpsOnlyInterstitial: (_ url: URL, _ sentinel: URL, _ canGoBack: Bool) -> String = { _, _, _ in "" }
    /// The failed-load page (VaneTools' `ErrorPageContent`). Once per failed load, never
    /// per frame. The default is a blank page.
    package static var errorPageHTML: (_ error: Error, _ url: URL?) -> String = { _, _ in "" }
    /// alert()/confirm()/prompt() sheets (VaneTools' `PageDialogSheets`). Once per page
    /// dialog, and on navigation or teardown, never per frame. The default answers false.
    package static var presentPageDialog: (_ message: String, _ frame: WKFrameInfo, _ tab: Tab, _ web: WKWebView,
        _ cancellable: Bool, _ field: NSTextField?, _ completion: @escaping @MainActor (Bool) -> Void) -> Void
        = { _, _, _, _, _, _, completion in completion(false) }
    package static var cancelPageDialog: (_ tabID: UUID, _ moved: Bool) -> Void = { _, _ in }
    /// "Leave this page?" (VaneTools' `PageDialogSheets`), for pages that say they have unsaved
    /// work; see `LeavePrompt`. `names` are their titles, nil for one not to be named here.
    /// `navigating`: `tab` itself is moving on, maybe by its own script. The default leaves.
    package static var askToLeave: (_ tab: Tab, _ names: [String?], _ navigating: Bool,
        _ completion: @escaping @MainActor (Bool) -> Void) -> Void = { _, _, _, completion in completion(true) }

    // The authentication challenges (VaneTools' `CertificateChallenges`, with its
    // `CertificatePrompts` dialogs). Once per challenge, never per frame; `CertificateTrust`
    // keeps the evaluation, the remembered exceptions and the per-tab memory. The default
    // leaves the challenge to WebKit, which refuses a certificate it cannot verify.
    package static var authChallenge: @MainActor (_ challenge: URLAuthenticationChallenge, _ tab: Tab, _ web: WKWebView) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) = { _, _, _ in (.performDefaultHandling, nil) }
}
