import CryptoKit
import Foundation
import Security

/// Proof that Vane wrote a saved login (GHSA-3q55-53j5-c8rx).
///
/// Saved logins are ordinary items in the login keychain, found by their attributes, and any
/// program running as the same user can add an item with Vane's creator code and a profile's
/// security domain. So every item Vane writes carries a seal in its comment attribute: two
/// HMAC-SHA256 tags under a key only Vane can read. The first covers the login's identity
/// (profile namespace, scheme, host, port, account), so lists check it without reading any
/// secret; the second also covers the password, so a fill, export or sync snapshot checks it
/// once the secret is read. An item whose seal is missing or wrong is never listed, offered,
/// filled, exported or synced; it is not deleted either.
///
/// Items saved before seals existed are stamped once per data directory (trust on first use,
/// `Passwords.stampSeals`), and seals are enforced only from then on (`enforced`).
package enum PasswordSeal {
    /// The attribute holding the seal. Vane writes no other comment on a saved login.
    package static let attribute = kSecAttrComment as String
    private static let prefix = "vane-seal-v1:"

    // MARK: Pure

    /// Each field as a 4-byte big-endian length followed by its UTF-8 bytes, so no choice of
    /// host, account or password can make two different logins encode alike. The default
    /// profile's missing security domain and an empty one are the same scope (`owns`).
    static func canonical(namespace: String?, origin: PasswordOrigin, account: String) -> Data {
        var data = Data()
        for field in ["vane.password-seal.v1", namespace ?? "", origin.scheme, origin.host, String(origin.port), account] {
            append(field, to: &data)
        }
        return data
    }

    private static func append(_ field: String, to data: inout Data) {
        let bytes = Data(field.utf8)
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(bytes)
    }

    package static func seal(namespace: String?, origin: PasswordOrigin, account: String,
                             password: String, key: SymmetricKey) -> String {
        let identity = canonical(namespace: namespace, origin: origin, account: account)
        var full = identity
        append(password, to: &full)
        return prefix + Data(HMAC<SHA256>.authenticationCode(for: identity, using: key)).base64EncodedString()
            + "." + Data(HMAC<SHA256>.authenticationCode(for: full, using: key)).base64EncodedString()
    }

    /// With `password` nil only the identity tag is checked: for lists, which read no secret.
    package static func verifies(_ seal: String?, namespace: String?, origin: PasswordOrigin, account: String,
                                 password: String?, key: SymmetricKey) -> Bool {
        guard let seal, seal.hasPrefix(prefix) else { return false }
        let tags = seal.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard tags.count == 2, let identityTag = Data(base64Encoded: String(tags[0])),
              let fullTag = Data(base64Encoded: String(tags[1])) else { return false }
        let identity = canonical(namespace: namespace, origin: origin, account: account)
        guard HMAC<SHA256>.isValidAuthenticationCode(identityTag, authenticating: identity, using: key) else { return false }
        guard let password else { return true }
        var full = identity
        append(password, to: &full)
        return HMAC<SHA256>.isValidAuthenticationCode(fullTag, authenticating: full, using: key)
    }

    /// `verifies` on an item's attributes, as a keychain query returns them.
    package static func verifies(item: [String: Any], password: String?, key: SymmetricKey) -> Bool {
        guard let origin = PasswordOrigin(attributes: item) else { return false }
        return verifies(item[attribute] as? String, namespace: item[kSecAttrSecurityDomain as String] as? String,
                        origin: origin, account: item[kSecAttrAccount as String] as? String ?? "",
                        password: password, key: key)
    }

    // MARK: Enforcement

    /// Set once this data directory's items were stamped; from then on an item needs a seal.
    static let stampedKey = "passwordSealsStamped.v1"
    package static var enforced: Bool { UserDefaults.vane.bool(forKey: stampedKey) }
    package static func markStamped() { UserDefaults.vane.set(true, forKey: stampedKey) }

    /// What a read path lets through: everything while trust on first use is still open,
    /// sealed items only once it closed.
    package struct Gate {
        let key: SymmetricKey?
        package func admits(_ item: [String: Any], password: String? = nil) -> Bool {
            guard let key else { return true }
            return PasswordSeal.verifies(item: item, password: password, key: key)
        }
    }

    /// Throws when seals are enforced but the key can't be read: every item would fail, and
    /// "you have no saved logins" is the wrong thing to show.
    package static func gate() throws -> Gate {
        guard enforced else { return Gate(key: nil) }
        guard let key = PasswordSeal.key() else { throw Passwords.Failure(status: errSecNotAvailable) }
        return Gate(key: key)
    }

    // MARK: Key

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: SymmetricKey?
    private nonisolated(unsafe) static var load: () -> SymmetricKey? = { PasswordSeal.stored() }

    /// Tests use a fixed in-memory key and never touch the real keychain's.
    package static func setLoader(_ loader: @escaping () -> SymmetricKey?) {
        lock.withLock { load = loader; cached = nil }
    }

    /// nil when the keychain can't give the key now; not cached, so the next call retries.
    package static func key() -> SymmetricKey? {
        lock.withLock { () -> SymmetricKey? in
            if let cached { return cached }
            cached = load()
            return cached
        }
    }

    /// The key is a generic password in the same login keychain as the logins, written by
    /// Vane, never in `LocalSecret`: builds without iCloud have no application-identifier
    /// entitlement and so no data-protection keychain, where `LocalSecret` keeps a key for one
    /// launch only (which would hide every login at the next launch), and it replaces a key
    /// it fails to read. Here a failed read never replaces anything.
    ///
    /// Why a planting process can't forge a seal: SecItemAdd gives this item the default
    /// access list, which lets only the app that created it read the secret; any other
    /// program reading it gets the macOS "wants to use your confidential information" prompt
    /// naming this item. That is the same boundary that keeps the passwords themselves
    /// private, so the seal adds a check without adding a secret that is easier to reach.
    /// Residual: an item planted under this name *before* Vane first creates the key would
    /// be used (the same trust on first use as the stamping), and if the key goes missing
    /// after stamping, nothing verifies until `stampedKey` is removed from Vane's defaults:
    /// a new key is never minted then, since that would reopen trust on first use for
    /// whoever deleted it.
    private static func stored() -> SymmetricKey? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "vane.password-seal",
                                   kSecAttrAccount as String: SecurityOptOut.account("key"),
                                   kSecAttrSynchronizable as String: false]
        func read() -> (OSStatus, SymmetricKey?) {
            var query = base
            query[kSecReturnData as String] = true
            var out: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            guard status == errSecSuccess, let data = out as? Data, data.count == 32 else { return (status, nil) }
            return (status, SymmetricKey(data: data))
        }
        let (status, existing) = read()
        if let existing { return existing }
        guard status == errSecItemNotFound, !enforced else {
            NSLog("[vane] Password seal key unavailable (status %d)", status)
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        var item = base
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        item[kSecAttrLabel as String] = "Vane saved-login seal"
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecSuccess { return key }
        return added == errSecDuplicateItem ? read().1 : nil
    }
}
