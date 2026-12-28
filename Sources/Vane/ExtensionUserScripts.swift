import AppKit
import WebKit

/// `chrome.userScripts` for system WebKit, which has none: the extension's registered
/// scripts become `WKUserScript`s on every tab of the profile, in a content world of the
/// extension's own (`USER_SCRIPT`, one per `worldId`) or the page's (`MAIN`). As in Chrome
/// 138, the user turns it on per extension ("Allow User Scripts" on the Extensions page);
/// until then the namespace is not there. A script runs only where its patterns and globs
/// match and the extension has been granted the site.
// ponytail: no messaging from a user script world (`configureWorld({messaging: true})` fails)
// and a world's `csp` is kept but not applied: WebKit has no per-world policy. `execute`
// runs in the top frame only and does not wait for a returned promise.
@MainActor package enum ExtensionUserScriptsAPI {
    package nonisolated static let permission = "userScripts"
    package nonisolated static let flag = "globalThis[Symbol.for('vane.userScripts')] = true;"
    package nonisolated static let allowedKey = "extensionUserScriptsAllowed"
    package nonisolated static let storeKey = "extensionUserScripts"

    /// Pages share one user content controller, so the flag goes by the page's extension host.
    nonisolated static func pageFlag(hosts: Set<String>) -> String {
        let list = (try? JSONSerialization.data(withJSONObject: hosts.sorted())).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return "if (\(list).includes(location.host)) " + flag
    }

    /// Either list may hold it: Chrome's toggle shows for both.
    package nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        manifest["manifest_version"] as? Int == 3
            && ((manifest["permissions"] as? [String] ?? []) + (manifest["optional_permissions"] as? [String] ?? [])).contains(permission)
    }

    package nonisolated static func isAllowed(path: String, profileID: UUID) -> Bool {
        UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(allowedKey, profileID))?.contains(path) == true
    }
    // The rest (sources, guards, `chrome.userScripts`' script) is in VaneExtensions' ExtensionUserScriptSources.swift.
}

/// One profile's registered user scripts and world settings, by installation, and the
/// `WKUserScript`s they make on its tabs.
@MainActor package final class ExtensionUserScripts {
    package let profileID: UUID
    package var installed: [WKUserScript] = []
    package var signature = ""

    init(profileID: UUID) { self.profileID = profileID }

    private var storeKey: String { ProfileManager.defaultsKey(ExtensionUserScriptsAPI.storeKey, profileID) }

    /// `{scripts: [...], worlds: [...]}` as saved for an installation.
    package func saved(_ path: String) -> (scripts: [[String: Any]], worlds: [[String: Any]]) {
        guard let data = UserDefaults.vane.dictionary(forKey: storeKey)?[path] as? Data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], []) }
        return (object["scripts"] as? [[String: Any]] ?? [], object["worlds"] as? [[String: Any]] ?? [])
    }

    package func save(_ path: String, scripts: [[String: Any]], worlds: [[String: Any]]) throws {
        try store(path, scripts: scripts, worlds: worlds)
        apply()
    }

    /// An update from iCloud drops the scripts the extension registered, as any other does: it
    /// registers them again. Also in a profile that is not open.
    package static func updated(_ path: String, profileID: UUID) throws {
        let running = ExtensionHost.running(for: profileID)?.userScripts
        let own = running ?? ExtensionUserScripts(profileID: profileID), kept = own.saved(path)
        guard !kept.scripts.isEmpty else { return }
        try own.store(path, scripts: [], worlds: kept.worlds)
        running?.apply()
    }

    private func store(_ path: String, scripts: [[String: Any]], worlds: [[String: Any]]) throws {
        var all = UserDefaults.vane.dictionary(forKey: storeKey) ?? [:]
        all[path] = try JSONSerialization.data(withJSONObject: ["scripts": scripts, "worlds": worlds], options: [.sortedKeys])
        UserDefaults.vane.set(all, forKey: storeKey)
    }

    package static func world(runtimeID: String, script: [String: Any]) -> WKContentWorld {
        guard script["world"] as? String != "MAIN" else { return .page }
        let id = (script["worldId"] as? String).map { "." + $0 } ?? ""
        return .world(name: "vane.userScripts." + runtimeID + id)
    }

    /// Every controller `install(on:)` saw, whether its page is in a tab, a stashed Space or
    /// a prepared first page, so a revoked script leaves all of them.
    package let controllers = NSHashTable<WKUserContentController>.weakObjects()

    /// The scripts of every running extension the user allowed, on every tab's controller.
    /// New pages get them; a page already loaded keeps what it had, as in Chrome.
    // ponytail: added after the blocker's scriptlets on an existing tab, before them on a new one.
    /// VaneExtensions builds them (`ExtensionUserScriptSources.swift`).
    package func apply() { ExtensionContentHooks.applyUserScripts(self) }

    /// A new tab's controller gets the scripts as they stand.
    func install(on controller: WKUserContentController) {
        controllers.add(controller)
        installed.forEach(controller.addUserScript)
    }
}
