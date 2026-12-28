import CryptoKit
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
            // First: were what this Mac last saw of iCloud left and its own copies gone, sync would
            // read those as deleted and take them from every other Mac.
            let mirrors = deletePasswordMirrors(dataDir: dataDir, keychain: keychain)
            guard deleteOwnedInternetPasswords(profileID: nil, dataDir: dataDir, keychain: keychain),
                  settlePendingInternetPasswords(profileID: nil, dataDir: dataDir, keychain: keychain, finish: false).complete
            else { return false }
            secretDidChange()
            let integrations = IntegrationTokens.deleteEverything(dataDir: dataDir, keychain: keychain)
            let ai = AIKeys.deleteEverything(namespace: dataDir.map { UserDefaults.suiteName(forDataDir: $0) }, delete: keychain.delete)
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
        var fenced = false
        func isBaseline(_ item: [String: Any]) -> Bool { (item[kSecAttrService as String] as? String)?.contains(".baseline.") == true }
        for item in items.filter({ isBaseline($0) }) + items.filter({ !isBaseline($0) }) {
            guard let service = item[kSecAttrService as String] as? String, service.hasPrefix(prefix) else { continue }
            let parts = service.dropFirst(prefix.count).split(separator: ".", maxSplits: 2)
            guard parts.count >= 2, parts.last != "reset-control" else { continue }
            // What this Mac last saw of synced API keys goes too: the keys missing here would read
            // as deleted once sync is on again, and go from every other Mac.
            let baseline = parts.count == 3 && parts[2].hasPrefix("baseline.")
            guard parts[1] == "passwords" || baseline else { continue }
            if !baseline, !fenced {
                // As when iCloud data is removed in Settings (`ICloudSecrets.removeCloudData`): the
                // other Macs are told, or they would take their logins for synced ever after.
                let marker = ICloudSecrets.ResetMarker(id: UUID())
                guard let data = try? JSONEncoder().encode(marker) else { return false }
                var control: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "\(prefix)\(parts[0]).passwords.reset-control",
                    kSecAttrAccount as String: marker.id.uuidString, kSecUseDataProtectionKeychain as String: true,
                    kSecAttrSynchronizable as String: true, kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
                control[kSecAttrAccessGroup as String] = query[kSecAttrAccessGroup as String]
                guard keychain.add(control as CFDictionary, nil) == errSecSuccess else { return false }
                fenced = true
            }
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
            // Stamp after settling, so a save an older version left part way is stamped too.
            if passwords.complete, !stampSeals(dataDir: dataDir, keychain: keychain) {
                NSLog("[vane] Saved logins could not all be sealed yet; retrying at next launch")
            }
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

    /// The one-time trust on first use for `PasswordSeal`: every item
    /// with Vane's creator code in this data directory's namespaces (every profile) gets a seal
    /// over what it holds now, then `PasswordSeal.enforced` turns on. Only the seal attribute
    /// is updated: the item's secret and access list stay as they are (an attribute update
    /// keeps the access list; see `replace`), and nothing is deleted.
    ///
    /// Idempotent and crash-safe: an item that already carries a valid seal is skipped, and
    /// the key is stored and the flag set only after the whole pass, so an interrupted pass
    /// simply runs again with a new key (once the key exists, the pass never runs again; see
    /// `PasswordSeal.enforced`). A locked keychain, a cancelled prompt, or an owned item whose
    /// secret the user refused to Vane leaves the pass open for the next launch: enforcing
    /// then would hide that login. (An item whose secret isn't UTF-8 was never written by
    /// Vane and stays unsealed.) Runs at launch, and before the first iCloud snapshot. Only
    /// for this process's own data directory, whose defaults hold the flag.
    @discardableResult package static func stampSeals(dataDir: String? = Store.overrideDirectory,
                                                      keychain: IntegrationTokens.Keychain = .system) -> Bool {
        serialized {
            guard dataDir == Store.overrideDirectory else { return true }
            // The key can be gone with every login it sealed: macOS replaced the login keychain.
            // Then this pass finds nothing to trust, and makes the new key saving needs.
            PasswordSeal.recheck()
            let replaced = PasswordSeal.enforced
            if replaced, PasswordSeal.keyExists() || PasswordSeal.key() != nil { return true }
            // No key exists yet (it would enforce), so this pass makes it. Tests supply one.
            let existing = PasswordSeal.key()
            let key = existing ?? SymmetricKey(size: .bits256)
            var output: CFTypeRef?
            let status = keychain.copy([kSecClass as String: kSecClassInternetPassword,
                kSecAttrCreator as String: creator, kSecAttrSynchronizable as String: false,
                kSecReturnAttributes as String: true, kSecReturnPersistentRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll] as CFDictionary, &output)
            guard status == errSecSuccess || status == errSecItemNotFound else { return false }
            guard status == errSecItemNotFound || output is [[String: Any]] else { return false }
            var stamped = 0, unread = 0
            for item in output as? [[String: Any]] ?? [] {
                let itemDomain = item[kSecAttrSecurityDomain as String] as? String
                guard ownsInstance(dataDir: dataDir, itemDomain: itemDomain),
                      let origin = PasswordOrigin(attributes: item), origin != PasswordOrigin.gitHubIntegrationLegacy
                else { continue }
                if replaced { return true }     // sealed with the lost key or not at all: never trusted again
                guard let ref = item[kSecValuePersistentRef as String] as? Data else { return false }
                var secret: CFTypeRef?
                let read = keychain.copy([kSecClass as String: kSecClassInternetPassword,
                    kSecValuePersistentRef as String: ref, kSecReturnData as String: true] as CFDictionary, &secret)
                if read == errSecItemNotFound { continue }
                if read == errSecAuthFailed { unread += 1; continue }
                guard read == errSecSuccess else { return false }
                // Vane only ever writes UTF-8, so such an item is not a login it saved: left
                // unsealed rather than holding the pass open (which a planted item could do).
                guard let data = secret as? Data, let password = String(data: data, encoding: .utf8) else { continue }
                if PasswordSeal.verifies(item: item, password: password, key: key) { continue }
                let account = item[kSecAttrAccount as String] as? String ?? ""
                let seal = PasswordSeal.seal(namespace: itemDomain, origin: origin, account: account, password: password, key: key)
                let updated = keychain.update([kSecClass as String: kSecClassInternetPassword,
                    kSecValuePersistentRef as String: ref] as CFDictionary,
                    [PasswordSeal.attribute: seal] as CFDictionary)
                if updated == errSecItemNotFound { continue }
                guard updated == errSecSuccess else { return false }
                stamped += 1
            }
            guard unread == 0 else {
                NSLog("[vane] %d saved logins could not be read to seal; seals stay unenforced", unread)
                return false
            }
            // iCloud must know before there is a login in the new keychain (`ICloudSecrets.sync`).
            if replaced { UserDefaults.vane.set(true, forKey: PasswordSeal.replacedKey) }
            if existing == nil, !PasswordSeal.install(key) { return false }
            PasswordSeal.markStamped()
            if stamped > 0 { NSLog("[vane] Sealed %d saved logins", stamped) }
            invalidate()
            return true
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
            guard stampSeals() else { throw Failure(status: errSecNotAvailable) }
            let gate = try PasswordSeal.gate()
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
                // An owned item without Vane's seal (see `PasswordSeal`) is never synced,
                // nor left out: missing from the snapshot it would read as a deletion and
                // remove the login on every other Mac. The whole snapshot fails instead.
                guard gate.admits(item) else { throw Failure(status: errSecDecode) }
                try admission()
                var secret: CFTypeRef?
                let read = SecItemCopyMatching([kSecClass as String: kSecClassInternetPassword,
                    kSecValuePersistentRef as String: ref, kSecReturnData as String: true,
                    kSecUseAuthenticationContext as String: context] as CFDictionary, &secret)
                guard read == errSecSuccess else { throw Failure(status: read) }
                guard let bytes = secret as? Data, let text = String(data: bytes, encoding: .utf8) else { throw Failure(status: errSecDecode) }
                guard gate.admits(item, password: text) else { throw Failure(status: errSecDecode) }
                result[.password(profileID: profileID, origin: origin.url.absoluteString,
                                 account: item[kSecAttrAccount as String] as? String ?? "")] = bytes
            }
            return result
        }
    }
}
