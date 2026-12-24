// Hooks the VaneExtensions module fills (`ExtensionHooks.install()`); see docs/agents/modules.md.
import AppKit
import SwiftUI
import WebKit

/// Each runs on an extension API call, an extension load or unload, a web view's creation,
/// a permission or sign-in question, or a user action; never per frame.
@MainActor package enum ExtensionHooks {
    // The Chromium API stand-ins (ExtensionChromiumGaps and the APIs it answers).
    package static var restoreSettings: (_ profileID: UUID) -> Void = { _ in }
    /// Every extension page's scripts: MV2 compatibility, `identity`, `debugger`, `tabGroups`, the stand-ins.
    package static var configure: (WKWebViewConfiguration) -> Void = { _ in }
    package static var loaded: (ExtensionHost, WKWebExtensionContext) -> Void = { _, _ in }
    package static var unloaded: (ExtensionHost, WKWebExtensionContext) -> Void = { _, _ in }
    /// Something the host was starting, updating or restarting is done, one way or the other.
    package static var settled: (ExtensionHost) -> Void = { _ in }
    package static var removed: (_ runtimeID: String, _ profileID: UUID) -> Void = { _, _ in }
    package static var safariPageFlag: (_ hosts: Set<String>) -> String = { _ in "" }
    package static var isWebKitRepair: (_ url: URL, _ base: URL) -> Bool = { _, _ in false }
    /// The bridge's reply to a stand-in's request, or nil when `url` is not one.
    package static var answer: @MainActor (ExtensionHost, URL?, ExtTab?, WKWebExtensionContext) async -> String? = { _, _, _, _ in nil }
    /// Every frame of a website: `chrome` for `externally_connectable` sites, and the relay for framed extension pages.
    package static var webPageScript: (_ extensions: [(id: String, manifest: [String: Any])]) -> String? = { _ in nil }
    package static var minimumFontSize: (_ profileID: UUID) -> Int = { _ in 0 }
    package static var proxySignIn: @MainActor (URLAuthenticationChallenge, _ profileID: UUID, _ url: URL?) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?)? = { _, _, _ in nil }
    /// The user answered a proxy's challenge that no extension did.
    package static var proxySignedIn: (URLProtectionSpace, _ profileID: UUID, _ user: String, _ password: String) -> Void = { _, _, _, _ in }
    package static var forcedContentSetting: (SitePermissions.Scope, SitePermissions.Kind,
                                              (SitePermissions.Kind) -> Bool?) -> Bool?? = { _, _, _ in nil }
    // A Manifest V3 worker's bootstrap (ExtensionWorkerIdentity).
    package static var workerIdentity: (WKWebExtension) -> String? = { _ in nil }
    package static var workerUserScripts: (WKWebExtension) -> Bool = { _ in false }
    package static var prepareWorker: @MainActor (_ original: WKWebExtension, _ folder: URL, ExtensionCodeStore, _ bundleURL: URL?,
                                                  _ signatureHash: String?, _ manifest: [String: Any], _ userAgent: String,
                                                  _ safari: Bool, _ userScripts: Bool) async throws -> WKWebExtension = { original, _, _, _, _, _, _, _, _ in original }
    // The extension manager (ExtensionManagement).
    package static var closeManagement: (_ profileID: UUID) -> Void = { _ in }
    package static var showManagement: (ExtensionHost) -> Void = { _ in }
    package static var openManagement: (ExtensionHost, _ selecting: String?, TabStore?) -> Void = { _, _, _ in }
    package static var showDetails: (_ detail: String, _ title: String) -> Void = { _, _ in }
    package static var managementPage: (ExtensionHost, _ openStore: @escaping () -> Void, _ pending: Binding<String?>) -> AnyView = { _, _, _ in AnyView(EmptyView()) }
    // The controller's delegate (ExtensionControllerDelegate); `ExtensionHost` keeps the state.
    /// Makes a new host its controller's delegate.
    package static var adoptDelegate: (ExtensionHost) -> Void = { _ in }
    /// The page of an extension's own that the extension, one of its rules or a website sends
    /// a tab to; nil when a website asks for one the extension does not share with it.
    package static var sharedPage: (WKNavigationAction, WKWebExtensionContext) -> URL? = { _, _ in nil }
    /// An extension's options page, from the Site Control Center's menu.
    package static var openOptions: @MainActor (ExtensionHost, WKWebExtensionContext) async throws -> Void = { _, _ in }
    // Installing, updating, restoring and removing (ExtensionInstallFlow); `ExtensionHost` keeps the state.
    /// Restore one saved installation at launch.
    package static var begin: (ExtensionHost, _ path: String) -> Void = { _, _ in }
    package static var scheduleStoreUpdates: (ExtensionHost) -> Void = { _ in }
    /// Restart MV3 workers whose user agent or `chrome.userScripts` choice changed.
    package static var restartStaleWorkers: (ExtensionHost) -> Void = { _ in }
    package static var enablePath: @MainActor (ExtensionHost, _ path: String) async -> Void = { _, _ in }
    package static var removePath: (ExtensionHost, _ path: String) -> Void = { _, _ in }
    package static var chooseStoreInstall: (ExtensionHost) -> Void = { _ in }
    package static var chooseAndInstall: (ExtensionHost, _ updating: String?) -> Void = { _, _ in }
    /// The store page's "Add to Vane" message (ChromeWebStoreInstall).
    package static var storeInstallMessage: (WKScriptMessage, Tab) -> Void = { _, _ in }
    /// A runtime permission request's review; true when the user allowed it.
    package static var askAccess: (_ name: String?, _ what: [String]) -> Bool = { _, _ in false }
    /// `chrome.sidePanel`'s bridge request, if `url` is one; true when it was.
    package static var sidePanelRequest: (ExtensionHost, URL?, Tab?, TabStore?, WKWebExtensionContext) throws -> Bool = { _, _, _, _, _ in false }
    /// Puts a tab an extension just made at the index it asked for, where Today allows it.
    package static var placeTab: (ExtensionHost, Tab, _ index: Int, TabStore) -> Void = { _, _, _, _ in }
    /// `chrome.tabGroups`' bridge request (ExtensionTabGroupsRequests).
    package static var tabGroupsRequest: @MainActor (ExtensionHost, ExtensionDebuggerAPI.Request, ExtTab?, ExtWindow?, WKWebExtensionContext) async throws
        -> ExtensionBridgeReply = { _, _, _, _, _ in throw ExtensionHost.Failure("Unknown tab group request.") }
}
