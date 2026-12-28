import CryptoKit
import Security
import XCTest
@testable import vane
@testable import VanePasswords

@MainActor final class PasswordKeychainTests: XCTestCase {
    func testEnumerationFailureIsActionableAndDoesNotBecomeEmptyList() {
        TestEnvironment.prepare()
        XCTAssertThrowsError(try Passwords.allChecked(profileID: UUID(), copyMatching: { _, _ in errSecInteractionNotAllowed })) { error in
            XCTAssertTrue(error.localizedDescription.contains("unlock"))
        }
    }

    func testReadFailureIsNotAMissingCredential() {
        TestEnvironment.prepare()
        XCTAssertThrowsError(try Passwords.passwordChecked(origin: .init(host: "fixture.invalid"), account: "fixture", profileID: UUID(), copyMatching: { _, _ in errSecAuthFailed })) { error in
            XCTAssertTrue(error.localizedDescription.contains("Keychain"))
        }
    }

    func testNewSaveCannotOverwriteAnExistingAccount() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "collision-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertTrue(Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile))
        XCTAssertThrowsError(try Passwords.saveChecked(origin: origin, account: "ada", password: "replacement", profileID: profile, replacingExisting: false))
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "existing")
    }

    /// Marks an item through an attribute Vane never writes (not the comment, which holds the
    /// seal), then reads the mark back: an update keeps it, a newly added item does not have it. Persistent references of
    /// file-keychain items derive from their attributes, so they cannot tell the two apart.
    private func mark(_ ref: Data) -> OSStatus {
        SecItemUpdate([kSecValuePersistentRef as String: ref] as CFDictionary,
                      [kSecAttrDescription as String: "matched-item"] as CFDictionary)
    }
    private func comment(_ ref: Data?) -> String? {
        guard let ref else { return nil }
        var out: CFTypeRef?
        guard SecItemCopyMatching([kSecValuePersistentRef as String: ref, kSecReturnAttributes as String: true] as CFDictionary, &out) == errSecSuccess
        else { return nil }
        return (out as? [String: Any])?[kSecAttrDescription as String] as? String
    }

    /// A changed secret is written into a newly added item, never into the item that
    /// merely matched the login's attributes.
    func testSavingOverAnExistingLoginReplacesTheItem() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "replace-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertTrue(Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile))
        XCTAssertEqual(mark(try XCTUnwrap(Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile))), errSecSuccess)
        XCTAssertEqual(comment(try Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile)), "matched-item")
        try Passwords.saveChecked(origin: origin, account: "ada", password: "replacement", profileID: profile)
        XCTAssertNil(comment(try Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile)))
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "replacement")
        XCTAssertEqual(Passwords.matches(origin: origin, profileID: profile).count, 1)
    }

    func testEditingReplacesOwnedItemAndRefusesCollision() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "identity-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertTrue(Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile))
        XCTAssertTrue(Passwords.save(origin: origin, account: "bob", password: "other", profileID: profile))
        let login = Passwords.Login(origin: origin, account: "ada")
        XCTAssertEqual(mark(try XCTUnwrap(Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile))), errSecSuccess)
        try Passwords.editChecked(login, origin: origin, account: "ada", password: "updated", profileID: profile)
        XCTAssertNil(comment(try Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile)))
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "updated")
        XCTAssertThrowsError(try Passwords.editChecked(login, origin: origin, account: "bob", password: "edited", profileID: profile))
        XCTAssertEqual(Passwords.password(origin: origin, account: "bob", profileID: profile), "other")
        try Passwords.editChecked(login, origin: origin, account: "corrected", password: "edited", profileID: profile)
        XCTAssertNotNil(try Passwords.referenceChecked(origin: origin, account: "corrected", profileID: profile))
        XCTAssertNil(Passwords.password(origin: origin, account: "ada", profileID: profile))
        XCTAssertEqual(Passwords.password(origin: origin, account: "corrected", profileID: profile), "edited")
        XCTAssertEqual(Passwords.matches(origin: origin, profileID: profile).map(\.account).sorted(), ["bob", "corrected"])
    }

    /// AI keys follow the same rule, in a test-only service.
    func testSavingAnAIKeyReplacesTheItem() throws {
        TestEnvironment.prepare()
        let namespace = "test-\(UUID().uuidString.lowercased())"
        defer { _ = AIKeys.deleteEverything(namespace: namespace) }
        try TestEnvironment.requireKeychain()
        XCTAssertEqual(AIKeys.save("first-fixture", account: "fixture", namespace: namespace), errSecSuccess)
        func reference() -> Data? {
            var out: CFTypeRef?
            let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.github.notnaki.vane.ai." + namespace, kSecAttrAccount as String: "fixture",
                kSecReturnPersistentRef as String: true] as CFDictionary, &out)
            return status == errSecSuccess ? out as? Data : nil
        }
        XCTAssertEqual(mark(try XCTUnwrap(reference())), errSecSuccess)
        XCTAssertEqual(comment(reference()), "matched-item")
        XCTAssertEqual(AIKeys.save("second-fixture", account: "fixture", namespace: namespace), errSecSuccess)
        XCTAssertNil(comment(reference()))
        XCTAssertEqual(AIKeys.read(account: "fixture", namespace: namespace), "second-fixture")
    }

    /// An item carrying the pending creator, as a save stopped before its last step leaves it.
    private func addLeftover(origin: PasswordOrigin, account: String, password: String, profile: UUID) -> OSStatus {
        var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: origin.host, kSecAttrProtocol as String: origin.keychainProtocol,
            kSecAttrCreator as String: KeychainReplace.pendingCreator, kSecAttrSynchronizable as String: false,
            kSecAttrAccount as String: KeychainReplace.placeholder(for: account),
            kSecValueData as String: Data(password.utf8)]
        let domain = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory)
        if let domain { item[kSecAttrSecurityDomain as String] = domain }
        // Sealed for its real account, as this version's saves are.
        item[PasswordSeal.attribute] = PasswordSeal.seal(namespace: domain, origin: origin, account: account,
                                                         password: password, key: PasswordSeal.key()!)
        return SecItemAdd(item as CFDictionary, nil)
    }
    private func leftovers(profile: UUID) -> Int {
        var query: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrCreator as String: KeychainReplace.pendingCreator,
            kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        query[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory)
        var out: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess ? (out as? [[String: Any]])?.count ?? 0 : 0
    }

    /// A save stopped part way leaves nothing any list, fill, export or sync snapshot shows,
    /// and removing the profile's logins removes it too.
    func testAnUnfinishedSaveIsInvisibleAndRemovedWithTheProfile() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "unfinished-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertEqual(addLeftover(origin: origin, account: "ada", password: "unfinished", profile: profile), errSecSuccess)
        XCTAssertEqual(leftovers(profile: profile), 1)
        XCTAssertTrue(try Passwords.allChecked(profileID: profile).isEmpty)
        XCTAssertTrue(Passwords.matches(origin: origin, profileID: profile).isEmpty)
        XCTAssertNil(Passwords.password(host: origin.host, account: "ada", profileID: profile))
        XCTAssertNil(try Passwords.passwordChecked(origin: origin, account: "ada", profileID: profile))
        XCTAssertEqual(try Passwords.exportEntries(profileID: profile).count, 0)
        let snapshot = try Passwords.iCloudSnapshot()
        XCTAssertFalse(snapshot.keys.contains { $0.profileID == profile || $0.origin == origin.url.absoluteString })
        Passwords.deleteAll(profileID: profile)
        XCTAssertEqual(leftovers(profile: profile), 0)
    }

    /// At launch an unfinished save takes its real account when nothing holds it, and is
    /// removed when the login it would replace is still there.
    func testUnfinishedSavesAreFinishedOrRemovedAtLaunch() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "settle-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertTrue(Passwords.save(origin: origin, account: "kept", password: "current", profileID: profile))
        XCTAssertEqual(addLeftover(origin: origin, account: "kept", password: "unfinished", profile: profile), errSecSuccess)
        XCTAssertEqual(addLeftover(origin: origin, account: "ada", password: "finished", profile: profile), errSecSuccess)
        XCTAssertTrue(Passwords.settleInterruptedSaves())
        XCTAssertEqual(leftovers(profile: profile), 0)
        XCTAssertEqual(Passwords.password(origin: origin, account: "kept", profileID: profile), "current")
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "finished")
        XCTAssertEqual(Passwords.matches(origin: origin, profileID: profile).map(\.account).sorted(), ["ada", "kept"])
    }

    /// The new item takes its real account and creator in one update on the real keychain,
    /// so a replacement never needs the fallback add.
    func testReplacementFinishesWithOneAttributeUpdate() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "rename-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        XCTAssertTrue(Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile))
        let existing = try XCTUnwrap(Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile))
        var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: origin.host, kSecAttrProtocol as String: origin.keychainProtocol,
            kSecAttrCreator as String: KeychainReplace.creator, kSecAttrSynchronizable as String: false,
            kSecAttrAccount as String: "ada", kSecValueData as String: Data("replacement".utf8)]
        item[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory)
        item[PasswordSeal.attribute] = PasswordSeal.seal(namespace: Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory),
                                                         origin: origin, account: "ada", password: "replacement",
                                                         key: try XCTUnwrap(PasswordSeal.key()))
        var updates: [OSStatus] = [], adds = 0
        let outcome = KeychainReplace.add(item, operations: .init(
            add: { adds += 1; return SecItemAdd($0, $1) },
            update: { let status = SecItemUpdate($0, $1); updates.append(status); return status })) {
            SecItemDelete([kSecClass as String: kSecClassInternetPassword, kSecValuePersistentRef as String: existing] as CFDictionary)
        }
        XCTAssertEqual(outcome.status, errSecSuccess)
        XCTAssertEqual(updates, [errSecSuccess])
        XCTAssertEqual(adds, 1)
        XCTAssertEqual(leftovers(profile: profile), 0)
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "replacement")
    }
}

