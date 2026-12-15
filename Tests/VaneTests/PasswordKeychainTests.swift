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
        guard Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile) else { throw XCTSkip("Isolated Keychain unavailable") }
        XCTAssertThrowsError(try Passwords.saveChecked(origin: origin, account: "ada", password: "replacement", profileID: profile, replacingExisting: false))
        XCTAssertEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "existing")
    }

    /// Marks an item through an attribute Vane never writes, then reads the mark back: an
    /// update keeps it, a newly added item does not have it. Persistent references of
    /// file-keychain items derive from their attributes, so they cannot tell the two apart.
    private func mark(_ ref: Data) -> OSStatus {
        SecItemUpdate([kSecValuePersistentRef as String: ref] as CFDictionary,
                      [kSecAttrComment as String: "matched-item"] as CFDictionary)
    }
    private func comment(_ ref: Data?) -> String? {
        guard let ref else { return nil }
        var out: CFTypeRef?
        guard SecItemCopyMatching([kSecValuePersistentRef as String: ref, kSecReturnAttributes as String: true] as CFDictionary, &out) == errSecSuccess
        else { return nil }
        return (out as? [String: Any])?[kSecAttrComment as String] as? String
    }

    /// A changed secret is written into a newly added item, never into the item that
    /// merely matched the login's attributes.
    func testSavingOverAnExistingLoginReplacesTheItem() throws {
        TestEnvironment.prepare()
        let profile = UUID(), origin = PasswordOrigin(host: "replace-\(UUID()).invalid")
        defer { Passwords.deleteAll(profileID: profile) }
        guard Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile) else { throw XCTSkip("Isolated Keychain unavailable") }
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
        guard Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile),
              Passwords.save(origin: origin, account: "bob", password: "other", profileID: profile) else { throw XCTSkip("Isolated Keychain unavailable") }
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
        guard AIKeys.save("first-fixture", account: "fixture", namespace: namespace) == errSecSuccess else { throw XCTSkip("Isolated Keychain unavailable") }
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
        if let domain = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory) {
            item[kSecAttrSecurityDomain as String] = domain
        }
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
        guard addLeftover(origin: origin, account: "ada", password: "unfinished", profile: profile) == errSecSuccess
        else { throw XCTSkip("Isolated Keychain unavailable") }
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
        guard Passwords.save(origin: origin, account: "kept", password: "current", profileID: profile),
              addLeftover(origin: origin, account: "kept", password: "unfinished", profile: profile) == errSecSuccess,
              addLeftover(origin: origin, account: "ada", password: "finished", profile: profile) == errSecSuccess
        else { throw XCTSkip("Isolated Keychain unavailable") }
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
        guard Passwords.save(origin: origin, account: "ada", password: "existing", profileID: profile),
              let existing = try Passwords.referenceChecked(origin: origin, account: "ada", profileID: profile)
        else { throw XCTSkip("Isolated Keychain unavailable") }
        var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: origin.host, kSecAttrProtocol as String: origin.keychainProtocol,
            kSecAttrCreator as String: KeychainReplace.creator, kSecAttrSynchronizable as String: false,
            kSecAttrAccount as String: "ada", kSecValueData as String: Data("replacement".utf8)]
        item[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: profile, dataDir: Store.overrideDirectory)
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
