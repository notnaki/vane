import Foundation
import LocalAuthentication
import Security
import VaneCore
import vane

/// Keychain maintenance: erasing an instance or a profile, and settling saves an
/// interruption left part way. Run from Erase Everything, profile removal and launch only.
extension Passwords {
    /// Erasing one instance must leave every other data directory's credentials alone.
    /// Enumerate metadata first, then delete exact owned references, including legacy tokens.
    @discardableResult package static func deleteEverything(dataDir: String? = Store.overrideDirectory,
                                 keychain: IntegrationTokens.Keychain = .system) -> Bool {
        return serialized {
            defer { invalidate() }
            guard deleteOwnedInternetPasswords(profileID: nil, dataDir: dataDir, keychain: keychain),
                  settlePendingInternetPasswords(profileID: nil, dataDir: dataDir, keychain: keychain, finish: false).complete
            else { return false }
            secretDidChange()
            let integrations = IntegrationTokens.deleteEverything(dataDir: dataDir, keychain: keychain)
            let ai = AIKeys.deleteEverything(namespace: dataDir.map { UserDefaults.suiteName(forDataDir: $0) }, delete: keychain.delete)
            let mirrors = deletePasswordMirrors(dataDir: dataDir, keychain: keychain)
            return integrations && ai && mirrors
        }
    }

