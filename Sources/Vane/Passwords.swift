import AppKit
import LocalAuthentication
import Security
import WebKit
import VaneCore

/// Credentials live in the macOS login keychain as ordinary Internet passwords.
/// ponytail: no vault format and no crypto — the login keychain is already unlocked by the
/// user's login and is already the right place for a password. Settings ▸ Passwords is the
/// management UI over it; Keychain Access.app still opens exactly the same items.
package enum Passwords {
    /// One saved login as everything outside this file knows it: which site, which account.
    /// Deliberately *not* the password — a password is read one item at a time, at the
    /// moment something actually needs it, and is never held anywhere that outlives the use.
    package struct Login: Identifiable, Hashable, Sendable {
        let origin: PasswordOrigin
        let account: String
        var host: String { origin.host }
        init(host: String, account: String) {
            self.init(origin: PasswordOrigin(host: host), account: account)
        }
        init(origin: PasswordOrigin, account: String) {
            self.origin = origin
            self.account = account
        }
        /// Host and account are the keychain's own primary key for the item, so they are
        /// also what "the same login" means everywhere else — last-used included.
        package var id: String { origin.key(account: account) }
    }

    static func key(host: String, account: String) -> String { PasswordOrigin(host: host).key(account: account) }

    /// Originals stay local. The opt-in iCloud bridge maintains a separate verified
    /// synchronizable mirror; switching it off keeps these originals available.
    /// 'Vane' as an OSType. Stamped on save and required on every read, so Vane can only
    /// ever see credentials Vane created. Without it the query matches any app's item for
    /// that host — your `gh` login, Safari's, a password manager's — and macOS puts up a
    /// "vane wants to use your confidential information" panel for a secret we have no
    /// business reading.
    private static let creator: NSNumber = 0x5661_6E65

    /// The profile *and instance* discriminator. kSecAttrSecurityDomain is a free-text
    /// attribute that is part of an Internet password's primary key, so two profiles can
    /// hold the same host+account without colliding.
    ///
    /// The real app's default profile deliberately writes *no* security domain: that is
    /// exactly what every item saved before profiles existed looks like, so those items
    /// keep resolving with no migration pass over the keychain.
    ///
    /// A `VANE_DATA_DIR` instance instead namespaces *every* profile, off a hash of that
    /// directory — the same derivation `UserDefaults.vane`'s suite uses. A test instance
    /// therefore cannot read, overwrite or delete the real app's saved logins, and two test
    /// instances cannot see each other's: the domains never coincide.
    private static func domain(_ profileID: UUID) -> String? {
        namespace(profileID: profileID, dataDir: Store.overrideDirectory)
    }

    /// `domain` with the data directory passed in, so the isolation rule is provable
    /// headless — a process only ever has one `VANE_DATA_DIR`.
    static func namespace(profileID: UUID, dataDir: String?) -> String? {
        let profile = profileID == ProfileManager.defaultID
            ? "" : "-" + profileID.uuidString.lowercased()
        guard let dataDir else { return profile.isEmpty ? nil : "vane" + profile }
        return "vane-" + UserDefaults.suiteName(forDataDir: dataDir) + profile
    }

    private static func query(origin: PasswordOrigin, account: String? = nil,
                              profileID: UUID) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: origin.host,
            kSecAttrProtocol as String: origin.keychainProtocol,
            kSecAttrCreator as String: creator,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        if let d = domain(profileID) { q[kSecAttrSecurityDomain as String] = d }
        return q
    }

    // MARK: Scope

    /// Whether an item carrying this security domain belongs to `scope`.
    ///
    /// The whole point of a separate function: "no security domain" is not expressible as a
    /// `SecItemCopyMatching` query, so a default-profile query matches *every* profile's and
    /// every test instance's item for the same host, and the narrowing has to be done by
    /// hand on the results. Getting it wrong fails open — you read, overwrite or delete
    /// somebody else's login — so it lives in one place and is asserted.
    static func owns(scope: String?, itemDomain: String?) -> Bool {
        scope == nil ? (itemDomain ?? "").isEmpty : itemDomain == scope
    }

    /// The persistent reference of the one item this profile owns for host+account.
    ///
    /// Everything that touches a single item goes through here, because a plain
    /// host+account query is exactly the one that fails open for the default profile.
    /// A persistent ref names *that* item and nothing else, so the read or the delete that
    /// follows cannot land on a neighbour.
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            switch status {
            case errSecInteractionNotAllowed, errSecNotAvailable:
                "Keychain is unavailable. Open Keychain Access, unlock your login keychain, and try again."
            case errSecAuthFailed, errSecUserCanceled:
                "Keychain access was not authorized. Allow access when macOS asks, then try again."
            case errSecDuplicateItem:
                "A login already exists for this website and username. Review the existing account before updating it."
            case errSecItemNotFound:
                "This login is no longer in Keychain. Refresh saved passwords and try again."
            default:
                "Keychain could not complete this action (error \(status)). Open Keychain Access and check your login keychain, then try again."
            }
        }
    }

    static func referenceChecked(origin: PasswordOrigin, account: String, profileID: UUID,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) throws -> Data? {
        var q = query(origin: origin, account: account, profileID: profileID)
        q[kSecReturnAttributes as String] = true
        q[kSecReturnPersistentRef as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = copyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let items = out as? [[String: Any]] else { throw Failure(status: errSecDecode) }
        let scope = domain(profileID)
        guard let item = items.first(where: {
            owns(scope: scope, itemDomain: $0[kSecAttrSecurityDomain as String] as? String)
                && PasswordOrigin(attributes: $0) == origin
        }) else { return nil }
        guard let ref = item[kSecValuePersistentRef as String] as? Data else { throw Failure(status: errSecDecode) }
        return ref
    }

    // MARK: Reading and writing

    @discardableResult
    static func save(origin: PasswordOrigin, account: String, password: String,
                     profileID: UUID = ProfileManager.activeProfileID, replacingExisting: Bool = true) -> Bool {
        do {
            try saveChecked(origin: origin, account: account, password: password, profileID: profileID,
                            replacingExisting: replacingExisting)
            return true
        } catch { return false }
    }

    static func saveChecked(origin: PasswordOrigin, account: String, password: String,
                            profileID: UUID, replacingExisting: Bool = true, admission: () throws -> Void = {}) throws {
        return try serviceLane.sync {
            defer { invalidate() }
            guard origin != IntegrationTokens.legacyOrigin else { throw Failure(status: errSecParam) }
            let add = newItem(origin: origin, account: account, password: password, profileID: profileID)
            try checkServiceCancellation()
            try admission()
            let status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecSuccess { secretDidChange(); return }
            guard status == errSecDuplicateItem, replacingExisting else { throw Failure(status: status) }
            try admission()
            guard let existing = try referenceChecked(origin: origin, account: account, profileID: profileID)
            else { throw Failure(status: status) }
            try checkServiceCancellation()
            try admission()
            try replace(existing, with: add)
            secretDidChange()
        }
    }

    /// The attributes of a fresh Vane-created item for this login.
    private static func newItem(origin: PasswordOrigin, account: String, password: String,
                                profileID: UUID) -> [String: Any] {
        var add = query(origin: origin, account: account, profileID: profileID)
        if !origin.isDefaultPort { add[kSecAttrPort as String] = origin.port }
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "\(origin.url.absoluteString) (Vane)"
        return add
    }

    /// A changed secret always goes into a newly added item rather than an update of the
    /// existing one: SecItemUpdate keeps that item's access list, and an item matched only
    /// by its public attributes is not proof that Vane created it. The new item gets the
    /// default access list, which trusts this app alone. It is added before the existing
    /// item is removed (see `KeychainReplace`), so a failed save keeps the saved login.
    private static func replace(_ existing: Data, with add: [String: Any]) throws {
        let outcome = KeychainReplace.add(add) {
            SecItemDelete([kSecClass as String: kSecClassInternetPassword,
                           kSecValuePersistentRef as String: existing] as CFDictionary)
        }
        guard outcome.status == errSecSuccess else { throw Failure(status: outcome.status) }
    }

    /// Like a save, an edit writes a newly added item (see `replace`). A changed identity is
    /// added before the old item is removed, so a primary-key collision is refused with the
    /// original login still in place.
    static func editChecked(_ login: Login, origin: PasswordOrigin, account: String,
                            password: String, profileID: UUID) throws {
        return try serviceLane.sync {
            defer { invalidate() }
            guard origin != IntegrationTokens.legacyOrigin, login.origin != IntegrationTokens.legacyOrigin
            else { throw Failure(status: errSecParam) }
            guard let ref = try referenceChecked(origin: login.origin, account: login.account, profileID: profileID)
            else { throw Failure(status: errSecItemNotFound) }
            try checkServiceCancellation()
            let add = newItem(origin: origin, account: account, password: password, profileID: profileID)
            if origin == login.origin && account == login.account {
                try replace(ref, with: add)
            } else {
                let added = SecItemAdd(add as CFDictionary, nil)
                guard added == errSecSuccess else { throw Failure(status: added) }
                let removed = SecItemDelete([kSecClass as String: kSecClassInternetPassword,
                                             kSecValuePersistentRef as String: ref] as CFDictionary)
                guard removed == errSecSuccess || removed == errSecItemNotFound else {
                    // Keep one login, not two: withdraw the copy just added.
                    if let fresh = try? referenceChecked(origin: origin, account: account, profileID: profileID) {
                        SecItemDelete([kSecClass as String: kSecClassInternetPassword,
                                       kSecValuePersistentRef as String: fresh] as CFDictionary)
                    }
                    throw Failure(status: removed)
                }
            }
            secretDidChange()
            if origin == login.origin {
                renameUse(origin: origin, from: login.account, to: account, profileID: profileID)
            } else { forgetUse(origin: login.origin, account: login.account, profileID: profileID) }
        }
    }

    enum CredentialRead: Sendable {
        case found(account: String, password: String)
        case missing
        case unavailable(OSStatus)
    }

    static func matches(origin: PasswordOrigin,
                        profileID: UUID = ProfileManager.activeProfileID) -> [Login] {
        rank(all(profileID: profileID).filter { $0.origin == origin },
             used: lastUsed(profileID: profileID))
    }

    static func matchesChecked(origin: PasswordOrigin, profileID: UUID) throws -> [Login] {
        rank(try allChecked(profileID: profileID).filter { $0.origin == origin }, used: lastUsed(profileID: profileID))
    }

    /// One password, decrypted here and now. The only door to plaintext in the app; nothing
    /// caches what comes back out of it.
    static func password(host: String, account: String,
                         profileID: UUID = ProfileManager.activeProfileID) -> String? {
        password(origin: PasswordOrigin(host: host), account: account, profileID: profileID)
    }

    static func password(origin: PasswordOrigin, account: String,
                         profileID: UUID = ProfileManager.activeProfileID) -> String? {
        try? passwordChecked(origin: origin, account: account, profileID: profileID)
    }

    static func passwordChecked(origin: PasswordOrigin, account: String, profileID: UUID,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) throws -> String? {
        try passwordCheckedForSync(origin: origin, account: account, profileID: profileID, admission: {}, copyMatching: copyMatching)
    }

    static func passwordCheckedForSync(origin: PasswordOrigin, account: String, profileID: UUID,
        admission: () throws -> Void,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) throws -> String? {
        guard origin != IntegrationTokens.legacyOrigin else { return nil }
        try admission()
        guard let ref = try referenceChecked(origin: origin, account: account, profileID: profileID, copyMatching: copyMatching)
        else { return nil }
        try checkServiceCancellation()
        try admission()
        var out: CFTypeRef?
        let status = copyMatching([
            kSecClass as String: kSecClassInternetPassword,
            kSecValuePersistentRef as String: ref, kSecReturnData as String: true,
        ] as CFDictionary, &out)
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = out as? Data, let text = String(data: data, encoding: .utf8) else { throw Failure(status: errSecDecode) }
        return text
    }

    /// The order rule itself, taking its inputs rather than reading them, so it is provable
    /// headless. Ties on the same instant — two fills inside one clock tick — fall back to
    /// the alphabet rather than to whatever order the keychain handed the items over in.
    static func rank(_ logins: [Login], used: [String: Date]) -> [Login] {
        logins.sorted { a, b in
            switch (used[a.id], used[b.id]) {
            case let (x?, y?): x == y ? a.account < b.account : x > y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.account < b.account
            }
        }
    }

    /// Which logins this profile has — sites and usernames, no secrets. Lives here, beside
    /// `creator` and `owns`, because a second copy of that query elsewhere silently returns
    /// nothing, or somebody else's items, the day either of them changes.
    ///
    /// Read through a cache, and the cache holds *only* what this returns: the pane asks for
    /// the whole list on every keystroke in its search field, and a cache of decrypted
    /// passwords sitting in a process for its whole life is exactly what a password manager
    /// must not be. Any write through this file drops it; a change made outside Vane —
    /// Keychain Access, another instance — is picked up on the next launch. ponytail: that
    /// is the ceiling; the upgrade path is a keychain change notification.
    package static func all(profileID: UUID = ProfileManager.activeProfileID) -> [Login] {
        cacheLock.lock()
        let hit = cached[profileID]
        let revision = cacheRevision
        cacheLock.unlock()
        if let hit { return hit }
        guard let fresh = try? allChecked(profileID: profileID) else { return [] }
        cacheLock.lock()
        if cacheRevision == revision { cached[profileID] = fresh }
        cacheLock.unlock()
        return fresh
    }

    /// Export bypasses the metadata cache and reads owned persistent references. A failed
    /// enumeration or secret read must not publish an empty or incomplete password file.
    static func exportEntries(profileID: UUID,
                              copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching)
        throws -> [PasswordImport.Entry] {
        return try serviceLane.sync {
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
            var entries: [PasswordImport.Entry] = []
            for item in items where owns(scope: scope, itemDomain: item[kSecAttrSecurityDomain as String] as? String) {
                if PasswordOrigin(attributes: item) == IntegrationTokens.legacyOrigin { continue }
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
                entries.append(PasswordImport.Entry(origin: origin,
                    account: item[kSecAttrAccount as String] as? String ?? "", password: password))
            }
            return entries.sorted { ($0.origin.url.absoluteString, $0.account) < ($1.origin.url.absoluteString, $1.account) }
        }
    }

    /// `nonisolated(unsafe)` plus an explicit lock, for the same reason `UserDefaults.vane`
    /// is: the keychain is reachable from any thread and this is only a read-through copy.
    private nonisolated(unsafe) static var cached: [UUID: [Login]] = [:]
    private nonisolated(unsafe) static var cacheRevision: UInt64 = 0
    private static let cacheLock = NSLock()

    private static func invalidate() {
        cacheLock.lock()
        cacheRevision &+= 1
        cached.removeAll()
        cacheLock.unlock()
    }

    static func allChecked(profileID: UUID,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) throws -> [Login] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrCreator as String: creator,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        let scope = domain(profileID)
        if let scope { q[kSecAttrSecurityDomain as String] = scope }

        var out: CFTypeRef?
        let status = copyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let items = out as? [[String: Any]] else { throw Failure(status: errSecDecode) }

        return items.compactMap { item -> Login? in
            guard let origin = PasswordOrigin(attributes: item), origin != IntegrationTokens.legacyOrigin,
                  owns(scope: scope, itemDomain: item[kSecAttrSecurityDomain as String] as? String)
            else { return nil }
            return Login(origin: origin, account: item[kSecAttrAccount as String] as? String ?? "")
        }.sorted { ($0.host, $0.account) < ($1.host, $1.account) }
    }

    @discardableResult
    static func delete(origin: PasswordOrigin, account: String,
                       profileID: UUID = ProfileManager.activeProfileID) -> Bool {
        do { try deleteChecked(origin: origin, account: account, profileID: profileID); return true }
        catch { return false }
    }

    static func deleteChecked(origin: PasswordOrigin, account: String, profileID: UUID, admission: () throws -> Void = {}) throws {
        return try serviceLane.sync {
            defer { invalidate() }
            try admission()
            guard let ref = try referenceChecked(origin: origin, account: account, profileID: profileID)
            else { throw Failure(status: errSecItemNotFound) }
            try checkServiceCancellation()
            try admission()
            let status = SecItemDelete([kSecClass as String: kSecClassInternetPassword,
                                       kSecValuePersistentRef as String: ref] as CFDictionary)
            guard status == errSecSuccess else { throw Failure(status: status) }
            forgetUse(origin: origin, account: account, profileID: profileID)
            secretDidChange()
        }
    }

    private static func secretDidChange() {
        NotificationCenter.default.post(name: .vaneSecretsChanged, object: nil)
    }

    /// All Vane-owned instance credentials, including opaque profile contexts imported
    /// before the profile category is enabled. The incognito and integration namespaces
    /// never enter this mirror. Read on the existing serial password lane.
    static func iCloudSnapshot(admission: () throws -> Void = {}) throws -> [ICloudSecrets.Identity: Data] {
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
            var result: [ICloudSecrets.Identity: Data] = [:]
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
                guard origin != IntegrationTokens.legacyOrigin else { continue }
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

    struct Revision: Equatable, Sendable {
        let reference: Data
        let modified: Date?
    }

    static func revision(origin: PasswordOrigin, account: String, profileID: UUID) throws -> Revision? {
        guard let ref = try referenceChecked(origin: origin, account: account, profileID: profileID) else { return nil }
        var out: CFTypeRef?
        let status = SecItemCopyMatching([kSecValuePersistentRef as String: ref,
                                         kSecReturnAttributes as String: true] as CFDictionary, &out)
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let attrs = out as? [String: Any] else { throw Failure(status: errSecDecode) }
        return Revision(reference: ref, modified: attrs[kSecAttrModificationDate as String] as? Date)
    }

    /// Every in-app mutation and reviewed check/write enters this one queue. Sync entry
    /// is retained for CLI/fixtures and already-detached import batches; UI uses perform.
    private final class ServiceLane: @unchecked Sendable {
        let queue = DispatchQueue(label: "app.vane.password-service", qos: .userInitiated)
        let key = DispatchSpecificKey<Bool>()
        let cancellationKey = DispatchSpecificKey<Cancellation>()
        init() { queue.setSpecific(key: key, value: true) }
        func sync<Value>(_ operation: () throws -> Value) rethrows -> Value {
            if DispatchQueue.getSpecific(key: key) == true { return try operation() }
            return try queue.sync(execute: operation)
        }
    }
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func cancel() { lock.withLock { value = true } }
        var cancelled: Bool { lock.withLock { value } }
    }
    private static let serviceLane = ServiceLane()

    static func serialized<Value>(_ operation: () throws -> Value) rethrows -> Value {
        try serviceLane.sync(operation)
    }

    package static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: Value = try await withCheckedThrowingContinuation { continuation in
                serviceLane.queue.async {
                    guard !cancellation.cancelled else { continuation.resume(throwing: CancellationError()); return }
                    serviceLane.queue.setSpecific(key: serviceLane.cancellationKey, value: cancellation)
                    defer { serviceLane.queue.setSpecific(key: serviceLane.cancellationKey, value: nil) }
                    do {
                        let result = try operation()
                        if cancellation.cancelled { continuation.resume(throwing: CancellationError()) }
                        else { continuation.resume(returning: result) }
                    } catch { continuation.resume(throwing: error) }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: { cancellation.cancel() }
    }

    /// Register synchronously on the UI actor before launching a task, closing the gap
    /// between a Save click and its eventual service-queue admission.
    struct PendingUIOperation: Sendable {
        fileprivate let id: UUID
        @MainActor func finish() { Passwords.finishUIOperation(id) }
    }
    @MainActor private static var pendingUIOperations: Set<UUID> = []
    @MainActor private static var pendingUIWaiters: [CheckedContinuation<Void, Never>] = []
    @MainActor static var hasPendingOperations: Bool { !pendingUIOperations.isEmpty }

    @MainActor static func beginUIOperation() -> PendingUIOperation? {
        guard !AppLifecycle.shared.persistenceExitInProgress else { return nil }
        let id = UUID()
        pendingUIOperations.insert(id)
        return PendingUIOperation(id: id)
    }
    @MainActor private static func finishUIOperation(_ id: UUID) {
        guard pendingUIOperations.remove(id) != nil, pendingUIOperations.isEmpty else { return }
        let waiters = pendingUIWaiters
        pendingUIWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Caller closes new intent first, then drains imports before this barrier. No UI
    /// thread waits on queue.sync; admitted UI tasks may reach the lane after this starts.
    @MainActor static func flushPendingOperations() async throws {
        while true {
            if !pendingUIOperations.isEmpty {
                await withCheckedContinuation { pendingUIWaiters.append($0) }
            }
            try Task.checkCancellation()
            try await perform { }
            if pendingUIOperations.isEmpty { return }
        }
    }

    static func checkServiceCancellation() throws {
        try Task.checkCancellation()
        if DispatchQueue.getSpecific(key: serviceLane.cancellationKey)?.cancelled == true {
            throw CancellationError()
        }
    }

    struct MutationOperations: Sendable {
        var add: @Sendable (PasswordOrigin, String, String, UUID) throws -> Void = {
            try saveChecked(origin: $0, account: $1, password: $2, profileID: $3, replacingExisting: false)
        }
        var edit: @Sendable (Login, PasswordOrigin, String, String, UUID) throws -> Void = {
            try editChecked($0, origin: $1, account: $2, password: $3, profileID: $4)
        }
        var delete: @Sendable (Login, UUID) throws -> Void = {
            try deleteChecked(origin: $0.origin, account: $0.account, profileID: $1)
        }
    }
    static func addAsync(origin: PasswordOrigin, account: String, password: String, profileID: UUID,
                         operations: MutationOperations = .init()) async throws {
        try await perform { try operations.add(origin, account, password, profileID) }
    }
    static func editAsync(_ login: Login, origin: PasswordOrigin, account: String, password: String,
                          profileID: UUID, operations: MutationOperations = .init()) async throws {
        try await perform { try operations.edit(login, origin, account, password, profileID) }
    }
    static func deleteAsync(_ login: Login, profileID: UUID,
                            operations: MutationOperations = .init()) async throws {
        try await perform { try operations.delete(login, profileID) }
    }

    struct ReviewOperations: Sendable {
        var snapshot: @Sendable (PasswordOrigin, String, UUID) throws -> (String?, Revision?) = {
            let password = try passwordChecked(origin: $0, account: $1, profileID: $2)
            try checkServiceCancellation()
            return (password, try revision(origin: $0, account: $1, profileID: $2))
        }
        var update: @Sendable (Login, PasswordOrigin, String, String, UUID) throws -> Void = {
            try editChecked($0, origin: $1, account: $2, password: $3, profileID: $4)
        }
        var insert: @Sendable (PasswordOrigin, String, String, UUID) throws -> Void = {
            try saveChecked(origin: $0, account: $1, password: $2, profileID: $3, replacingExisting: false)
        }
    }

    enum SaveDecision: Sendable {
        case saved
        case review(PendingSave)
    }

    struct SaveOriginChanged: LocalizedError {
        var errorDescription: String? { "A submitted password can only be saved for the website where it was captured." }
    }

    static func reviewedSave(_ offer: PendingSave, origin: PasswordOrigin, account: String,
                             password: String, profileID: UUID,
                             operations: ReviewOperations = .init()) throws -> SaveDecision {
        return try serviceLane.sync {
            guard offersSaving(profileID: profileID) else { throw SavingDisabled() }
            guard origin == offer.origin else { throw SaveOriginChanged() }
            let (existing, revision) = try operations.snapshot(origin, account, profileID)
            guard offersSaving(profileID: profileID) else { throw SavingDisabled() }
            let sameIdentity = origin == offer.origin && account == offer.account
            if existing != nil && (!offer.update || !sameIdentity || (offer.revision != nil && offer.revision != revision)) {
                return .review(PendingSave(attempt: offer.attempt, revision: revision, port: origin.port,
                    host: origin.host, account: account, password: password, update: true))
            }
            try checkServiceCancellation()
            if offer.update && sameIdentity {
                guard existing != nil else { throw Failure(status: errSecItemNotFound) }
                try operations.update(.init(origin: origin, account: account), origin, account, password, profileID)
            } else {
                try operations.insert(origin, account, password, profileID)
            }
            return .saved
        }
    }

    /// Immutable injected operations keep Keychain calls on the worker while UI callers
    /// retain the profile, document and account authorization around every suspension.
    struct Reader: Sendable {
        var matches: @Sendable (PasswordOrigin, UUID) throws -> [Login] = {
            try matchesChecked(origin: $0, profileID: $1)
        }
        var password: @Sendable (PasswordOrigin, String, UUID) throws -> String? = {
            try passwordChecked(origin: $0, account: $1, profileID: $2)
        }
        var revision: @Sendable (PasswordOrigin, String, UUID) throws -> Revision? = {
            try Passwords.revision(origin: $0, account: $1, profileID: $2)
        }

        var commit: @Sendable (PendingSave, PasswordOrigin, String, String, UUID) throws -> SaveDecision = {
            try reviewedSave($0, origin: $1, account: $2, password: $3, profileID: $4)
        }

        func save(_ offer: PendingSave, origin: PasswordOrigin, account: String,
                  password: String, profileID: UUID) async throws -> SaveDecision {
            try await perform { try commit(offer, origin, account, password, profileID) }
        }
        func logins(origin: PasswordOrigin, profileID: UUID) async throws -> [Login] {
            try await perform { try matches(origin, profileID) }
        }
        func secret(_ login: Login, profileID: UUID) async throws -> String? {
            try await perform { try password(login.origin, login.account, profileID) }
        }
        func saved(origin: PasswordOrigin, account: String, profileID: UUID) async throws -> (String?, Revision?) {
            try await perform {
                let saved = try password(origin, account, profileID)
                try checkServiceCancellation()
                return (saved, try revision(origin, account, profileID))
            }
        }
    }

    // MARK: Last used

    /// When each login was last filled, so the chooser can lead with the account you
    /// actually use on that site. A date is not a secret, so plain preferences is the right
    /// store — and being per-profile it follows the credentials it orders.
    private static func usedKey(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey("passwordsLastUsed", profileID)
    }

    static func lastUsed(profileID: UUID = ProfileManager.activeProfileID) -> [String: Date] {
        (UserDefaults.vane.dictionary(forKey: usedKey(profileID)) ?? [:])
            .compactMapValues { ($0 as? Double).map(Date.init(timeIntervalSince1970:)) }
    }

    static func recordUse(origin: PasswordOrigin, account: String,
                          profileID: UUID = ProfileManager.activeProfileID) {
        var d = UserDefaults.vane.dictionary(forKey: usedKey(profileID)) ?? [:]
        d[origin.key(account: account)] = Date.now.timeIntervalSince1970
        UserDefaults.vane.set(d, forKey: usedKey(profileID))
    }

    private static func forgetUse(origin: PasswordOrigin, account: String, profileID: UUID) {
        var d = UserDefaults.vane.dictionary(forKey: usedKey(profileID)) ?? [:]
        guard d.removeValue(forKey: origin.key(account: account)) != nil else { return }
        UserDefaults.vane.set(d, forKey: usedKey(profileID))
    }

    // MARK: Browser save offers

    static func offerSavingKey(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey("offerToSavePasswords", profileID)
    }

    static func offersSaving(profileID: UUID) -> Bool {
        UserDefaults.vane.object(forKey: offerSavingKey(profileID)) as? Bool ?? true
    }

    @MainActor static func setOffersSaving(_ enabled: Bool, profileID: UUID) {
        UserDefaults.vane.set(enabled, forKey: offerSavingKey(profileID))
        guard !enabled else { return }
        for store in TabStore.all where store.profileID == profileID {
            for tab in store.everyTab { tab.cancelPasswordSaveOffer() }
        }
    }

    struct SavingDisabled: LocalizedError {
        var errorDescription: String? { "Password-save offers are turned off for this profile." }
    }

    // MARK: Never for this site

    /// Sites the user has said no for. Not a secret and not a credential, so it lives in
    /// preferences beside the last-used stamps — and being per-profile it follows them.
    private static func neverKey(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey("passwordsNeverSaved", profileID)
    }

    static func neverSaved(profileID: UUID = ProfileManager.activeProfileID) -> [String] {
        (UserDefaults.vane.stringArray(forKey: neverKey(profileID)) ?? []).sorted()
    }

    static func isNeverSaved(host: String,
                             profileID: UUID = ProfileManager.activeProfileID) -> Bool {
        neverSaved(profileID: profileID).contains(host.lowercased())
    }

    /// "Never for this site" on the offer. Saying no once is a decision about this password;
    /// saying never is a decision about the site, so it is the only one that is remembered.
    static func neverSave(host: String, profileID: UUID = ProfileManager.activeProfileID) {
        var hosts = Set(neverSaved(profileID: profileID))
        hosts.insert(host.lowercased())
        UserDefaults.vane.set(Array(hosts).sorted(), forKey: neverKey(profileID))
    }

    /// Taking it back, from Settings ▸ Passwords.
    static func allowSaving(host: String, profileID: UUID = ProfileManager.activeProfileID) {
        let hosts = neverSaved(profileID: profileID).filter { $0 != host.lowercased() }
        UserDefaults.vane.set(hosts, forKey: neverKey(profileID))
    }

    static func renameUse(origin: PasswordOrigin, from: String, to: String,
                          profileID: UUID = ProfileManager.activeProfileID) {
        var d = UserDefaults.vane.dictionary(forKey: usedKey(profileID)) ?? [:]
        guard let when = d.removeValue(forKey: origin.key(account: from)) else { return }
        d[origin.key(account: to)] = when
        UserDefaults.vane.set(d, forKey: usedKey(profileID))
    }

    // MARK: Revealing

    #if DEBUG
    /// Tests replace the system prompt; nil in the app. A fixture must never put a real
    /// Touch ID sheet in front of whoever is using the Mac. Debug builds only (tests build
    /// debug; `make-app.sh` and releases build release), so shipping code cannot skip it.
    @MainActor static var authenticator: (@MainActor (String, @escaping @MainActor (Bool) -> Void) -> Void)?
    #endif

    /// Turning a row of bullets into a password asks the Mac who you are first — Touch ID,
    /// an Apple Watch, or the login password. `.deviceOwnerAuthentication` rather than the
    /// biometrics-only policy so a Mac without Touch ID gets the password sheet instead of a
    /// refusal, and so a laptop with the lid shut still has a way through.
    ///
    /// The callback runs on the main actor, because everything that acts on it is a view.
    /// Returns the context so a caller can invalidate a prompt it no longer wants.
    @discardableResult
    @MainActor static func authenticate(_ reason: String,
                                        _ done: @escaping @MainActor (Bool) -> Void) -> LAContext? {
        #if DEBUG
        if let authenticator { authenticator(reason, done); return nil }
        #endif
        let ctx = LAContext()
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            done(false)
            return nil
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            Task { @MainActor in done(ok) }
        }
        return ctx
    }

    /// The locked Settings → Passwords pane's inline scan: biometrics only, evaluated on the
    /// context its embedded Touch ID view is attached to, so no sheet appears. The pane's
    /// "Use Password…" goes through `authenticate` for the login-password fallback.
    @discardableResult
    @MainActor static func authenticateInline(_ context: LAContext, _ reason: String,
                                              _ done: @escaping @MainActor (Bool) -> Void) -> LAContext? {
        #if DEBUG
        if let authenticator { authenticator(reason, done); return nil }
        #endif
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            done(false)
            return nil
        }
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, _ in
            Task { @MainActor in done(ok) }
        }
        return context
    }

    /// Erasing one instance must leave every other data directory's credentials alone.
    /// Enumerate metadata first, then delete exact owned references, including legacy tokens.
    @discardableResult static func deleteEverything(dataDir: String? = Store.overrideDirectory,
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

    static func deleteAll(profileID: UUID, dataDir: String? = Store.overrideDirectory,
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

    private static func ownsInstance(dataDir: String?, itemDomain: String?) -> Bool {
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

    // MARK: check

    /// The three rules that decide whose credentials this process can see, which of them
    /// counts as ours, and which one a login form is offered first. All pure, and all the
    /// kind of thing that fails silently: a namespace collision hands a test instance the
    /// user's real logins, a bad scope test reads or deletes another profile's item, and a
    /// bad ordering just puts the wrong username in the box.
    static func check() -> [(String, Bool)] {
        let other = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let real = namespace(profileID: ProfileManager.defaultID, dataDir: nil)
        let realOther = namespace(profileID: other, dataDir: nil)
        let testA = namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/a")
        let testB = namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/b")
        let testAOther = namespace(profileID: other, dataDir: "/tmp/a")

        func login(_ account: String) -> Login { Login(host: "example.com", account: account) }
        let (ada, bob, cam) = (login("ada"), login("bob"), login("cam"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        return [
            ("the real app's default profile stamps no security domain", real == nil),
            ("a second profile is namespaced", realOther == "vane-" + other.uuidString.lowercased()),
            ("a VANE_DATA_DIR instance namespaces even the default profile", testA != nil),
            ("…so it can never match the real app's items", testA != real && testA != realOther),
            ("two data dirs never share a namespace", testA != testB),
            ("…and profiles inside one still differ", testA != testAOther),
            ("the same data dir is stable across launches",
             testA == namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/a")),

            // The scope test. Every read, write and delete of a single item hangs off this,
            // and every wrong answer here is somebody else's password.
            ("the default profile owns an item with no domain", owns(scope: nil, itemDomain: nil)),
            ("…and an empty domain is the same as none", owns(scope: nil, itemDomain: "")),
            ("…but not another profile's item",
             owns(scope: nil, itemDomain: realOther) == false),
            ("…and not a test instance's item", owns(scope: nil, itemDomain: testA) == false),
            ("a profile owns only its own domain", owns(scope: realOther, itemDomain: realOther)),
            ("…not an undomained one", owns(scope: realOther, itemDomain: nil) == false),
            ("…and not another profile's", owns(scope: realOther, itemDomain: testAOther) == false),

            ("with nothing used, accounts are alphabetical",
             rank([cam, ada, bob], used: [:]).map(\.account) == ["ada", "bob", "cam"]),
            ("the last-used account leads",
             rank([ada, bob, cam], used: [bob.id: now]).map(\.account) == ["bob", "ada", "cam"]),
            ("…and the more recent of two wins",
             rank([ada, bob, cam], used: [bob.id: now, cam.id: now.addingTimeInterval(60)])
                .map(\.account) == ["cam", "bob", "ada"]),
            ("a tie falls back to the alphabet, not to keychain order",
             rank([cam, bob], used: [bob.id: now, cam.id: now]).map(\.account) == ["bob", "cam"]),
            ("a timestamp for a login that is gone changes nothing",
             rank([ada, bob], used: ["gone.example\nx": now]).map(\.account) == ["ada", "bob"]),
            ("one account is one account", rank([ada], used: [:]) == [ada]),
            ("nothing saved ranks to nothing", rank([], used: [ada.id: now]).isEmpty),

            ("a new password is offered as a save",
             PendingSave(host: "example.com", account: "ada", password: "x").title
                == "Save password for example.com?"),
            ("…and a replacement says so",
             PendingSave(host: "example.com", account: "ada", password: "x", update: true).title
                == "Update the password for example.com?"),
        ]
    }
}

/// A save offer waiting on the user. Held only until they answer.
struct PendingSave: Equatable, Identifiable, Sendable {
    var attempt: String? = nil
    var revision: Passwords.Revision? = nil
    var port: Int = 443
    var origin: PasswordOrigin { PasswordOrigin(host: host, port: port) }
    let id = UUID()
    let host: String
    let account: String
    let password: String
    /// This site and account are already saved with a *different* password — so the offer
    /// is to replace one, which is a different question and gets a different title.
    var update = false
    /// The top-level page, when the login was in a cross-origin frame on it. The offer is
    /// still for `origin`, the frame's own site; it lasts while the tab stays on this page.
    var page: PasswordOrigin? = nil
    var pageOrigin: PasswordOrigin { page ?? origin }

    /// Said out loud and drawn at the top of the card. Named so the wording can be asserted:
    /// telling someone you are about to save a password you are in fact about to overwrite
    /// is the one thing this card must not do.
    var title: String {
        update ? "Update the password for \(host)?" : "Save password for \(host)?"
    }
}

/// The account list hanging under a login form's username field, when a site has more than
/// one saved login. Usernames only — the passwords stay in the keychain until one is picked,
/// so nothing secret sits in view state waiting to be screenshotted or read by VoiceOver.
struct PasswordChoice: Equatable {
    /// Isolated-world document and field identity captured when this list opened.
    var target: String? = nil
    var port: Int = 443
    let host: String
    let accounts: [String]
    /// Under the username field, in the web view's own coordinates.
    let anchor: CGRect
    /// Which row Return would fill. The first is what Chromium highlights, and it is the
    /// one `Passwords.rank` put there.
    var selected = 0
    /// A script can focus the login under a Return or a click the user meant for something
    /// else, so neither fills until the list has been up for the arm delay or walked with ↑↓.
    var openedAt = ContinuousClock.now
    var walked = false
    func armed(now: ContinuousClock.Instant = .now) -> Bool {
        walked || now - openedAt >= SitePermissionPrompt.armDelay
    }
}

/// WKUserContentController retains its handlers, and the handler here is the Tab that owns
/// the web view that owns the controller. Break the cycle.
package final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    package init(_ target: WKScriptMessageHandler) { self.target = target }
    package func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

/// `vane selfcheck` — the in-app checks for history storage, password CSV import and the
/// `check()` tables registered below. Fails loudly if any of them breaks.
@MainActor package enum SelfCheck {
    /// Offline checks only: no keychain ACL, no window server, no WebKit page. `--pure` is
    /// still accepted, because CI and the docs pass it.
    package static func run() -> Never {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print((ok ? "  ok    " : "  FAIL  ") + name)
            if !ok { failures += 1 }
        }
        // Print the tally, take this run's own defaults suite with it, and go. `VANE_DATA_DIR`
        // gets a suite of its own (see `UserDefaults.vane`), and a check run is not a user
        // whose preferences should outlive it. Only here: the app itself must never delete
        // that suite, because a real instance on a data dir wants its settings back next launch.
        func finish(_ label: String) -> Never {
            print(failures == 0 ? "\n\(label)" : "\n\(failures) FAILED")
            if let dir = Store.overrideDirectory {
                UserDefaults.dropScratchSuite(UserDefaults.suiteName(forDataDir: dir))
            }
            UserDefaults.sweepScratchSuites()
            exit(failures == 0 ? 0 : 1)
        }

        print("store")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-selfcheck-\(ProcessInfo.processInfo.processIdentifier).db")
        try? FileManager.default.removeItem(at: dir)
        let store = Store(path: dir.path)
        let urlA = URL(string: "https://example.com/a")!
        let urlB = URL(string: "https://example.com/b")!
        store.record(urlA, title: "")
        store.retitle(urlA, title: "Alpha")
        store.record(urlA, title: "Alpha")
        store.record(urlB, title: "Beta")
        check("visits collapse to one row per url", store.recent().count == 2)
        check("title backfills onto an untitled visit", store.recent().first { $0.url == urlA.absoluteString }?.title == "Alpha")
        check("suggest ranks the more-visited url first", store.suggest("example").first?.url == urlA.absoluteString)
        check("a one-character query suggests nothing", store.suggest("e").isEmpty)
        check("bookmark toggles on", store.toggleBookmark(urlB, title: "Beta") == true)
        check("bookmark reads back", store.isBookmarked(urlB))
        check("bookmarked url sorts above history", store.suggest("example").first?.bookmarked == true)
        check("bookmarked url is not also listed as history", store.suggest("example").count == 2)
        check("bookmark toggles off", store.toggleBookmark(urlB, title: "Beta") == false)
        // A literal % in a stored title must not turn the query into a match-everything wildcard.
        store.record(URL(string: "https://example.com/pct")!, title: "100% pure")
        check("LIKE wildcards in the query are escaped", store.suggest("100%").count == 1)
        // Bulk path: real timestamps, not insertion order. Clear first — the rows above are
        // stamped Date.now and would outrank any fixture date.
        store.clearHistory()
        let old = Date(timeIntervalSince1970: 1_000_000)
        let new = Date(timeIntervalSince1970: 2_000_000)
        store.record([(URL(string: "https://old.example")!, "Old", old),
                      (URL(string: "https://new.example")!, "New", new)])
        let ordered = store.recent().prefix(2).map(\.url)
        check("bulk insert keeps real visit dates, not insertion order",
              ordered.first == "https://new.example")

        check("bulk bookmarks add", store.addBookmarks([(urlA, "Alpha"), (urlB, "Beta")]) == 2)
        check("re-importing bookmarks adds nothing and deletes nothing",
              store.addBookmarks([(urlA, "Alpha"), (urlB, "Beta")]) == 0 && store.bookmarks().count == 2)

        // What the History window reads: every visit with its own time, searchable, and a
        // single line deletable without taking the other visits to that page with it.
        store.clearHistory()
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        store.record([(URL(string: "https://swift.org/blog")!, "Swift Blog", day),
                      (URL(string: "https://swift.org/blog")!, "Swift Blog", day - 86_400),
                      (URL(string: "https://apple.com")!, "Apple", day - 90_000)])
        let visits = store.history()
        check("history lists every visit, not one row per url", visits.count == 3)
        check("history comes back newest first",
              visits.first?.title == "Swift Blog" && visits.map(\.at) == visits.map(\.at).sorted(by: >))
        check("history search matches a title", store.history(matching: "apple").count == 1)
        check("history search matches a url", store.history(matching: "swift.org").count == 2)
        check("history search is case-insensitive", store.history(matching: "SWIFT").count == 2)
        check("history search escapes LIKE wildcards", store.history(matching: "%").isEmpty)
        check("history search matching nothing comes back empty", store.history(matching: "zzzz").isEmpty)
        if let newest = store.history(matching: "swift.org").first {
            store.deleteVisit(newest.id)
            check("deleting one visit leaves that page's other visits alone",
                  store.history(matching: "swift.org").count == 1)
        } else {
            check("deleting one visit leaves that page's other visits alone", false)
        }

        // ⌥⌘⌫ on a command bar suggestion: the bar rolls a page's visits into one row, so
        // forgetting that row has to take every visit to it — and leave the other pages be.
        store.record([(URL(string: "https://swift.org/blog")!, "Swift Blog", day - 172_800)])
        store.forget(url: "https://swift.org/blog")
        check("forgetting a suggestion takes every visit to that page with it",
              store.history(matching: "swift.org").isEmpty)
        check("…and leaves the other pages alone", store.history(matching: "apple").count == 1)

        check("clearHistory empties visits", { store.clearHistory(); return store.recent().isEmpty }())
        try? FileManager.default.removeItem(at: dir)

        for (label, block) in [
            ("tab archive", Archive.check),
            ("content blocker", Blocker.check),
            ("browser import", BrowserImport.check),
            ("import from arc", ArcImport.check),
            ("import from zen", ZenImport.check),
            ("chromium open tabs", ChromiumSessions.check),
            ("import from arc replacements", IndieImport.check),
            ("bookmark manager", BookmarkManager.check),
            ("icloud bookmark folders", Store.iCloudFolderCheck),
            ("icloud history twins", Store.iCloudVisitCheck),
            ("icloud sync bookkeeping", ICloudSyncChecks.check),
            ("url handling", URLHandling.check),
            ("site permissions", SitePermissions.check),
            ("developer mode", DeveloperMode.check),
            ("erase everything", EraseEverything.check),
            ("links that open another app", ExternalApps.check),
            ("extensions", ExtensionHost.check),
            ("profiles + spaces", ProfileManager.check),
            ("spaces", Spaces.check),
            ("search engines", Search.check),
            ("search suggestions", SearchSuggestions.check),
            ("instant links", InstantLinks.check),
            ("certificate trust", CertificateTrust.check),
            ("crash recovery", Crash.check),
            ("reader", Reader.check),
            ("act as chrome", ActAsChrome.check),
            ("command palette", Palette.check),
            ("clear browsing data", BrowsingData.check),
            ("tab suspension", Suspension.check),
            ("predictive loading", Predictive.check),
            ("keybindings", Keybindings.check),
            ("easels", EaselChecks.check),
            ("internal pages", VanePages.check),
            ("downloads", Downloads.check),
            ("on-device ai", AppleAI.check),
            ("cloud ai", CloudAI.check),
            ("tidy downloads", TidyDownloads.check),
            ("tab row glyph", TabRowGlyph.check),
            ("tidy tabs", TidyTabs.check),
            ("tidy titles", TidyTitles.check),
            ("per-site zoom", Zoom.check),
            ("export", Export.check),
            ("https-only", HTTPSOnly.check),
            ("bangs", Bangs.check),
            ("air traffic control", AirTraffic.check),
            ("self-update", UpdaterHooks.releaseCheck),
            ("quit question", QuitAsk.check),
            ("bundle replacement", UpdaterHooks.bundleReplacementCheck),
            ("page capture", PageCapture.check),
            ("drm probe", DRMCheck.check),
            ("pinned folders", Pins.check),
            ("local files", Files.check),
            ("saved passwords", Passwords.check),
            ("generated password redirects", GeneratedSubmission.check),
            ("passwords pane", PasswordsPane.check),
            ("window.open popups", Popup.check),
            ("app icon", AppIcon.check),
            ("live folders", GitHub.check),
            ("media tray", MediaTray.check),
            ("icloud journal", ICloudJournal.check),
            ("icloud library", ICloudLibraryAdapter.check),
            ("icloud extensions", ICloudPreferencesAdapter.check)
        ] {
            print(label)
            for (name, ok) in block() { check(name, ok) }
        }

        print("csv import")
        // Chrome's header, a password holding a comma and escaped quotes, and CRLF.
        let chrome = "name,url,username,password,note\r\n"
            + "GitHub,https://github.com/login,ada,\"pa,ss\"\"word\",\r\n"
        if let r = try? PasswordImport.parse(chrome) {
            check("chrome export parses", r.entries.count == 1)
            check("host is taken from the url", r.entries.first?.host == "github.com")
            check("comma and escaped quote survive", r.entries.first?.password == "pa,ss\"word")
        } else { check("chrome export parses", false) }

        // Safari's header capitalisation, a bare host, and a newline inside a password.
        let safari = "Title,URL,Username,Password,Notes\n"
            + "Bank,bank.example.com,ada@example.com,\"two\nlines\",\n"
            + "Empty,https://nope.example.com,ada,,\n"
        if let r = try? PasswordImport.parse(safari) {
            check("safari export parses", r.entries.count == 1)
            check("bare host without a scheme resolves", r.entries.first?.host == "bank.example.com")
            check("newline inside a quoted password survives", r.entries.first?.password == "two\nlines")
            check("row with no password is skipped, not imported blank", r.skipped == 1)
        } else { check("safari export parses", false) }

        // Firefox quotes every header cell; the field names still match.
        let firefox = "\"url\",\"username\",\"password\",\"httpRealm\"\n"
            + "\"https://mozilla.org\",\"ada\",\"hunter2\",\"\"\n"
        check("firefox export parses", (try? PasswordImport.parse(firefox))?.entries.count == 1)

        // Bitwarden joins a login's URIs into one cell with commas.
        let bitwarden = "folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp\n"
            + ",,login,Shop,,,0,\"https://shop.example/login,androidapp://com.shop,shop.example.org, https://shop.example/cart\",ada,pw,\n"
            + ",,login,App,,,0,androidapp://com.only,ada,pw,\n"
        if let r = try? PasswordImport.parse(bitwarden) {
            check("bitwarden: one entry per distinct web origin of a login",
                  r.entries.map(\.host) == ["shop.example", "shop.example.org"])
            check("bitwarden: a login with no web uri is skipped", r.skipped == 1)
        } else { check("bitwarden export parses", false) }
        check("a comma in a chrome url stays part of its query",
              (try? PasswordImport.parse("url,username,password\n\"https://a.example/?x=1,2\",ada,pw\n"))?.entries.map(\.host) == ["a.example"])

        var rejected = false
        do { _ = try PasswordImport.parse("a,b,c\n1,2,3\n") } catch { rejected = true }
        check("a file with no password column is rejected, not half-imported", rejected)

        let importFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-import-check-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: importFile) }
        do {
            try ("url,username,password\n"
                + "https://saved.example,ada,first\n"
                + "https://blocked.example,ada,second\n")
                .write(to: importFile, atomically: true, encoding: .utf8)
            let result = try PasswordImport.importFile(importFile, save: { entry in
                entry.host != "blocked.example"
            })
            check("password import counts only credentials actually stored",
                  result.imported == 1 && result.failed == 1 && result.skipped == 0)
        } catch {
            check("password import counts only credentials actually stored", false)
        }

        for (name, ok) in LinkContextWebView.check() { check(name, ok) }

        finish("PASS (pure)")
    }
}
