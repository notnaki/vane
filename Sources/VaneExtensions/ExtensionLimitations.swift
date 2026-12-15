import Foundation
import WebKit
import vane

extension ExtensionDiagnostics {
    /// What an extension's manifest asks for that this WebKit or Vane lacks or only partly provides.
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
        if required.contains("downloads") {
            issues.append("downloads: Vane saves into its own download list. onDeterminingFilename never fires, a name clash never asks, and nothing is flagged as dangerous.")
        }
        for (permission, note) in [
            ("bookmarks", "Nested folders and ordering are local to this profile’s extension APIs. Vane’s manager lists folders flat. The Bookmarks bar stays empty; each web address is bookmarked once."),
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
        if ExtensionWorkerIdentity.identity(of: ext) != nil,
           let resources = manifest["web_accessible_resources"] as? [[String: Any]],
           resources.contains(where: { ($0["matches"] as? [String])?.contains(where: ExtensionWorkerIdentity.chromeExtensionMatch) == true }) {
            issues.append("web_accessible_resources: WebKit cannot share resources with the listed Chrome extension origins. File access from supported website patterns is unchanged.")
        }
        if mv3, manifest["declarative_net_request"] != nil {
            issues.append("declarativeNetRequest: WebKit can toggle entire static rulesets. Changing individual static rules is unavailable. Dynamic and session rules targeting only object, CSP report, WebTransport or WebBundle requests are skipped.")
        }
        if let overrides = manifest["chrome_url_overrides"] as? [String: Any] {
            if overrides["newtab"] is String {
                issues.append("chrome_url_overrides: This extension supplies the page shown by New Tab in regular windows.")
            }
            if overrides.keys.contains(where: { $0 != "newtab" }) {
                issues.append("chrome_url_overrides: " + notProvided + "replacement history or bookmark pages.")
            }
        }
        for (key, detail) in [
            ("omnibox", "extension search keywords"),
            ("oauth2", "Chrome identity integration")
        ] where manifest[key] != nil && !(key == "omnibox" && ExtensionOmniboxAPI.keyword(manifest) != nil) {
            issues.append("\(key): \(notProvided)\(detail).")
        }
        return issues
    }
}