extension PasswordSeal {
    /// A fixture item as this version saves it: sealed under the test key.
    static func sealedForTest(_ item: [String: Any], password: String) -> [String: Any] {
        var item = item
        item[attribute] = seal(namespace: item[kSecAttrSecurityDomain as String] as? String,
                               origin: PasswordOrigin(attributes: item)!,
                               account: item[kSecAttrAccount as String] as? String ?? "",
                               password: password, key: key()!)
        return item
    }
}

/// A login another program planted with Vane's creator code is never
/// listed, offered, filled or exported once the existing logins were stamped.
@MainActor final class PasswordSealTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)
    private let origin = PasswordOrigin(host: "example.com")

    private func verifies(_ seal: String?, namespace: String? = "vane-a", origin: PasswordOrigin? = nil,
                          account: String = "ada", password: String? = "secret", key: SymmetricKey? = nil) -> Bool {
        PasswordSeal.verifies(seal, namespace: namespace, origin: origin ?? self.origin, account: account,
                              password: password, key: key ?? self.key)
    }

    func testSealVerifiesOnlyTheLoginItWasMadeFor() {
        let seal = PasswordSeal.seal(namespace: "vane-a", origin: origin, account: "ada", password: "secret", key: key)
        XCTAssertTrue(verifies(seal))
        XCTAssertTrue(verifies(seal, password: nil), "Lists check the identity without the secret")
        XCTAssertFalse(verifies(seal, password: "changed"))
        XCTAssertFalse(verifies(seal, password: ""))
        XCTAssertFalse(verifies(seal, account: "bob"))
        XCTAssertFalse(verifies(seal, account: "bob", password: nil))
        XCTAssertFalse(verifies(seal, origin: PasswordOrigin(host: "example.org")))
        XCTAssertFalse(verifies(seal, origin: PasswordOrigin(host: "example.com", scheme: "http")))
        XCTAssertFalse(verifies(seal, origin: PasswordOrigin(host: "example.com", port: 8443)))
        XCTAssertFalse(verifies(seal, namespace: "vane-b"), "Another profile's scope")
        XCTAssertFalse(verifies(seal, namespace: nil), "The default profile's scope")
        XCTAssertFalse(verifies(seal, key: SymmetricKey(size: .bits256)))
        XCTAssertFalse(verifies(nil))
        XCTAssertFalse(verifies(""))
        XCTAssertFalse(verifies("vane-seal-v1:AAAA.AAAA"))
        XCTAssertFalse(verifies(String(seal.dropLast(4)) + (seal.hasSuffix("AAA=") ? "BAA=" : "AAA=")))
    }

    func testDefaultProfileHasNoSecurityDomainAndEncodingIsUnambiguous() {
        let unscoped = PasswordSeal.seal(namespace: nil, origin: origin, account: "ada", password: "secret", key: key)
        XCTAssertTrue(verifies(unscoped, namespace: ""), "No domain and an empty one are the same scope (`owns`)")
        let split = PasswordSeal.seal(namespace: "vane-a", origin: origin, account: "a", password: "bc", key: key)
        XCTAssertFalse(verifies(split, account: "ab", password: "c"))
        XCTAssertNotEqual(PasswordSeal.canonical(namespace: "a", origin: origin, account: "b"),
                          PasswordSeal.canonical(namespace: "ab", origin: origin, account: ""))
    }

    func testItemAttributesAreCheckedAsTheKeychainReturnsThem() {
        let seal = PasswordSeal.seal(namespace: "vane-a", origin: origin, account: "ada", password: "secret", key: key)
        let item: [String: Any] = [kSecAttrServer as String: "example.com", kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
                                   kSecAttrAccount as String: "ada", kSecAttrSecurityDomain as String: "vane-a",
                                   PasswordSeal.attribute: seal]
        XCTAssertTrue(PasswordSeal.verifies(item: item, password: "secret", key: key))
        var moved = item
        moved[kSecAttrPort as String] = 8443
        XCTAssertFalse(PasswordSeal.verifies(item: moved, password: nil, key: key))
        var renamed = item
        renamed[kSecAttrAccount as String] = "bob"
        XCTAssertFalse(PasswordSeal.verifies(item: renamed, password: nil, key: key))
        var unsealed = item
        unsealed.removeValue(forKey: PasswordSeal.attribute)
        XCTAssertFalse(PasswordSeal.verifies(item: unsealed, password: nil, key: key))
    }

    /// Until this instance's logins were stamped every item is trusted as before; then only
    /// sealed ones, and a list or export never reads a planted item's secret.
    func testPlantedItemIsNeitherListedNorExportedOnceStamped() throws {
        TestEnvironment.prepare()
        let previous = UserDefaults.vane.object(forKey: PasswordSeal.stampedKey)
        defer { UserDefaults.vane.set(previous, forKey: PasswordSeal.stampedKey) }
        let profile = UUID(), scope = try XCTUnwrap(Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory))
        let planted: [String: Any] = [kSecAttrServer as String: "fixture.invalid", kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecAttrAccount as String: "planted", kSecAttrSecurityDomain as String: scope,
            kSecValuePersistentRef as String: Data([1])]
        let saved = PasswordSeal.sealedForTest([kSecAttrServer as String: "fixture.invalid",
            kSecAttrProtocol as String: kSecAttrProtocolHTTPS, kSecAttrAccount as String: "saved",
            kSecAttrSecurityDomain as String: scope, kSecValuePersistentRef as String: Data([2])], password: "saved-secret")
        let copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { query, result in
            let q = query as NSDictionary
            if q[kSecReturnAttributes as String] as? Bool == true { result?.pointee = [planted, saved] as CFArray }
            else {
                XCTAssertEqual(q[kSecValuePersistentRef as String] as? Data, Data([2]), "Never decrypt a planted item")
                result?.pointee = Data("saved-secret".utf8) as CFData
            }
            return errSecSuccess
        }
        UserDefaults.vane.removeObject(forKey: PasswordSeal.stampedKey)
        XCTAssertEqual(try Passwords.allChecked(profileID: profile, copyMatching: copy).map(\.account), ["planted", "saved"])
        PasswordSeal.markStamped()
        XCTAssertEqual(try Passwords.allChecked(profileID: profile, copyMatching: copy).map(\.account), ["saved"])
        XCTAssertEqual(try Passwords.exportEntries(profileID: profile, copyMatching: copy).map(\.account), ["saved"])
        XCTAssertNil(try Passwords.passwordChecked(origin: PasswordOrigin(host: "fixture.invalid"), account: "planted",
                                                   profileID: profile) { query, result in
            let q = query as NSDictionary
            if q[kSecReturnAttributes as String] as? Bool == true { result?.pointee = [planted] as CFArray; return errSecSuccess }
            XCTFail("Never decrypt a planted item")
            return errSecItemNotFound
        })
    }

    /// Deleting the defaults flag (or restoring an old backup) never reopens trust on first
    /// use while the key item exists.
    func testExistingKeyEnforcesSealsWithoutTheDefaultsFlag() throws {
        TestEnvironment.prepare()
        let current = try XCTUnwrap(PasswordSeal.key())
        let previous = UserDefaults.vane.object(forKey: PasswordSeal.stampedKey)
        defer {
            PasswordSeal.setLoader { current }
            UserDefaults.vane.set(previous, forKey: PasswordSeal.stampedKey)
        }
        UserDefaults.vane.removeObject(forKey: PasswordSeal.stampedKey)
        XCTAssertFalse(PasswordSeal.enforced)
        PasswordSeal.setLoader({ current }, exists: { true })
        XCTAssertTrue(PasswordSeal.enforced)
        XCTAssertNotNil(try PasswordSeal.gate().key)
        var listed = false
        XCTAssertTrue(Passwords.stampSeals(keychain: .init(copy: { _, _ in listed = true; return errSecItemNotFound },
            add: { _, _ in errSecParam }, delete: { _ in errSecParam }, update: { _, _ in errSecParam })))
        XCTAssertFalse(listed, "No stamping pass once the key exists")
        XCTAssertNil(UserDefaults.vane.object(forKey: PasswordSeal.stampedKey))
    }

    /// macOS replaced the login keychain, and the key went with the logins. Without a new one
    /// nothing could ever be saved again. A login that is there without its key stays untrusted.
    func testAReplacedKeychainGetsANewKeyOnlyWithNoLoginInIt() throws {
        TestEnvironment.prepare()
        let current = try XCTUnwrap(PasswordSeal.key())
        let previous = UserDefaults.vane.object(forKey: PasswordSeal.stampedKey)
        defer {
            PasswordSeal.setLoader { current }
            UserDefaults.vane.set(previous, forKey: PasswordSeal.stampedKey)
        }
        PasswordSeal.markStamped()
        PasswordSeal.setLoader { nil }
        XCTAssertThrowsError(try PasswordSeal.gate())
        var item: [String: Any] = [kSecAttrServer as String: "fixture.invalid", kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecAttrAccount as String: "planted", kSecValuePersistentRef as String: Data([1])]
        item[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: UUID(), dataDir: Store.overrideDirectory)
        func keychain(_ items: [[String: Any]]) -> IntegrationTokens.Keychain {
            .init(copy: { _, result in
                result?.pointee = items as CFArray
                return items.isEmpty ? errSecItemNotFound : errSecSuccess
            }, add: { _, _ in errSecParam }, delete: { _ in errSecParam }, update: { _, _ in errSecParam })
        }
        XCTAssertTrue(Passwords.stampSeals(keychain: keychain([item])))
        XCTAssertThrowsError(try PasswordSeal.gate())
        XCTAssertTrue(Passwords.stampSeals(keychain: keychain([])))
        XCTAssertNotNil(try PasswordSeal.gate().key)
    }

    /// An owned login whose secret the user refused to Vane keeps the pass open, so it is
    /// not hidden (nor read as deleted by an iCloud snapshot) once seals are enforced.
    func testRefusedLoginKeepsStampingOpen() throws {
        TestEnvironment.prepare()
        let previous = UserDefaults.vane.object(forKey: PasswordSeal.stampedKey)
        defer { UserDefaults.vane.set(previous, forKey: PasswordSeal.stampedKey) }
        UserDefaults.vane.removeObject(forKey: PasswordSeal.stampedKey)
        let domain = Passwords.namespace(profileID: UUID(), dataDir: Store.overrideDirectory)
        var item: [String: Any] = [kSecAttrServer as String: "fixture.invalid", kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecAttrAccount as String: "refused", kSecValuePersistentRef as String: Data([1])]
        if let domain { item[kSecAttrSecurityDomain as String] = domain }
        let refusing = IntegrationTokens.Keychain(copy: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true {
                result?.pointee = [item] as CFArray
                return errSecSuccess
            }
            return errSecAuthFailed
        }, add: { _, _ in errSecParam }, delete: { _ in errSecParam }, update: { _, _ in errSecParam })
        XCTAssertFalse(Passwords.stampSeals(keychain: refusing))
        XCTAssertFalse(PasswordSeal.enforced)
    }

    /// The one-time stamping on the real (isolated) keychain: an existing login keeps its
    /// secret and stays visible; an item planted afterwards is never trusted.
    func testStampingSealsExistingLoginsOnceAndLaterPlantsStayHidden() throws {
        TestEnvironment.prepare()
        guard ProcessInfo.processInfo.environment["VANE_TEST_KEYCHAIN"] == "1" else {
            throw XCTSkip("Set VANE_TEST_KEYCHAIN=1 for isolated Keychain integration")
        }
        let profile = UUID(), origin = PasswordOrigin(host: "seal-\(UUID().uuidString.lowercased()).invalid")
        let previous = UserDefaults.vane.object(forKey: PasswordSeal.stampedKey)
        defer {
            UserDefaults.vane.set(previous, forKey: PasswordSeal.stampedKey)
            Passwords.deleteAll(profileID: profile)
        }
        func plant(_ account: String, _ password: String) -> OSStatus {
            var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: origin.host, kSecAttrProtocol as String: origin.keychainProtocol,
                kSecAttrCreator as String: Passwords.creator, kSecAttrSynchronizable as String: false,
                kSecAttrAccount as String: account, kSecValueData as String: Data(password.utf8)]
            item[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory)
            return SecItemAdd(item as CFDictionary, nil)
        }
        UserDefaults.vane.removeObject(forKey: PasswordSeal.stampedKey)
        guard plant("before", "existing") == errSecSuccess else { throw XCTSkip("Isolated Keychain unavailable") }
        XCTAssertTrue(Passwords.stampSeals())
        XCTAssertTrue(PasswordSeal.enforced)
        XCTAssertEqual(Passwords.password(origin: origin, account: "before", profileID: profile), "existing")
        XCTAssertEqual(plant("after", "planted"), errSecSuccess)
        XCTAssertTrue(Passwords.stampSeals(), "Already stamped: nothing is trusted again")
        Passwords.invalidate()
        XCTAssertEqual(try Passwords.allChecked(profileID: profile).map(\.account), ["before"])
        XCTAssertNil(try Passwords.passwordChecked(origin: origin, account: "after", profileID: profile))
        XCTAssertEqual(try Passwords.exportEntries(profileID: profile).map(\.account), ["before"])
    }
}
