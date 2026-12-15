import Foundation
import Security
import LocalAuthentication

/// Local generic-password originals. Optional iCloud Keychain sync uses a separate mirror.
package enum AIKeys {
    private static let lane = NSRecursiveLock()
    static func account(provider: AIProvider, baseURL: String) -> String {
        provider == .custom ? provider.rawValue + ":" + (CloudAI.endpoint(baseURL)?.absoluteString ?? baseURL)
                            : provider.rawValue
    }
    private static func query(account: String, namespace: String?) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.notnaki.vane.ai" + (namespace.map { "." + $0 } ?? ""),
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    package static func read(account: String, namespace: String?) -> String? {
        try? lane.withLock { try readChecked(account: account, namespace: namespace) }
    }
    private static func readChecked(account: String, namespace: String?) throws -> String? {
        var q = query(account: account, namespace: namespace)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        q[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Passwords.Failure(status: status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else { throw Passwords.Failure(status: errSecDecode) }
        return text
    }
    package static func save(_ key: String, account: String, namespace: String?) -> OSStatus {
        do { return try saveChecked(key, account: account, namespace: namespace, admission: {}) }
        catch { return errSecUserCanceled }
    }
    /// A key always goes into a newly added item, never an update of the matched one:
    /// SecItemUpdate keeps that item's access list, and matching public attributes do not
    /// prove Vane created it. The added item trusts this app alone. It is added before the
    /// previous item is removed (see `KeychainReplace`), so a failed save keeps the saved key.
    private static func saveChecked(_ key: String, account: String, namespace: String?, admission: () throws -> Void) throws -> OSStatus {
        try lane.withLock {
            let q = query(account: account, namespace: namespace)
            try admission()
            var item = q
            item[kSecValueData as String] = Data(key.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrCreator as String] = KeychainReplace.creator
            let outcome = KeychainReplace.add(item) { SecItemDelete(q as CFDictionary) }
            if outcome.status == errSecSuccess {
                NotificationCenter.default.post(name: .vaneSecretsChanged, object: nil)
            }
            return outcome.status
        }
    }
    package static func remove(account: String, namespace: String?) -> OSStatus {
        lane.withLock {
            let status = SecItemDelete(query(account: account, namespace: namespace) as CFDictionary)
            if status == errSecSuccess { NotificationCenter.default.post(name: .vaneSecretsChanged, object: nil) }
            return status == errSecItemNotFound ? errSecSuccess : status
        }
    }

    /// Delete every account, including orphaned API and ChatGPT credentials, in this
    /// instance's exact service. Neighbouring data-directory namespaces are untouched.
    /// A bare delete, not `IntegrationTokens.Keychain`: scripts/check-cloud-ai.sh compiles this file alone.
    package static func deleteEverything(namespace: String?, delete: (CFDictionary) -> OSStatus = SecItemDelete) -> Bool {
        lane.withLock {
            var q = query(account: "", namespace: namespace)
            q.removeValue(forKey: kSecAttrAccount as String)
            let status = delete(q as CFDictionary)
            if status == errSecSuccess { NotificationCenter.default.post(name: .vaneSecretsChanged, object: nil) }
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }

    /// Finishes or removes items an interrupted save left in this instance's exact service
    /// (see `KeychainReplace.settle`).
    package static func settlePending(namespace: String?, finish: Bool,
                              operations: KeychainReplace.Operations = .init()) -> KeychainReplace.Settled {
        lane.withLock {
            var q = query(account: "", namespace: namespace)
            q.removeValue(forKey: kSecAttrAccount as String)
            let settled = KeychainReplace.settle(q, finish: finish, operations: operations)
            if settled.finished > 0 { NotificationCenter.default.post(name: .vaneSecretsChanged, object: nil) }
            return settled
        }
    }

    package static func iCloudSnapshot(namespace: String?, accounts: Set<String>, admission: () throws -> Void = {}) throws -> [ICloudSecretTypes.Identity: Data] {
        try lane.withLock {
            try iCloudSnapshot(accounts: accounts, admission: admission) { try readChecked(account: $0, namespace: namespace) }
        }
    }

    /// Enumerate only registered API accounts, never the shared service containing
    /// device-local ChatGPT credentials. The reader is the native Keychain boundary.
    static func iCloudSnapshot(accounts: Set<String>, admission: () throws -> Void = {},
                               read: (String) throws -> String?) throws -> [ICloudSecretTypes.Identity: Data] {
        guard accounts.count <= 256 else { throw ICloudSecretTypes.Failure.invalidData }
        var result: [ICloudSecretTypes.Identity: Data] = [:]
        for account in accounts.sorted() {
            try admission()
            if let value = try read(account) { result[.aiKey(account: account)] = Data(value.utf8) }
        }
        return result
    }

    package static func iCloudApply(account: String, namespace: String?, value: Data?, expected: Data?, admission: () throws -> Void = {}) throws -> Bool {
        try lane.withLock {
            try admission()
            guard try readChecked(account: account, namespace: namespace).map({ Data($0.utf8) }) == expected else { return false }
            if value == expected { return true }
            try admission()
            let status: OSStatus
            if let value {
                guard let text = String(data: value, encoding: .utf8) else { throw Passwords.Failure(status: errSecDecode) }
                status = try saveChecked(text, account: account, namespace: namespace, admission: admission)
            } else { status = remove(account: account, namespace: namespace) }
            guard status == errSecSuccess else { throw Passwords.Failure(status: status) }
            return true
        }
    }
}
