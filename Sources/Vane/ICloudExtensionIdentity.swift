import Foundation
import WebKit
import VaneCore

/// Portable package identity is independent of a Mac's existing WebKit runtime ID.
package enum ICloudExtensionIdentity {
    package static func portableID(_ record: ExtensionCodeStore.Record, profile: UUID) -> String {
        if let safari = record.safari {
            return ICloudIdentity.uuid("safari/" + profile.uuidString.lowercased() + safari.key).uuidString.lowercased()
        }
        if let storeID = record.store?.id ?? record.iCloudStoreID {
            return ICloudIdentity.uuid("chrome-store/" + profile.uuidString.lowercased() + storeID).uuidString.lowercased()
        }
        return (record.iCloudIdentity ?? record.identity).lowercased()
    }
}

extension ExtensionCodeStore {
    /// The installations as iCloud sees them, one for each identity: an extension added from the
    /// Web Store here stands for the copy another Mac sent too. Two rows with one identity would
    /// stop every sync.
    package func portableRecords() throws -> [String: Record] {
        let all = try records()
        let own = Set(all.values.compactMap { $0.store?.id })
        return all.filter { entry in
            guard entry.value.store == nil, let id = entry.value.iCloudStoreID else { return true }
            return !own.contains(id)
        }
    }
}

package struct ICloudExtensionNamespace: Codable, Hashable, Sendable {
    package var profileID: UUID
    package var extensionID: String
    package init(profileID: UUID, extensionID: String) { self.profileID = profileID; self.extensionID = extensionID }
    package var key: String { profileID.uuidString.lowercased() + "/" + extensionID }
    package func validate() throws {
        guard profileID != Profile.incognito.id, UUID(uuidString: extensionID) != nil,
              extensionID == extensionID.lowercased() else {
            throw ICloudFailure.invalid("Extension sync data has an invalid profile or installation identity.")
        }
    }
}

package struct ICloudExtensionInstallation: Sendable {
    package var namespace: ICloudExtensionNamespace
    package var installationID: String
    package init(namespace: ICloudExtensionNamespace, installationID: String) {
        self.namespace = namespace; self.installationID = installationID
    }
}

/// A lease never creates a host or grants access. Its owner supplies the accepted
/// installation/context generation check; each native enqueue rechecks that lease.
@MainActor package final class ICloudExtensionStorageLease {
    package let namespace: ICloudExtensionNamespace
    package let installationID: String
    package let context: WKWebExtensionContext
    private let ownerCheck: @MainActor () throws -> Void
    private var revoked = false
    private var observers: [UUID: @MainActor () -> Void] = [:]
    init(namespace: ICloudExtensionNamespace, installationID: String, context: WKWebExtensionContext,
         check: @escaping @MainActor () throws -> Void) {
        self.namespace = namespace; self.installationID = installationID
        self.context = context; ownerCheck = check
    }
    package func check() throws {
        try ICloudApplyContext.check()
        try namespace.validate()
        guard !revoked, context.isLoaded,
              context.hasPermission(WKWebExtension.Permission(rawValue: "storage")) else { throw CancellationError() }
        try ownerCheck()
    }
    package var isRevoked: Bool { revoked }
    package func observeRevocation(_ callback: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID(); observers[id] = callback
        if revoked { callback() }
        return id
    }
    package func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    package func revoke() {
        guard !revoked else { return }
        revoked = true
        let callbacks = Array(observers.values); observers = [:]
        for callback in callbacks { callback() }
    }
}