    /// Only the production instance can own iCloud mirrors. Enumerate metadata in its
    /// data-protection Keychain and remove exact references, including legacy envelopes.
    private static func deletePasswordMirrors(dataDir: String?, keychain: IntegrationTokens.Keychain) -> Bool {
        guard dataDir == nil else { return true }
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true, kSecReturnPersistentRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        if let group = try? ICloudProvisioning.current().keychainGroup { query[kSecAttrAccessGroup as String] = group }
        var output: CFTypeRef?
        let status = keychain.copy(query as CFDictionary, &output)
        // Unentitled (local/dev) builds cannot reach, and so never wrote, a mirror.
        if status == errSecItemNotFound || status == errSecMissingEntitlement { return true }
        guard status == errSecSuccess, let items = output as? [[String: Any]] else { return false }
        let prefix = "io.github.notnaki.vane.icloud-secrets.v1."
        for item in items {
            guard let service = item[kSecAttrService as String] as? String, service.hasPrefix(prefix) else { continue }
            let parts = service.dropFirst(prefix.count).split(separator: ".", maxSplits: 2)
            guard parts.count >= 2, parts[1] == "passwords" else { continue }
            guard let reference = item[kSecValuePersistentRef as String] as? Data else { return false }
            var deletion: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                kSecValuePersistentRef as String: reference, kSecUseDataProtectionKeychain as String: true,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
            deletion[kSecAttrAccessGroup as String] = query[kSecAttrAccessGroup as String]
            let deleted = keychain.delete(deletion as CFDictionary)
            guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return false }
        }
        return true
    }

    package static func deleteAll(profileID: UUID, dataDir: String? = Store.overrideDirectory,
                          keychain: IntegrationTokens.Keychain = .system) {
        return serialized {
            defer { invalidate() }
            guard deleteOwnedInternetPasswords(profileID: profileID, dataDir: dataDir, keychain: keychain) else { return }
            if !settlePendingInternetPasswords(profileID: profileID, dataDir: dataDir, keychain: keychain, finish: false).complete {
                NSLog("[vane] Profile credentials could not all be erased")
            }
            secretDidChange()
            if !IntegrationTokens(profileID: profileID, dataDir: dataDir, keychain: keychain, lastUsed: [:]).deleteAll() {
                NSLog("[vane] Profile integration credentials could not be erased")
            }
        }
    }

    /// Saves an interruption left part way (see `KeychainReplace`): each one is finished if
    /// nothing else holds its login now, and removed otherwise. Run once at launch, for this
    /// data directory only.
    @discardableResult package static func settleInterruptedSaves(dataDir: String? = Store.overrideDirectory,
                                                         keychain: IntegrationTokens.Keychain = .system) -> Bool {
        return serialized {
            let passwords = settlePendingInternetPasswords(profileID: nil, dataDir: dataDir, keychain: keychain, finish: true)
            if passwords.finished > 0 { invalidate(); secretDidChange() }
            let tokens = IntegrationTokens.settlePending(dataDir: dataDir, keychain: keychain)
            let ai = AIKeys.settlePending(namespace: dataDir.map { UserDefaults.suiteName(forDataDir: $0) }, finish: true,
                operations: .init(add: keychain.add, update: keychain.update, delete: keychain.delete, copy: keychain.copy))
            return passwords.complete && tokens.complete && ai.complete
        }
    }

    private static func settlePendingInternetPasswords(profileID: UUID?, dataDir: String?,
                                                       keychain: IntegrationTokens.Keychain, finish: Bool) -> KeychainReplace.Settled {
        var query: [String: Any] = [kSecClass as String: kSecClassInternetPassword]
        let scope = profileID.flatMap { namespace(profileID: $0, dataDir: dataDir) }
        if let scope { query[kSecAttrSecurityDomain as String] = scope }
        return KeychainReplace.settle(query, finish: finish,
            operations: .init(add: keychain.add, update: keychain.update, delete: keychain.delete, copy: keychain.copy)) { item in
            let itemDomain = item[kSecAttrSecurityDomain as String] as? String
            return profileID != nil ? owns(scope: scope, itemDomain: itemDomain) : ownsInstance(dataDir: dataDir, itemDomain: itemDomain)
        }
    }

    static func ownsInstance(dataDir: String?, itemDomain: String?) -> Bool {
        let value = itemDomain ?? ""
        if let dataDir {
            let base = namespace(profileID: ProfileManager.defaultID, dataDir: dataDir)!
            if value == base { return true }
            guard value.hasPrefix(base + "-") else { return false }
            return UUID(uuidString: String(value.dropFirst(base.count + 1))) != nil
        }
        if value.isEmpty { return true }
        guard value.hasPrefix("vane-") else { return false }
        return UUID(uuidString: String(value.dropFirst(5))) != nil
    }

    private static func deleteOwnedInternetPasswords(profileID: UUID?, dataDir: String?,
                                                      keychain: IntegrationTokens.Keychain) -> Bool {
        var query: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrCreator as String: creator, kSecReturnAttributes as String: true,
            kSecReturnPersistentRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        let scope = profileID.flatMap { namespace(profileID: $0, dataDir: dataDir) }
        if let scope { query[kSecAttrSecurityDomain as String] = scope }
        var output: CFTypeRef?
        let status = keychain.copy(query as CFDictionary, &output)
        if status == errSecItemNotFound { return true }
        guard status == errSecSuccess, let items = output as? [[String: Any]] else {
            NSLog("[vane] Credentials could not be enumerated for deletion (status %d)", status)
            return false
        }
        for item in items {
            let itemDomain = item[kSecAttrSecurityDomain as String] as? String
            let owned = profileID != nil ? owns(scope: scope, itemDomain: itemDomain)
                : ownsInstance(dataDir: dataDir, itemDomain: itemDomain)
            guard owned else { continue }
            guard let reference = item[kSecValuePersistentRef as String] as? Data else { return false }
            let deleted = keychain.delete([kSecClass as String: kSecClassInternetPassword,
                kSecValuePersistentRef as String: reference] as CFDictionary)
            guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
                NSLog("[vane] Credential deletion failed (status %d)", deleted)
                return false
            }
        }
        return true
    }

    // MARK: iCloud mirror

    /// All Vane-owned instance credentials, including opaque profile contexts imported
    /// before the profile category is enabled. The incognito and integration namespaces
    /// never enter this mirror. Read on the existing serial password lane.
    package static func iCloudSnapshot(admission: () throws -> Void = {}) throws -> [ICloudSecretTypes.Identity: Data] {
        try serialized {
            try admission()
            var output: CFTypeRef?
            let context = LAContext()
            context.interactionNotAllowed = true
            let query: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
                kSecAttrCreator as String: creator, kSecAttrSynchronizable as String: false,
                kSecReturnAttributes as String: true, kSecReturnPersistentRef as String: true,
                kSecUseAuthenticationContext as String: context,
                kSecMatchLimit as String: kSecMatchLimitAll]
            let status = SecItemCopyMatching(query as CFDictionary, &output)
            if status == errSecItemNotFound { return [:] }
            guard status == errSecSuccess else { throw Failure(status: status) }
            guard let items = output as? [[String: Any]], items.count <= 20_000 else { throw Failure(status: errSecDecode) }
            let dataDir = Store.overrideDirectory
            let base = dataDir.map { namespace(profileID: ProfileManager.defaultID, dataDir: $0)! } ?? "vane"
            var result: [ICloudSecretTypes.Identity: Data] = [:]
            for item in items {
                let itemDomain = item[kSecAttrSecurityDomain as String] as? String
                guard ownsInstance(dataDir: dataDir, itemDomain: itemDomain) else { continue }
                let profileID: UUID
                if owns(scope: namespace(profileID: ProfileManager.defaultID, dataDir: dataDir), itemDomain: itemDomain) {
                    profileID = ProfileManager.defaultID
                } else {
                    guard let itemDomain, itemDomain.hasPrefix(base + "-"),
                          let parsed = UUID(uuidString: String(itemDomain.dropFirst(base.count + 1))) else { continue }
                    profileID = parsed
                }
                guard profileID != Profile.incognito.id else { continue }
                guard let origin = PasswordOrigin(attributes: item),
                      let ref = item[kSecValuePersistentRef as String] as? Data else { throw Failure(status: errSecDecode) }
                guard origin != PasswordOrigin.gitHubIntegrationLegacy else { continue }
                try admission()
                var secret: CFTypeRef?
                let read = SecItemCopyMatching([kSecClass as String: kSecClassInternetPassword,
                    kSecValuePersistentRef as String: ref, kSecReturnData as String: true,
                    kSecUseAuthenticationContext as String: context] as CFDictionary, &secret)
                guard read == errSecSuccess else { throw Failure(status: read) }
                guard let bytes = secret as? Data, String(data: bytes, encoding: .utf8) != nil else { throw Failure(status: errSecDecode) }
                result[.password(profileID: profileID, origin: origin.url.absoluteString,
                                 account: item[kSecAttrAccount as String] as? String ?? "")] = bytes
            }
            return result
        }
    }
}
