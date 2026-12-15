import Foundation
import WebKit

/// Folder validation and host limitations, independent of installation consent.
@MainActor package enum ExtensionDiagnostics {
    static let unsupportedAPIs: Set<String> = [
        "browser.runtime.sendNativeMessage", "browser.runtime.connectNative"
    ]
    static let unsupportedPermissions: Set<String> = ["nativeMessaging"]
    nonisolated static let unrecognized = "this WebKit version does not recognize this capability."
    nonisolated static let notProvided = "Vane does not provide "

    /// Whether a limitation line means a feature is missing, not partly supported (issue #746).
    // ponytail: limitations persist as plain strings, so the check shares their wording.
    nonisolated static func isUnsupported(_ limitation: String) -> Bool {
        limitation.contains(unrecognized) || limitation.contains(notProvided)
    }

    package static func limitations(_ manifest: [String: Any], extension ext: WKWebExtension) -> [String] {
        let recognized = Set(ext.requestedPermissions.union(ext.optionalPermissions).map(\.rawValue))
        let declared = Set(((manifest["permissions"] as? [String] ?? [])
                            + (manifest["optional_permissions"] as? [String] ?? []))
            .filter { !$0.contains("://") && $0 != "<all_urls>" })
        // Vane supplies `sidePanel` and `identity` itself; see ExtensionSidePanel.swift, ExtensionIdentity.swift.
        // Vane supplies part of `idle`, `management` and `offscreen`; see ExtensionChromiumGaps.swift.
        let missing = declared.subtracting(recognized)
        // `idle`'s stand-in needs it as a required permission; `getSelf` needs none.
        // The stand-ins are MV3-only, so MV2 extensions still hear these are unrecognized.
        let mv3 = manifest["manifest_version"] as? Int == 3
        let required = mv3 ? Set(manifest["permissions"] as? [String] ?? []) : []
        var issues = missing.subtracting([ExtensionSidePanelAPI.permission, ExtensionIdentityAPI.permission, ExtensionDebuggerAPI.permission]
                                          + (mv3 ? ["management", "clipboardRead", ExtensionUserScriptsAPI.permission, ExtensionTabGroupsAPI.permission] : []))
            .subtracting(ExtensionAccess.vaneProvided(by: manifest)).subtracting(required.intersection(["offscreen"])).sorted().map {
            "\($0): \(unrecognized)"
        }
        if mv3, missing.contains("clipboardRead") {
            issues.append("clipboardRead: macOS asks you to confirm each paste, as in Safari.")
        }
        if mv3, missing.contains("management") {
            issues.append(required.contains("management")
                ? "management: Vane lists, turns off and removes extensions, asking you first as Chrome does. App functions fail: Vane has no apps."
                : "management: in optional_permissions Vane answers getSelf, uninstallSelf and getPermissionWarningsByManifest only.")
        }
        if missing.contains("offscreen"), required.contains("offscreen") {
            issues.append("offscreen: Vane runs the document hidden until the extension closes it or reloads; one kept only for AUDIO_PLAYBACK closes after 30 silent seconds, as in Chrome; USER_MEDIA, DISPLAY_MEDIA and GEOLOCATION reasons are accepted, but those requests are denied in the hidden document.")
        }
        if mv3, declared.contains(ExtensionUserScriptsAPI.permission) {
            issues.append("userScripts: off until you turn on Allow User Scripts for this extension. Scripts cannot message the extension, a world's CSP is not applied, and execute runs in the top frame only.")
        }
        if manifest["devtools_page"] != nil {
            issues.append("devtools_page: panels are tabs in Web Inspector (View → Developer → Show Web Inspector). They can read only sites this extension has access to. Element and source sidebars, network.getHAR, request events and openResource are unavailable.")
        }
        if declared.contains(ExtensionSidePanelAPI.permission) {
            issues.append("sidePanel: Vane docks the panel beside the page. Its options last until the extension reloads; panel events are unavailable.")
        }
        if declared.contains(ExtensionDebuggerAPI.permission) {
            issues.append("debugger: Vane answers part of the DevTools protocol for the tab on screen: Runtime.evaluate, Page.captureScreenshot, mouse, key and text input, Page.navigate and Page.reload. Console, network and dialog events are not sent, and other commands fail.")
        }
        if ExtensionIdentityAPI.declared(manifest) {
            issues.append("identity: Vane runs web sign-in (launchWebAuthFlow) in its own window. Vane has no browser account, so getAuthToken answers that the user is not signed in.")
        } else if declared.contains(ExtensionIdentityAPI.permission) {
            // WebKit cannot grant a permission it does not know, so there is no grant to honour.
            issues.append("identity: " + notProvided + "web sign-in for identity in optional_permissions; only required permissions get it.")
        }
        if required.contains(ExtensionDownloadsAPI.permission) {
            issues.append("downloads: Vane saves into its own download list. onDeterminingFilename never fires, a name clash never asks, and nothing is flagged as dangerous.")
        }
        for (permission, note) in [
            ("bookmarks", "Vane keeps one level of folders, under Other bookmarks; the Bookmarks bar stays empty. Each web address is bookmarked once, and bookmarks keep the order they were added in."),
            ("history", "every visit counts as a link, and history removed by an extension stays in local recovery points."),
            ("sessions", "only tabs closed since Vane started are listed; other devices are not."),
            ("browsingData", "saved passwords and form data are never cleared, and history removed by an extension stays in local recovery points. Site storage is cleared only for all time; a removal limited by time leaves it alone. Sites named in origins lose their cookies and caches whatever their age; excludeOrigins with a time limit clears nothing."),
            ("proxy", "private windows belong to no profile, so they keep macOS's proxy settings.")
        ] where required.contains(permission) { issues.append("\(permission): \(note)") }
        if ExtensionTabGroupsAPI.declared(manifest) {
            issues.append("tabGroups: Vane's groups are folders in Today. Pinned tabs and Favourites cannot be grouped, tabs stay in their own window, colours are kept but not shown, and extensions change only the folders extensions made.")
        }
        for permission in declared.intersection(unsupportedPermissions).sorted() {
            issues.append("\(permission): " + notProvided + (permission == "nativeMessaging"
                ? "connections to native messaging hosts." : "extension items in page menus."))
        }
        if ext.errors.contains(where: isPartialExternallyConnectable) {
            issues.append("externally_connectable: WebKit skips website patterns it does not support; pages matching only those, or every website when none remain, cannot message this extension.")
        }
        if declared.contains("webRequestBlocking") {
            issues.append("webRequestBlocking: system WebKit cannot cancel or redirect requests or change headers through webRequest. MV2 background pages, actions and content scripts can run. uBlock Origin can use Vane’s partial static-filter compatibility; dynamic request decisions remain unavailable.")
        }
        if ext.displayName == "uBlock Origin", ext.manifestVersion == 2 {
            issues.append("privacy: Vane exposes explicit unsupported-setting errors so uBlock’s Chromium adapter can finish starting. Its privacy switches cannot change Vane’s browser settings.")
            issues.append("webNavigation.onCreatedNavigationTarget: Vane derives tab-level target events from known openers. Source frame and process identifiers are unavailable.")
        }
        for (key, detail) in [
            ("chrome_url_overrides", "replacement browser pages"),
            ("omnibox", "extension search keywords"),
            ("oauth2", "Chrome identity integration")
        ] where manifest[key] != nil && !(key == "omnibox" && ExtensionOmniboxAPI.keyword(manifest) != nil) {
            issues.append("\(key): \(notProvided)\(detail).")
        }
        return issues
    }

    /// Successful background completion is required separately. A running page's
    /// script diagnostics stay visible without turning activation into a race.
    static func blockingErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        displayErrors(errors, manifest: manifest).filter { !isRuntimeDiagnostic($0) && !isPartialExternallyConnectable($0) }
    }

    /// WebKit skips each unsupported `externally_connectable` pattern (such as a wildcard on
    /// a public suffix like `*.vercel.app`) and keeps the rest; Chrome ignores them too.
    /// Only those websites lose messaging, so this is a limitation, not an install failure.
    static func isPartialExternallyConnectable(_ error: any Error) -> Bool {
        let value = error as NSError
        return value.domain == WKWebExtension.errorDomain && value.code == WKWebExtension.Error.invalidManifestEntry.rawValue
            && value.localizedDescription.contains("`externally_connectable`")
    }

    static func runtimeErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        displayErrors(errors, manifest: manifest).filter { isRuntimeDiagnostic($0) }
    }

    private static func isRuntimeDiagnostic(_ error: any Error) -> Bool {
        let value = error as NSError
        // WebKit distinguishes ScriptExecutionError (7) from a failed
        // background load (6); the public SDK does not yet name code 7.
        // This excludes only reported runtime diagnostics, never errors
        // delivered by the required background-completion callback.
        return value.domain == WKWebExtensionContext.errorDomain && value.code == 7
    }

    /// Absent optional description metadata alone does not need attention.
    static func displayErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        errors.filter { error in
            let value = error as NSError
            return !(manifest["description"] == nil && value.domain == WKWebExtension.errorDomain
                && value.code == WKWebExtension.Error.invalidManifestEntry.rawValue
                && value.localizedDescription.contains("`description`"))
        }
    }

    /// WebKit can parse a manifest while deferring resource errors until first use.
    /// Check executable/UI/ruleset entry points now, before any context can run.
    package static func validateResources(_ manifest: [String: Any], in folder: URL) throws {
        var resources: [(String, String, Bool)] = []
        func single(_ value: Any?, _ key: String, pageURL: Bool = false, allowEmpty: Bool = false) {
            if let path = value as? String, !allowEmpty || !path.isEmpty { resources.append((key, path, pageURL)) }
        }
        func list(_ value: Any?, _ key: String) {
            for path in value as? [String] ?? [] { resources.append((key, path, false)) }
        }
        if let background = manifest["background"] as? [String: Any] {
            single(background["service_worker"], "background.service_worker")
            single(background["page"], "background.page", pageURL: true)
            list(background["scripts"], "background.scripts")
        }
        for script in manifest["content_scripts"] as? [[String: Any]] ?? [] {
            list(script["js"], "content_scripts.js")
            list(script["css"], "content_scripts.css")
        }
        for key in ["action", "browser_action", "page_action"] {
            if let action = manifest[key] as? [String: Any] { single(action["default_popup"], "\(key).default_popup", pageURL: true, allowEmpty: true) }
        }
        single(manifest["options_page"], "options_page", pageURL: true)
        single((manifest["options_ui"] as? [String: Any])?["page"], "options_ui.page", pageURL: true)
        if let dnr = manifest["declarative_net_request"] as? [String: Any] {
            for rule in dnr["rule_resources"] as? [[String: Any]] ?? [] { single(rule["path"], "declarative_net_request.rule_resources.path") }
        }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for (key, path, pageURL) in resources {
            var resourcePath = path
            if pageURL {
                guard let components = URLComponents(string: path), components.scheme == nil, components.host == nil else {
                    throw ExtensionHost.Failure("\(key): “\(path)” must be a URL inside the extension folder.")
                }
                resourcePath = components.path
                if resourcePath.hasPrefix("/") { resourcePath.removeFirst() }
            }
            let resource = folder.appendingPathComponent(resourcePath).resolvingSymlinksInPath().standardizedFileURL
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resource.path, isDirectory: &directory), !directory.boolValue,
                  FileManager.default.isReadableFile(atPath: resource.path) else {
                throw ExtensionHost.Failure("\(key): “\(path)” is missing or unreadable. Restore that file or fix manifest.json, then retry.")
            }
            guard !path.isEmpty, resource.path.hasPrefix(root) else {
                throw ExtensionHost.Failure("\(key): “\(path)” must point to a file inside the extension folder. Fix manifest.json and retry.")
            }
        }
    }

    package static func describe(_ errors: [any Error]) -> String {
        var seen: Set<String> = []
        return errors.flatMap { details($0, depth: 0) }.filter { seen.insert($0).inserted }.joined(separator: "\n")
    }

    private static func details(_ error: any Error, depth: Int) -> [String] {
        if error is ExtensionHost.Failure { return [error.localizedDescription] }
        let error = error as NSError
        var result = ["\(error.localizedDescription) [\(error.domain):\(error.code)]"]
        if let reason = error.localizedFailureReason { result.append(reason) }
        if let recovery = error.localizedRecoverySuggestion { result.append(recovery) }
        if depth < 3, let underlying = error.userInfo[NSUnderlyingErrorKey] as? any Error {
            result += details(underlying, depth: depth + 1)
        }
        return result
    }
}
