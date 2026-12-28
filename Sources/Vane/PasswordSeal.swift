import CryptoKit
import Foundation
import Security

/// Proof that Vane wrote a saved login.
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
/// `Passwords.stampSeals`), and seals are enforced only from then on (`enforced`). Until
/// then saves are unsealed (there is no key yet) and the pass seals them with the rest.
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
    /// Not the only signal: a same-user process can delete a defaults key, and restoring an
    /// old backup replaces the domain, so the key item existing enforces seals too (the key
    /// is created only at the end of a successful stamping pass, `install`). Kept out of
    /// backups for the same reason.
    package nonisolated static let stampedKey = "passwordSealsStamped.v1"
    package static var enforced: Bool { UserDefaults.vane.bool(forKey: stampedKey) || keyExists() }
    package static func markStamped() { UserDefaults.vane.set(true, forKey: stampedKey) }
    /// The key was made anew because macOS had replaced the keychain (`Passwords.stampSeals`).
    package nonisolated static let replacedKey = "passwordSealsReplaced.v1"

    /// What a read path lets through: everything while trust on first use is still open,
    /// sealed items only once it closed.
    package struct Gate {
        package let key: SymmetricKey?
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
    private nonisolated(unsafe) static var found = false
    private nonisolated(unsafe) static var load: () -> SymmetricKey? = { PasswordSeal.stored() }
    private nonisolated(unsafe) static var probe: () -> OSStatus = { PasswordSeal.storedStatus() }
    private nonisolated(unsafe) static var add: (SymmetricKey) -> OSStatus = { PasswordSeal.store($0) }

    /// Tests use a fixed in-memory key and never touch the real keychain's. `exists` stands
    /// in for the key item being in the keychain; by default it is not, so only the defaults
    /// flag enforces, and the stamping pass seals with the fixed key.
    package static func setLoader(_ loader: @escaping () -> SymmetricKey?,
                                  exists: @escaping () -> Bool = { false }) {
        lock.withLock {
            load = loader
            probe = { exists() ? errSecSuccess : errSecItemNotFound }
            add = { _ in errSecSuccess }
            cached = nil
            found = false
        }
    }

    /// The existing key; nil when there is none yet or the keychain can't give it now. Never
    /// creates one (only `install`, at the end of the stamping pass). Not cached when nil, so
    /// the next call retries.
    package static func key() -> SymmetricKey? {
        lock.withLock { () -> SymmetricKey? in
            if let cached { return cached }
            cached = load()
            return cached
        }
    }

    /// Whether the key item is (or may be) in the keychain: an attribute-only lookup, so it
    /// never prompts. Anything but "not found" counts as present (fail closed); only a
    /// definite answer is remembered.
    package static func keyExists() -> Bool {
        lock.withLock { () -> Bool in
            if found { return true }
            let status = probe()
            if status == errSecSuccess { found = true }
            return status != errSecItemNotFound
        }
    }

    /// Forgets a key the keychain no longer has: macOS can replace the login keychain while Vane
    /// runs, and what is sealed with a lost key can never be read back.
    package static func recheck() {
        lock.withLock {
            guard probe() == errSecItemNotFound else { return }
            if found { markStamped() }     // there was one, so seals stay enforced
            cached = nil
            found = false
        }
    }

    /// Stores the key the stamping pass sealed with, which closes trust on first use for
    /// good. False when an item under this name already exists (it is never replaced).
    package static func install(_ key: SymmetricKey) -> Bool {
        lock.withLock { () -> Bool in
            let status = add(key)
            guard status == errSecSuccess else {
                NSLog("[vane] Password seal key could not be stored (status %d)", status)
                return false
            }
            cached = key
            return true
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
    /// Residual: an item planted under this name *before* Vane stores its own key closes
    /// trust on first use without stamping, and is used if Vane can read it (the same trust
    /// on first use as the stamping). If the key goes missing after stamping, nothing
    /// verifies while `stampedKey` is set. A new key is minted then only where no saved login is
    /// left either, as after macOS replaced the login keychain (`Passwords.stampSeals`): with
    /// one there, it would reopen trust on first use for whoever deleted the old key.
    private static var base: [String: Any] { [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: "vane.password-seal",
                                              kSecAttrAccount as String: SecurityOptOut.account("key"),
                                              kSecAttrSynchronizable as String: false] }

    private static func stored() -> SymmetricKey? {
        var query = base
        query[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data, data.count == 32 else {
            if status != errSecItemNotFound { NSLog("[vane] Password seal key unavailable (status %d)", status) }
            return nil
        }
        return SymmetricKey(data: data)
    }

    private static func storedStatus() -> OSStatus {
        var query = base
        query[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &out)
    }

    private static func store(_ key: SymmetricKey) -> OSStatus {
        var item = base
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        item[kSecAttrLabel as String] = "Vane saved-login seal"
        return SecItemAdd(item as CFDictionary, nil)
    }
}
