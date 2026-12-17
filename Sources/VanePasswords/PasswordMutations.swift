import Foundation
import Security
import vane

/// Saved passwords' cold paths: the CSV export read and the manager's add/edit/delete,
/// all on `Passwords`' service lane.
extension Passwords {
    /// Export bypasses the metadata cache and reads owned persistent references. A failed
    /// enumeration or secret read must not publish an empty or incomplete password file.
    package static func exportEntries(profileID: UUID,
                              copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching)
        throws -> [PasswordImport.Entry] {
        return try serialized {
            var q: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrCreator as String: creator,
                kSecAttrSynchronizable as String: false,
                kSecReturnAttributes as String: true,
                kSecReturnPersistentRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            let scope = domain(profileID)
            if let scope { q[kSecAttrSecurityDomain as String] = scope }
            var out: CFTypeRef?
            let status = copyMatching(q as CFDictionary, &out)
            if status == errSecItemNotFound { return [] }
            guard status == errSecSuccess, let items = out as? [[String: Any]] else {
                throw PasswordImport.Failure("Could not read saved passwords from Keychain. No file was exported.")
            }
            // Unsealed items are not Vane's logins (see `PasswordSeal`): never exported, and
            // their secrets are not even read.
            let gate: PasswordSeal.Gate
            do { gate = try PasswordSeal.gate() } catch {
                throw PasswordImport.Failure("Could not read saved passwords from Keychain. No file was exported.")
            }
            var entries: [PasswordImport.Entry] = []
            for item in items where owns(scope: scope, itemDomain: item[kSecAttrSecurityDomain as String] as? String) {
                if PasswordOrigin(attributes: item) == IntegrationTokens.legacyOrigin { continue }
                guard gate.admits(item) else { continue }
                guard let origin = PasswordOrigin(attributes: item),
                      let ref = item[kSecValuePersistentRef as String] as? Data else {
                    throw PasswordImport.Failure("A saved login has unsupported attributes. No file was exported.")
                }
                var secret: CFTypeRef?
                let read = copyMatching([
                    kSecClass as String: kSecClassInternetPassword,
                    kSecValuePersistentRef as String: ref,
                    kSecReturnData as String: true,
                ] as CFDictionary, &secret)
                guard read == errSecSuccess, let data = secret as? Data,
                      let password = String(data: data, encoding: .utf8) else {
                    throw PasswordImport.Failure("Could not read every saved password from Keychain. No file was exported.")
                }
                guard gate.admits(item, password: password) else { continue }
                entries.append(PasswordImport.Entry(origin: origin,
                    account: item[kSecAttrAccount as String] as? String ?? "", password: password))
            }
            return entries.sorted { ($0.origin.url.absoluteString, $0.account) < ($1.origin.url.absoluteString, $1.account) }
        }
    }

    package struct MutationOperations: Sendable {
        var add: @Sendable (PasswordOrigin, String, String, UUID) throws -> Void = {
            try saveChecked(origin: $0, account: $1, password: $2, profileID: $3, replacingExisting: false)
        }
        var edit: @Sendable (Login, PasswordOrigin, String, String, UUID) throws -> Void = {
            try editChecked($0, origin: $1, account: $2, password: $3, profileID: $4)
        }
        var delete: @Sendable (Login, UUID) throws -> Void = {
            try deleteChecked(origin: $0.origin, account: $0.account, profileID: $1)
        }
        package init() {}
    }
    package static func addAsync(origin: PasswordOrigin, account: String, password: String, profileID: UUID,
                         operations: MutationOperations = .init()) async throws {
        try await perform { try operations.add(origin, account, password, profileID) }
    }
    package static func editAsync(_ login: Login, origin: PasswordOrigin, account: String, password: String,
                          profileID: UUID, operations: MutationOperations = .init()) async throws {
        try await perform { try operations.edit(login, origin, account, password, profileID) }
    }
    package static func deleteAsync(_ login: Login, profileID: UUID,
                            operations: MutationOperations = .init()) async throws {
        try await perform { try operations.delete(login, profileID) }
    }
}
