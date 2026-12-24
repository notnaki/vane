import Foundation
import Security
import CryptoKit

/// A Touch ID requirement the user turned off. Defaults alone can only turn one back on:
/// the "off" also needs a marker in this app's own data-protection keychain, which another
/// program running as the same user cannot create (`defaults write` can edit the plist).
/// An unsigned build has no such keychain, so its requirements cannot be turned off.
package enum SecurityOptOut {
    struct Markers: @unchecked Sendable {
        var has: (String) -> Bool
        var set: (String, Bool) -> Void
    }

    /// Swapped for an in-memory one under test, so no test touches the real keychain.
    nonisolated(unsafe) static var markers = Markers.keychain

    package nonisolated static func isOff(_ key: String) -> Bool {
        UserDefaults.vane.object(forKey: key) as? Bool == false && markers.has(account(key))
    }

    package nonisolated static func set(_ key: String, required: Bool) {
        markers.set(account(key), !required)
        UserDefaults.vane.set(required, forKey: key)
    }

    /// Per data directory, like `UserDefaults.vane`: a test instance's choice is not the app's.
    nonisolated static func account(_ key: String) -> String {
        Store.overrideDirectory.map { key + "." + UserDefaults.suiteName(forDataDir: $0) } ?? key
    }
}

/// The other way round: a switch that is off unless it was turned on in Vane (agent control).
/// On needs both the defaults value and a marker in the same keychain, kept under its own
/// service, so `defaults write` alone can't turn it on. An unsigned build can't turn it on.
package enum SecurityOptIn {
    /// Swapped for an in-memory one under test, like `SecurityOptOut.markers`.
    nonisolated(unsafe) static var markers = SecurityOptOut.Markers.stored(service: "vane.security-opt-in", payload: "on")
    /// Keeps the removal below off the main thread at launch, and in order with turning it on.
    private nonisolated static let queue = DispatchQueue(label: "vane.security-opt-in")

    /// The marker lasts only as long as its preference is on.
    package nonisolated static func isOn(_ key: String) -> Bool {
        let account = SecurityOptOut.account(key)
        guard UserDefaults.vane.bool(forKey: key) else {
            queue.async { markers.set(account, false) }
            return false
        }
        return queue.sync { markers.has(account) }
    }

    package nonisolated static func set(_ key: String, on: Bool) {
        let account = SecurityOptOut.account(key)
        queue.sync { markers.set(account, on) }
        UserDefaults.vane.set(on, forKey: key)
    }
}

extension SecurityOptOut.Markers {
    static let keychain = stored(service: "vane.security-opt-out", payload: "off")

    static func stored(service: String, payload: String) -> Self { Self(
        has: { account in
            var query = Self.query(service, account)
            query[kSecReturnAttributes as String] = true
            return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
        },
        set: { account, on in
            SecItemDelete(Self.query(service, account) as CFDictionary)
            guard on else { return }
            var item = Self.query(service, account)
            item[kSecValueData as String] = Data(payload.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        })
    }

    static func memory() -> Self {
        final class Box: @unchecked Sendable { var on: Set<String> = [] }
        let box = Box()
        return Self(has: { box.on.contains($0) }, set: { if $1 { box.on.insert($0) } else { box.on.remove($0) } })
    }

    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}

/// A random key kept in this app's data-protection keychain, for sealing decisions stored in
/// defaults (certificate exceptions) so that another program editing the plist can't mint
/// one. Without that keychain (an unsigned build) the key lives for this launch only, so such
/// decisions are forgotten at quit rather than trusted unsealed.
@MainActor enum LocalSecret {
    /// Swapped for a fixed in-memory key under test.
    static var load: (String) -> SymmetricKey = { keychain($0) }
    private static var cache: [String: SymmetricKey] = [:]

    static func key(_ name: String) -> SymmetricKey {
        if let key = cache[name] { return key }
        let key = load(SecurityOptOut.account(name))
        cache[name] = key
        return key
    }

    static func reset() { cache.removeAll() }

    private static func keychain(_ account: String) -> SymmetricKey {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecUseDataProtectionKeychain as String: true,
                                   kSecAttrService as String: "vane.local-secret",
                                   kSecAttrAccount as String: account]
        var query = base
        query[kSecReturnData as String] = true
        var out: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        var item = base
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(base as CFDictionary)
        SecItemAdd(item as CFDictionary, nil)
        return key
    }
}
