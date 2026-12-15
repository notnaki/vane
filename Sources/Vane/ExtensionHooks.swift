// Hooks the VaneExtensions module fills (`ExtensionHooks.install()`); see docs/agents/modules.md.
import AppKit
import SwiftUI
import WebKit

/// Each runs on an extension API call, an extension load or unload, a web view's creation,
/// a permission or sign-in question, or a user action; never per frame.
@MainActor package enum ExtensionHooks {
    // The Chromium API stand-ins (ExtensionChromiumGaps and the APIs it answers).
    package static var restoreSettings: (_ profileID: UUID) -> Void = { _ in }
    package static var configure: (WKWebViewConfiguration) -> Void = { _ in }
    package static var loaded: (ExtensionHost, WKWebExtensionContext) -> Void = { _, _ in }
    package static var unloaded: (ExtensionHost, WKWebExtensionContext) -> Void = { _, _ in }
    package static var removed: (_ runtimeID: String, _ profileID: UUID) -> Void = { _, _ in }
    package static var safariPageFlag: (_ hosts: Set<String>) -> String = { _ in "" }
    package static var isWebKitRepair: (_ url: URL, _ base: URL) -> Bool = { _, _ in false }
    /// The bridge's reply to a stand-in's request, or nil when `url` is not one.
    package static var answer: @MainActor (ExtensionHost, URL?, ExtTab?, WKWebExtensionContext) async -> String? = { _, _, _, _ in nil }
    package static var webPageScript: (_ extensions: [(id: String, manifest: [String: Any])]) -> String? = { _ in nil }
    package static var minimumFontSize: (_ profileID: UUID) -> Int = { _ in 0 }
    package static var proxySignIn: @MainActor (URLAuthenticationChallenge, _ profileID: UUID, _ url: URL?) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?)? = { _, _, _ in nil }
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
    // `chrome.debugger`'s commands (ExtensionDebuggerCommands); the sessions stay in `vane`.
    package static var debuggerRequest: @MainActor (ExtensionDebugger, ExtensionDebuggerAPI.Request, ExtTab?, WKWebExtensionContext) async throws
        -> ExtensionBridgeReply = { _, _, _, _ in throw ExtensionHost.Failure("Unknown bridge request.") }
}
