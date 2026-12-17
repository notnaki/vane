import Foundation
import Security

/// Puts a secret into a newly added keychain item that takes the place of an existing one,
/// with no moment where neither is stored.
///
/// The new item is added first, under a unique placeholder account and a creator code of
/// its own, so it cannot collide with the item it replaces and no read, list, export or
/// sync query sees it: each of those asks for Vane's creator code or an exact account.
/// Only then is the old item removed, and the new item given its real account and creator
/// in one attribute update. Changing attributes of the item just added is safe: Vane
/// created it, and its data and access list are never touched after the add.
/// scripts/check-cloud-ai.sh compiles this file alongside AIKeys.
package enum KeychainReplace {
    package struct Operations {
        var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
        var update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
        var delete: (CFDictionary) -> OSStatus = SecItemDelete
        var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
        package init(add: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd,
                     update: @escaping (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
                     delete: @escaping (CFDictionary) -> OSStatus = SecItemDelete,
                     copy: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) {
            self.add = add; self.update = update; self.delete = delete; self.copy = copy
        }
    }

    /// 'Vane' as an OSType: the creator code of every item Vane stores.
    static let creator: NSNumber = 0x5661_6E65
    /// 'VnSv': carried by an item between its add and the moment it takes its real account.
    static let pendingCreator: NSNumber = 0x566E_5376

    package struct Outcome {
        /// errSecSuccess once the new item is stored under its real attributes.
        package let status: OSStatus
        /// Whether the replaced item was removed. False on every failure except the last
        /// fallback, so a failed save normally leaves the previous value in place.
        package let removedPrevious: Bool
    }

    private static let marker = " (saving "

    static func placeholder(for account: String) -> String {
        account + marker + UUID().uuidString + ")"
    }

    /// The real account a placeholder stands for, or nil for any other account.
    package static func account(fromPlaceholder placeholder: String) -> String? {
        let tail = marker.count + 36 + 1
        guard placeholder.count >= tail, placeholder.hasSuffix(")") else { return nil }
        let suffix = placeholder.suffix(tail)
        guard suffix.hasPrefix(marker),
              UUID(uuidString: String(suffix.dropFirst(marker.count).dropLast())) != nil else { return nil }
        return String(placeholder.dropLast(tail))
    }

    /// `item` is the complete add query with the real account and creator. `removePrevious`
    /// deletes the item(s) being replaced; errSecItemNotFound counts as nothing to remove.
    package static func add(_ item: [String: Any], operations: Operations = .init(),
                    removePrevious: () -> OSStatus) -> Outcome {
        guard let account = item[kSecAttrAccount as String] as? String,
              let realCreator = item[kSecAttrCreator as String] as? NSNumber else {
            return Outcome(status: errSecParam, removedPrevious: false)
        }
        var pending = item
        pending[kSecAttrAccount as String] = placeholder(for: account)
        pending[kSecAttrCreator as String] = pendingCreator
        pending[kSecReturnPersistentRef as String] = true
        var output: CFTypeRef?
        let added = operations.add(pending as CFDictionary, &output)
        guard added == errSecSuccess else { return Outcome(status: added, removedPrevious: false) }
        // The persistent reference names exactly the item just added.
        let selector: [String: Any]
        if let ref = output as? Data {
            selector = [kSecClass as String: item[kSecClass as String] as Any, kSecValuePersistentRef as String: ref]
        } else {
            selector = pending.filter { ![kSecValueData as String, kSecAttrLabel as String, kSecAttrAccessible as String,
                                          kSecReturnPersistentRef as String].contains($0.key) }
        }

        let removed = removePrevious()
        guard removed == errSecSuccess || removed == errSecItemNotFound else {
            _ = operations.delete(selector as CFDictionary)
            return Outcome(status: removed, removedPrevious: false)
        }
        let finished = [kSecAttrAccount as String: account, kSecAttrCreator as String: realCreator] as CFDictionary
        if operations.update(selector as CFDictionary, finished) == errSecSuccess
            || operations.update(selector as CFDictionary, finished) == errSecSuccess {
            return Outcome(status: errSecSuccess, removedPrevious: removed == errSecSuccess)
        }
        // The placeholder could not take the real account: add the item directly instead,
        // now that the previous one is gone. The placeholder is withdrawn only when it is
        // not the one remaining copy; a kept one stays out of sight until `settle` finishes it.
        let direct = operations.add(item as CFDictionary, nil)
        if direct == errSecSuccess || removed != errSecSuccess { _ = operations.delete(selector as CFDictionary) }
        return Outcome(status: direct, removedPrevious: removed == errSecSuccess)
    }

    package struct Settled {
        /// False when the enumeration or a removal failed.
        package var complete = true
        /// Items that took their real account.
        package var finished = 0
    }

    /// Items `query` matches that still carry the pending creator. With `finish`, each one
    /// takes its real account if nothing holds that account now, and is removed once Vane's own
    /// item holds it; one that can't be finished otherwise stays for the next launch.
    /// `query` names the class and the owner's scope, never the creator.
    package static func settle(_ query: [String: Any], finish: Bool, operations: Operations = .init(),
                       including: ([String: Any]) -> Bool = { _ in true }) -> Settled {
        var q = query
        q[kSecAttrCreator as String] = pendingCreator
        q[kSecReturnAttributes as String] = true
        q[kSecReturnPersistentRef as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var output: CFTypeRef?
        let status = operations.copy(q as CFDictionary, &output)
        if status == errSecItemNotFound { return Settled() }
        guard status == errSecSuccess, let items = output as? [[String: Any]] else { return Settled(complete: false) }
        var settled = Settled()
        for item in items where including(item) {
            guard let ref = item[kSecValuePersistentRef as String] as? Data else { settled.complete = false; continue }
            let selector = [kSecClass as String: query[kSecClass as String] as Any,
                            kSecValuePersistentRef as String: ref] as CFDictionary
            if finish, let placeholder = item[kSecAttrAccount as String] as? String,
               let account = account(fromPlaceholder: placeholder) {
                let status = operations.update(selector, [kSecAttrAccount as String: account,
                                                          kSecAttrCreator as String: creator] as CFDictionary)
                if status == errSecSuccess { settled.finished += 1; continue }
                // It may be the only copy: remove it only once Vane's own item holds the
                // account, never because another app's item does or the keychain said no.
                guard status == errSecDuplicateItem, holds(account, keyOf: item, operations: operations) else {
                    settled.complete = false; continue
                }
            }
            let deleted = operations.delete(selector)
            if deleted != errSecSuccess && deleted != errSecItemNotFound { settled.complete = false }
        }
        return settled
    }

    /// The attributes besides account that make an item's key. A query can't ask for an
    /// attribute to be absent, so they are compared, not queried.
    private static let keyFields = [kSecAttrService, kSecAttrServer, kSecAttrProtocol, kSecAttrPort, kSecAttrPath,
                                    kSecAttrAuthenticationType, kSecAttrSecurityDomain].map { $0 as String }

    /// Whether an item with Vane's creator holds `account` under exactly the key of `pending`.
    private static func holds(_ account: String, keyOf pending: [String: Any], operations: Operations) -> Bool {
        let q: [String: Any] = [kSecClass as String: pending[kSecClass as String] as Any, kSecAttrAccount as String: account,
                                kSecAttrCreator as String: creator, kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var output: CFTypeRef?
        guard operations.copy(q as CFDictionary, &output) == errSecSuccess, let items = output as? [[String: Any]] else { return false }
        return items.contains { item in
            keyFields.allSatisfy { (item[$0] as? NSObject) == (pending[$0] as? NSObject) }
        }
    }
}
