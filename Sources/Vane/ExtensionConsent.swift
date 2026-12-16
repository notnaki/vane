import AppKit
import WebKit

/// The reviewed manifest access, independently of WebKit's session/runtime grants.
/// Exact pattern comparisons deliberately err toward another review rather than silently
/// treating a wider host or path wildcard as already approved.
package struct ExtensionAccess: Codable, Equatable, Sendable {
    package let permissions: Set<String>
    package let sites: Set<String>

    /// Permissions Vane provides itself. WebKit's `requestedPermissions` never lists them, so the
    /// review, the upgrade of records from before Vane provided one, and diagnostics read this list.
    package nonisolated static let vaneProvided: Set<String> = [
        "debugger", "management", "downloads", "downloads.open", "notifications", "tabGroups", "userScripts",
        "contentSettings", "privacy", "proxy", "fontSettings", "system.cpu", "system.memory", "system.storage",
        "system.display", "power", "idle", "tts", "ttsEngine",
        "bookmarks", "history", "topSites", "sessions", "browsingData", "search", "pageCapture", "identity", "offscreen"
    ]

    /// The required ones a manifest declares. The stand-ins are MV3-only; `debugger` was always listed.
    package nonisolated static func vaneProvided(by manifest: [String: Any]) -> Set<String> {
        let required = Set(manifest["permissions"] as? [String] ?? []).intersection(vaneProvided)
        return manifest["manifest_version"] as? Int == 3 ? required : required.intersection([ExtensionDebuggerAPI.permission])
    }

    @MainActor package init(_ ext: WKWebExtension) {
        permissions = Set(ext.requestedPermissions.map(\.rawValue)).union(Self.vaneProvided(by: ext.manifest))
        sites = Set(ext.requestedPermissionMatchPatterns.union(ext.allRequestedMatchPatterns).map(\.string))
    }

    package init(permissions: Set<String>, sites: Set<String>) {
        self.permissions = permissions
        self.sites = sites
    }

    /// Permissions Vane answered before the review named them (main before the Chrome API
    /// bundle). An extension already using them gains nothing new, so they need no second review.
    package nonisolated static let answeredBeforeReview: Set<String> = ["downloads", "downloads.open", "notifications", "tabGroups", "idle", "identity", "offscreen"]

    /// `previous` as if it had named what Vane already answered for the accepted manifest's
    /// `declared` permissions. Only those: an update that newly asks for one is still reviewed.
    package static func grandfathered(_ previous: Self?, declared: Set<String>) -> Self? {
        previous.map { Self(permissions: $0.permissions.union(declared.intersection(answeredBeforeReview)), sites: $0.sites) }
    }

    package func additions(over previous: Self) -> Self {
        Self(permissions: permissions.subtracting(previous.permissions),
             sites: sites.subtracting(previous.sites))
    }

    package var isEmpty: Bool { permissions.isEmpty && sites.isEmpty }
}

@MainActor package enum ExtensionConsent {
    package nonisolated static let baseKey = "extensionConsent.v1"

    package static func saved(for folder: URL, profileID: UUID,
                      in defaults: UserDefaults = .vane) -> ExtensionAccess? {
        let records = defaults.dictionary(forKey: ProfileManager.defaultsKey(baseKey, profileID))
        guard let data = records?[folder.resolvingSymlinksInPath().path] as? Data else { return nil }
        return try? JSONDecoder().decode(ExtensionAccess.self, from: data)
    }

    package static func save(_ access: ExtensionAccess, for folder: URL, profileID: UUID,
                     in defaults: UserDefaults = .vane) throws {
        let data = try JSONEncoder().encode(access)
        let key = ProfileManager.defaultsKey(baseKey, profileID)
        var records = defaults.dictionary(forKey: key) ?? [:]
        records[folder.resolvingSymlinksInPath().path] = data
        defaults.set(records, forKey: key)
    }

    package static func remove(for folder: URL, profileID: UUID, in defaults: UserDefaults = .vane) {
        let key = ProfileManager.defaultsKey(baseKey, profileID)
        var records = defaults.dictionary(forKey: key) ?? [:]
        records.removeValue(forKey: folder.resolvingSymlinksInPath().path)
        if records.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(records, forKey: key) }
    }
}
