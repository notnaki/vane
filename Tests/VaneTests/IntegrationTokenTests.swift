import Security
import XCTest
@testable import vane
@testable import VanePasswords

/// In-memory SecItem operations exercise the production queries, migration and cleanup.
/// No test invokes the user's Keychain or holds a real token.
private final class TokenKeychain {
    var items: [[String: Any]] = []
    var copyStatus: OSStatus?
    var addStatus: OSStatus?
    var deleteStatus: OSStatus?
    var updateStatus: OSStatus?
    /// Fails this many updates, then lets them through.
    var updateFailures = 0
    /// Returned for an add of an item under its real creator, after the pending one went in.
    var directAddStatus: OSStatus?
    var nextDeleteStatus: OSStatus?
    var beforeAdd: (() -> Void)?
    var beforeDelete: (() -> Void)?
    var secretReadStatus: OSStatus?
    private var serial = 0

    var operations: IntegrationTokens.Keychain {
        .init(copy: { [self] query, result in
            if let copyStatus { return copyStatus }
            let q = query as NSDictionary as! [String: Any]
            if q[kSecReturnData as String] as? Bool == true, let secretReadStatus { return secretReadStatus }
            let matches = items.filter { self.matches($0, q) }
            guard !matches.isEmpty else { return errSecItemNotFound }
            if q[kSecReturnAttributes as String] as? Bool == true { result?.pointee = matches as CFArray }
            else { result?.pointee = (matches[0][kSecValueData as String] as? Data).map { $0 as CFData } }
            return errSecSuccess
        }, add: { [self] query, result in
            if let addStatus { return addStatus }
            let before = beforeAdd
            beforeAdd = nil
            before?()
            var item = query as NSDictionary as! [String: Any]
            if let directAddStatus, item[kSecAttrCreator as String] as? NSNumber != KeychainReplace.pendingCreator {
                return directAddStatus
            }
            if items.contains(where: {
                ($0[kSecClass as String] as? String) == (item[kSecClass as String] as? String)
                && ($0[kSecAttrService as String] as? String) == (item[kSecAttrService as String] as? String)
                && ($0[kSecAttrAccount as String] as? String) == (item[kSecAttrAccount as String] as? String)
            }) { return errSecDuplicateItem }
            serial += 1
            item[kSecValuePersistentRef as String] = Data("native-\(serial)".utf8)
            if item.removeValue(forKey: kSecReturnPersistentRef as String) as? Bool == true {
                result?.pointee = (item[kSecValuePersistentRef as String] as? Data).map { $0 as CFData }
            }
            items.append(item)
            return errSecSuccess
        }, delete: { [self] query in
            if let deleteStatus { return deleteStatus }
            let before = beforeDelete
            beforeDelete = nil
            before?()
            if let status = nextDeleteStatus { nextDeleteStatus = nil; return status }
            let q = query as NSDictionary as! [String: Any]
            let count = items.count
            items.removeAll { matches($0, q) }
            return count == items.count ? errSecItemNotFound : errSecSuccess
        }, update: { [self] query, attributes in
            if let updateStatus { return updateStatus }
            if updateFailures > 0 { updateFailures -= 1; return errSecInteractionNotAllowed }
            let q = query as NSDictionary as! [String: Any]
            let changes = attributes as NSDictionary as! [String: Any]
            let targets = items.indices.filter { matches(items[$0], q) }
            guard !targets.isEmpty else { return errSecItemNotFound }
            for index in targets {
                let changed = items[index].merging(changes) { $1 }
                if items.indices.contains(where: { $0 != index
                    && (items[$0][kSecClass as String] as? String) == (changed[kSecClass as String] as? String)
                    && (items[$0][kSecAttrService as String] as? String) == (changed[kSecAttrService as String] as? String)
                    && (items[$0][kSecAttrAccount as String] as? String) == (changed[kSecAttrAccount as String] as? String)
                }) { return errSecDuplicateItem }
                items[index] = changed
            }
            return errSecSuccess
        })
    }

    private func matches(_ item: [String: Any], _ query: [String: Any]) -> Bool {
        query.allSatisfy { key, value in
            guard [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String,
                   kSecAttrCreator as String, kSecAttrServer as String, kSecAttrProtocol as String,
                   kSecAttrSecurityDomain as String, kSecValuePersistentRef as String].contains(key) else { return true }
            guard let actual = item[key] as? NSObject, let requested = value as? NSObject else { return false }
            return actual == requested
        }
    }

    func legacy(profile: UUID, directory: String?, account: String = "fixture", token: String = "old-fixture", creator: Int = 0x56616E65) {
        var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: "api.github.com", kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecAttrCreator as String: creator, kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8), kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)]
        if let scope = Passwords.namespace(profileID: profile, dataDir: directory) { item[kSecAttrSecurityDomain as String] = scope }
        items.append(item)
    }
}

final class IntegrationTokenTests: XCTestCase {
    private let profile = UUID()
    private let directory = "/tmp/vane-integration-token-fixture"
    private func store(_ keychain: TokenKeychain, profile: UUID? = nil, directory: String? = "/tmp/vane-integration-token-fixture") -> IntegrationTokens {
        IntegrationTokens(profileID: profile ?? self.profile, dataDir: directory, keychain: keychain.operations, lastUsed: [:])
    }
    private func found(_ read: Passwords.CredentialRead, account: String = "fixture", token: String = "old-fixture", file: StaticString = #filePath, line: UInt = #line) {
        guard case .found(let actualAccount, let actualToken) = read else { XCTFail("Expected stored integration credential", file: file, line: line); return }
        XCTAssertEqual(actualAccount, account, file: file, line: line)
        XCTAssertEqual(actualToken, token, file: file, line: line)
    }

    func testNativeTokenClassAndProfileAndInstanceIsolation() {
        let keychain = TokenKeychain()
        let own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        found(store(keychain).read())
        XCTAssertEqual(keychain.items.first?[kSecClass as String] as? String, kSecClassGenericPassword as String)
        for other in [store(keychain, profile: UUID()), store(keychain, directory: "/tmp/other-instance"), store(keychain, directory: nil)] {
            guard case .missing = other.read() else { XCTFail("Another profile or instance must not see this token"); continue }
            XCTAssertTrue(other.deleteAll())
        }
        found(own.read())
    }

    func testMigrationSelectsPreferredOwnedLegacyAccountAndDeletesOnlyAfterNativeSave() {
        let keychain = TokenKeychain()
        keychain.legacy(profile: profile, directory: directory, account: "old", token: "stale")
        keychain.legacy(profile: profile, directory: directory, account: "preferred")
        keychain.legacy(profile: UUID(), directory: directory)
        keychain.legacy(profile: profile, directory: "/tmp/other-instance")
        keychain.legacy(profile: profile, directory: directory, creator: 123)
        let own = IntegrationTokens(profileID: profile, dataDir: directory, keychain: keychain.operations,
            lastUsed: [PasswordOrigin(host: "api.github.com").key(account: "preferred"): Date()])
        found(own.read(), account: "preferred")
        XCTAssertEqual(keychain.items.count, 4, "One native token and all three foreign items survive")
        found(own.read(), account: "preferred")
    }

    func testLockedReadAndFailedMigrationRetainLegacyAndRetry() {
        let keychain = TokenKeychain()
        keychain.legacy(profile: profile, directory: directory)
        let own = store(keychain)
        keychain.copyStatus = errSecInteractionNotAllowed
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecInteractionNotAllowed) }
        else { XCTFail("Locked is not missing") }
        keychain.copyStatus = nil
        keychain.addStatus = errSecNotAvailable
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecNotAvailable) }
        else { XCTFail("Failed migration must not claim durable storage") }
        XCTAssertEqual(keychain.items.count, 1)
        keychain.addStatus = nil
        found(own.read())
        XCTAssertEqual(keychain.items.count, 1)
        XCTAssertEqual(keychain.items.first?[kSecClass as String] as? String, kSecClassGenericPassword as String)
    }

    func testLegacyCleanupFailureKeepsNewTokenAndSignOutCannotResurrectOldToken() {
        let keychain = TokenKeychain()
        keychain.legacy(profile: profile, directory: directory)
        keychain.deleteStatus = errSecInteractionNotAllowed
        let own = store(keychain)
        found(own.read())
        XCTAssertEqual(keychain.items.count, 2)
        XCTAssertFalse(own.deleteAll())
        found(own.read())
        keychain.deleteStatus = nil
        XCTAssertTrue(own.deleteAll())
        guard case .missing = own.read() else { return XCTFail("Sign out removed both native and legacy token") }
    }

    func testReplacementNeverWritesIntoTheMatchedItemAndFailureCannotReviveLegacyToken() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        // An item matching every public attribute, marked so the test can tell it apart.
        keychain.items[0][kSecAttrComment as String] = "matched-item"
        let matchedRef = keychain.items[0][kSecValuePersistentRef as String] as? Data
        XCTAssertTrue(own.save(account: "replacement", password: "new-fixture"))
        found(own.read(), account: "replacement", token: "new-fixture")
        XCTAssertEqual(keychain.items.count, 1)
        XCTAssertNil(keychain.items[0][kSecAttrComment as String], "The value must land in a newly added item")
        XCTAssertNotEqual(keychain.items[0][kSecValuePersistentRef as String] as? Data, matchedRef)
        keychain.legacy(profile: profile, directory: directory)
        keychain.addStatus = errSecAuthFailed
        XCTAssertFalse(own.save(account: "later", password: "later-fixture"))
        keychain.addStatus = nil
        // A failed replacement keeps the current token, never an older legacy one.
        found(own.read(), account: "replacement", token: "new-fixture")
        XCTAssertTrue(own.save(account: "replacement", password: "new-fixture"))
        XCTAssertFalse(own.delete(account: "fixture"), "A stale sign out must not delete a replacement account")
        found(own.read(), account: "replacement", token: "new-fixture")
    }

    func testCancellationDuringReplacementKeepsAGrant() async {
        let profile = profile, directory = directory
        // Everything runs inside the task so the fake keychain never crosses isolation.
        let reads = await Task { () -> [String] in
            let keychain = TokenKeychain()
            let own = IntegrationTokens(profileID: profile, dataDir: directory, keychain: keychain.operations, lastUsed: [:])
            // Reads by the store would honour the cancellation, so look at the stored items.
            func token() -> String {
                keychain.items.compactMap { $0[kSecValueData as String] as? Data }
                    .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "|")
            }
            guard own.save(account: "fixture", password: "old-fixture") else { return ["first save failed"] }
            // Cancelled once the previous grant is being removed: the save still completes.
            keychain.beforeDelete = { withUnsafeCurrentTask { $0?.cancel() } }
            let replaced = own.save(account: "replacement", password: "new-fixture")
            let afterReplace = token()
            // Already cancelled: nothing changes.
            let later = own.save(account: "later", password: "later-fixture")
            return ["\(replaced)", afterReplace, "\(later)", token()]
        }.value
        XCTAssertEqual(reads.count, 4)
        XCTAssertEqual(reads.first, "true", "Once the previous grant is being removed, the save completes")
        XCTAssertTrue(reads[1].contains("new-fixture") && !reads[1].contains("|"), reads[1])
        XCTAssertEqual(reads[2], "false")
        XCTAssertEqual(reads[3], reads[1], "A save cancelled before it starts changes nothing")
    }

    func testReplacementAddsTheNewTokenBeforeRemovingThePreviousOne() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        var storedDuringRemoval: [String] = []
        keychain.beforeDelete = {
            storedDuringRemoval = keychain.items.compactMap { $0[kSecValueData as String] as? Data }
                .map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertTrue(own.save(account: "replacement", password: "new-fixture"))
        XCTAssertEqual(storedDuringRemoval.count, 2)
        XCTAssertTrue(storedDuringRemoval.contains { $0.contains("new-fixture") })
        found(own.read(), account: "replacement", token: "new-fixture")
        XCTAssertEqual(keychain.items.count, 1)

        // If the new item cannot take the real account, it is added directly instead.
        keychain.updateStatus = errSecInteractionNotAllowed
        XCTAssertTrue(own.save(account: "later", password: "later-fixture"))
        keychain.updateStatus = nil
        found(own.read(), account: "later", token: "later-fixture")
        XCTAssertEqual(keychain.items.count, 1)

        // A failed removal keeps the previous token and withdraws the new item.
        keychain.nextDeleteStatus = errSecInteractionNotAllowed
        XCTAssertFalse(own.save(account: "refused", password: "refused-fixture"))
        found(own.read(), account: "later", token: "later-fixture")
        XCTAssertEqual(keychain.items.count, 1)
    }

    private func pending(_ keychain: TokenKeychain) -> [[String: Any]] {
        keychain.items.filter { $0[kSecAttrCreator as String] as? NSNumber == KeychainReplace.pendingCreator }
    }

    func testANewItemThatCannotTakeItsAccountAtOnceIsRetriedBeforeAnyFallback() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        keychain.updateFailures = 1
        keychain.directAddStatus = errSecAuthFailed
        XCTAssertTrue(own.save(account: "retried", password: "retried-fixture"))
        keychain.directAddStatus = nil
        found(own.read(), account: "retried", token: "retried-fixture")
        XCTAssertEqual(keychain.items.count, 1)
        XCTAssertTrue(pending(keychain).isEmpty)
    }

    /// When the previous token is gone and the new one can neither take its account nor be
    /// added directly, the new item is the only copy: it is kept out of sight, and finished
    /// at the next launch.
    func testAnUnfinishedSaveKeepsTheOnlyCopyAndFinishesItLater() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        keychain.updateStatus = errSecInteractionNotAllowed
        keychain.directAddStatus = errSecInteractionNotAllowed
        XCTAssertFalse(own.save(account: "kept", password: "kept-fixture"))
        keychain.updateStatus = nil
        keychain.directAddStatus = nil
        XCTAssertEqual(keychain.items.count, 1)
        XCTAssertEqual(pending(keychain).count, 1)
        guard case .missing = own.read() else { return XCTFail("An unfinished save must not be read") }
        let settled = IntegrationTokens.settlePending(dataDir: directory, keychain: keychain.operations)
        XCTAssertTrue(settled.complete)
        XCTAssertEqual(settled.finished, 1)
        XCTAssertTrue(pending(keychain).isEmpty)
        found(own.read(), account: "kept", token: "kept-fixture")
    }

    /// Signing out removes an unfinished save for that profile and leaves a neighbour's alone;
    /// at launch one whose account is still held is removed, not finished.
    func testSignOutAndLaunchRemoveUnfinishedSaves() {
        let keychain = TokenKeychain(), own = store(keychain), neighbour = UUID()
        func leftover(_ profile: UUID) {
            keychain.items.append([kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.vane.github-integration.v1." + UserDefaults.suiteName(forDataDir: directory),
                kSecAttrAccount as String: KeychainReplace.placeholder(for: profile.uuidString.lowercased()),
                kSecAttrCreator as String: KeychainReplace.pendingCreator,
                kSecValueData as String: Data("unfinished".utf8),
                kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)])
        }
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        leftover(profile)
        leftover(neighbour)
        found(own.read(), token: "old-fixture")
        XCTAssertTrue(own.delete(account: "fixture"))
        XCTAssertEqual(pending(keychain).count, 1)
        XCTAssertTrue(store(keychain, profile: neighbour).save(account: "held", password: "held-fixture"))
        let settled = IntegrationTokens.settlePending(dataDir: directory, keychain: keychain.operations)
        XCTAssertEqual(settled.finished, 0)
        XCTAssertTrue(pending(keychain).isEmpty)
        found(store(keychain, profile: neighbour).read(), account: "held", token: "held-fixture")
    }

    /// At launch an unfinished save that can't take its account stays, since it may be the only
    /// copy: when the keychain refuses, or when an item that isn't Vane's holds the account.
    func testLaunchKeepsAnUnfinishedSaveItCannotFinish() {
        let keychain = TokenKeychain()
        let service = "com.vane.github-integration.v1." + UserDefaults.suiteName(forDataDir: directory)
        let account = profile.uuidString.lowercased()
        keychain.items.append([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: KeychainReplace.placeholder(for: account),
            kSecAttrCreator as String: KeychainReplace.pendingCreator,
            kSecValueData as String: Data("only-copy".utf8),
            kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)])
        keychain.updateStatus = errSecInteractionNotAllowed
        XCTAssertFalse(IntegrationTokens.settlePending(dataDir: directory, keychain: keychain.operations).complete)
        XCTAssertEqual(pending(keychain).count, 1)
        keychain.updateStatus = nil
        keychain.items.append([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecValueData as String: Data("foreign".utf8),
            kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)])
        XCTAssertFalse(IntegrationTokens.settlePending(dataDir: directory, keychain: keychain.operations).complete)
        XCTAssertEqual(pending(keychain).count, 1, "Another app's item holding the account must not cost the only copy")
    }

    /// A Vane login with the same name on another site doesn't count as holding an unfinished
    /// login's account: only the exact key does.
    func testLaunchKeepsAnUnfinishedLoginWhenOnlyAnotherSiteHoldsItsName() {
        let keychain = TokenKeychain()
        func login(_ server: String, account: String, creator: NSNumber) {
            keychain.items.append([kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: server,
                kSecAttrProtocol as String: kSecAttrProtocolHTTPS, kSecAttrAccount as String: account,
                kSecAttrCreator as String: creator, kSecValueData as String: Data("fixture".utf8),
                kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)])
        }
        login("only-copy.invalid", account: KeychainReplace.placeholder(for: "ada"), creator: KeychainReplace.pendingCreator)
        login("elsewhere.invalid", account: "ada", creator: KeychainReplace.creator)
        let operations = keychain.operations
        let settled = KeychainReplace.settle([kSecClass as String: kSecClassInternetPassword], finish: true,
            operations: .init(add: operations.add, update: { _, _ in errSecDuplicateItem },
                              delete: operations.delete, copy: operations.copy))
        XCTAssertFalse(settled.complete)
        XCTAssertEqual(pending(keychain).count, 1, "A login on another site must not cost the only copy")
        login("only-copy.invalid", account: "ada", creator: KeychainReplace.creator)
        _ = KeychainReplace.settle([kSecClass as String: kSecClassInternetPassword], finish: true,
            operations: .init(add: operations.add, update: { _, _ in errSecDuplicateItem },
                              delete: operations.delete, copy: operations.copy))
        XCTAssertTrue(pending(keychain).isEmpty, "Once Vane's own login holds the exact key, the leftover goes")
    }

    /// Erasing the instance removes unfinished saves of every kind, and the launch pass
    /// finishes a login that nothing else holds without touching another instance's.
    func testEraseAndLaunchSettleUnfinishedLoginsAndKeys() {
        let keychain = TokenKeychain(), other = "/tmp/other-instance"
        let host = "unfinished-\(UUID()).invalid"
        func login(_ directory: String) {
            var item: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: host, kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
                kSecAttrCreator as String: KeychainReplace.pendingCreator,
                kSecAttrAccount as String: KeychainReplace.placeholder(for: "ada"),
                kSecValueData as String: Data("unfinished".utf8),
                kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)]
            item[kSecAttrSecurityDomain as String] = Passwords.namespace(profileID: profile, dataDir: directory)
            keychain.items.append(item)
        }
        login(directory)
        login(other)
        XCTAssertTrue(Passwords.settleInterruptedSaves(dataDir: directory, keychain: keychain.operations))
        XCTAssertEqual(pending(keychain).count, 1, "Another instance's unfinished save is left alone")
        XCTAssertTrue(keychain.items.contains {
            $0[kSecAttrCreator as String] as? NSNumber == KeychainReplace.creator
                && $0[kSecAttrAccount as String] as? String == "ada"
                && $0[kSecAttrSecurityDomain as String] as? String == Passwords.namespace(profileID: profile, dataDir: directory)
        })
        login(directory)
        keychain.items.append([kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.notnaki.vane.ai." + UserDefaults.suiteName(forDataDir: directory),
            kSecAttrAccount as String: KeychainReplace.placeholder(for: "openai"),
            kSecAttrCreator as String: KeychainReplace.pendingCreator,
            kSecValuePersistentRef as String: Data(UUID().uuidString.utf8)])
        XCTAssertTrue(Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations))
        XCTAssertEqual(pending(keychain).count, 1)
        XCTAssertEqual(pending(keychain).first?[kSecAttrSecurityDomain as String] as? String,
                       Passwords.namespace(profileID: profile, dataDir: other))
    }

    func testDefaultProfileMigrationSkipsEveryNamespacedNeighbor() {
        let keychain = TokenKeychain(), defaultID = ProfileManager.defaultID
        keychain.legacy(profile: defaultID, directory: nil)
        keychain.legacy(profile: UUID(), directory: nil)
        keychain.legacy(profile: defaultID, directory: directory)
        let own = store(keychain, profile: defaultID, directory: nil)
        found(own.read())
        XCTAssertTrue(own.deleteAll())
        XCTAssertEqual(keychain.items.count, 2)
    }

    func testNativeSecretReadFailureIsUnavailableAndNeverFallsBackToLegacy() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "replacement", password: "new-fixture"))
        keychain.legacy(profile: profile, directory: directory)
        keychain.secretReadStatus = errSecAuthFailed
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecAuthFailed) }
        else { XCTFail("Failed native read cannot become missing or a legacy fallback") }
        XCTAssertEqual(keychain.items.count, 2)
        keychain.secretReadStatus = nil
        found(own.read(), account: "replacement", token: "new-fixture")
    }

    func testMalformedLegacyAccountIsUnavailableRatherThanMissing() {
        let keychain = TokenKeychain(), own = store(keychain)
        keychain.legacy(profile: profile, directory: directory, account: "")
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecDecode) }
        else { XCTFail("An owned undecodable legacy token must not appear absent") }
        XCTAssertEqual(keychain.items.count, 1)
    }

    func testCorruptNativeValuePreservesLegacyWithoutExposingOrDeletingIt() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        keychain.items[0][kSecValueData as String] = Data("invalid-envelope".utf8)
        keychain.legacy(profile: profile, directory: directory)
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecDecode) }
        else { XCTFail("Malformed native storage is unavailable, never a fallback") }
        XCTAssertEqual(keychain.items.count, 2)
    }

    func testMigrationRacingReplacementReturnsDurableWinner() {
        let keychain = TokenKeychain(), own = store(keychain)
        keychain.legacy(profile: profile, directory: directory)
        keychain.beforeAdd = { XCTAssertTrue(own.save(account: "replacement", password: "new-fixture")) }
        found(own.read(), account: "replacement", token: "new-fixture")
        found(store(keychain).read(), account: "replacement", token: "new-fixture")
        XCTAssertEqual(keychain.items.count, 1)
    }

    func testForeignCreatorCollisionCannotBeUpdatedOrDeleted() {
        let keychain = TokenKeychain(), own = store(keychain)
        XCTAssertTrue(own.save(account: "foreign", password: "foreign-fixture"))
        keychain.items[0][kSecAttrCreator as String] = 123
        keychain.legacy(profile: profile, directory: directory)
        if case .unavailable(let status) = own.read() { XCTAssertEqual(status, errSecDuplicateItem) }
        else { XCTFail("Migration cannot replace another creator's generic-password item") }
        XCTAssertFalse(own.save(account: "fixture", password: "replacement"))
        XCTAssertEqual(keychain.items.count, 2)
        XCTAssertTrue(own.deleteAll())
        XCTAssertEqual(keychain.items.count, 1)
        XCTAssertEqual(keychain.items.first?[kSecAttrCreator as String] as? Int, 123)
    }

    func testPrivacyLeftoversEraseRemovesPasswordMirrorsUsingFakeKeychainOnly() {
        let keychain = TokenKeychain()
        let prefix = "io.github.notnaki.vane.icloud-secrets.v1.fixture."
        // With the API keys' baseline here, the keys missing after an erase would read as deleted.
        let removed = ["passwords", "passwords.payloads", "passwords.revisions", "passwords.baseline.device", "aiKeys.baseline.device"]
        let kept = ["aiKeys.payloads", "passwords-other", "unrelated", "passwords.reset-control"]
        for service in removed + kept {
            keychain.items.append([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: prefix + service,
                kSecAttrAccount as String: UUID().uuidString,
                kSecAttrSynchronizable as String: true,
                kSecValueData as String: Data("fake mirror payload".utf8),
                kSecValuePersistentRef as String: Data(service.utf8),
            ])
        }
        let base = keychain.operations
        var operations = base
        var mirrorReads = 0, mirrorDeletes = 0
        operations.copy = { query, result in
            let query = query as NSDictionary as! [String: Any]
            if query[kSecUseDataProtectionKeychain as String] as? Bool == true {
                mirrorReads += 1
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? String, kSecAttrSynchronizableAny as String)
                XCTAssertEqual(query[kSecReturnPersistentRef as String] as? Bool, true)
            }
            return base.copy(query as CFDictionary, result)
        }
        operations.delete = { query in
            let query = query as NSDictionary as! [String: Any]
            if query[kSecUseDataProtectionKeychain as String] as? Bool == true {
                mirrorDeletes += 1
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? String, kSecAttrSynchronizableAny as String)
                XCTAssertNotNil(query[kSecValuePersistentRef as String])
            }
            return base.delete(query as CFDictionary)
        }
        // Test instances never own the production iCloud mirror.
        Passwords.deleteEverything(dataDir: directory, keychain: operations)
        XCTAssertEqual(keychain.items.count, removed.count + kept.count)
        Passwords.deleteEverything(dataDir: nil, keychain: operations)
        XCTAssertEqual(Set(keychain.items.compactMap { $0[kSecAttrService as String] as? String }),
                       Set(kept.map { prefix + $0 }))
        XCTAssertEqual(mirrorReads, 1)
        XCTAssertEqual(mirrorDeletes, removed.count)
        // The other Macs are told that the copies in iCloud went.
        XCTAssertEqual(keychain.items.filter { $0[kSecAttrService as String] as? String == prefix + "passwords.reset-control" }.count, 2)
    }

    func testDefaultInstanceErasePreservesEveryIsolatedInstance() {
        let keychain = TokenKeychain()
        let own = store(keychain, profile: ProfileManager.defaultID, directory: nil)
        let sibling = store(keychain, profile: UUID(), directory: nil)
        let isolated = store(keychain)
        for token in [own, sibling, isolated] { XCTAssertTrue(token.save(account: "fixture", password: "old-fixture")) }
        keychain.legacy(profile: ProfileManager.defaultID, directory: nil)
        keychain.legacy(profile: UUID(), directory: nil)
        keychain.legacy(profile: profile, directory: directory)
        Passwords.deleteEverything(dataDir: nil, keychain: keychain.operations)
        XCTAssertEqual(keychain.items.count, 2)
        guard case .missing = own.read() else { return XCTFail("Default profile token was erased") }
        guard case .missing = sibling.read() else { return XCTFail("Other real profile token was erased") }
        found(isolated.read())
    }

    func testPasswordEraseDeletesOnlyItsOwnInstanceIncludingNativeTokens() {
        let keychain = TokenKeychain(), own = store(keychain), foreign = store(keychain, directory: "/tmp/other-instance")
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        XCTAssertTrue(foreign.save(account: "fixture", password: "old-fixture"))
        keychain.legacy(profile: profile, directory: directory)
        keychain.legacy(profile: profile, directory: "/tmp/other-instance")
        Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations)
        XCTAssertEqual(keychain.items.count, 2, "Foreign native and legacy items survive erasing this instance")
        guard case .missing = own.read() else { return XCTFail("Own token was erased") }
        found(foreign.read())
    }

    func testEraseReportsEnumerationAndCredentialDeletionFailures() {
        let keychain = TokenKeychain()
        keychain.copyStatus = errSecInteractionNotAllowed
        XCTAssertFalse(Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations))
        keychain.copyStatus = nil
        keychain.items.append([kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.notnaki.vane.ai." + UserDefaults.suiteName(forDataDir: directory),
            kSecAttrAccount as String: "orphan-chatgpt", kSecAttrSynchronizable as String: false])
        keychain.deleteStatus = errSecAuthFailed
        XCTAssertFalse(Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations))
        XCTAssertEqual(keychain.items.count, 1)
        keychain.deleteStatus = nil
        XCTAssertTrue(Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations))
        XCTAssertTrue(keychain.items.isEmpty)
    }

    func testEraseRemovesEveryAIAccountOnlyInItsExactService() {
        let keychain = TokenKeychain()
        let service = "io.github.notnaki.vane.ai." + UserDefaults.suiteName(forDataDir: directory)
        for name in [service, service + ".neighbor", "io.github.notnaki.vane.ai"] {
            for account in ["orphan-api", "orphan-chatgpt"] {
                keychain.items.append([kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: name, kSecAttrAccount as String: account,
                    kSecAttrSynchronizable as String: false, kSecValueData as String: Data("fixture".utf8)])
            }
        }
        Passwords.deleteEverything(dataDir: directory, keychain: keychain.operations)
        XCTAssertEqual(keychain.items.count, 4)
        XCTAssertFalse(keychain.items.contains { $0[kSecAttrService as String] as? String == service })
    }

    func testPasswordProfileDeleteRemovesNativeTokenWithoutDeletingNeighbor() {
        let keychain = TokenKeychain(), own = store(keychain), foreign = store(keychain, profile: UUID())
        XCTAssertTrue(own.save(account: "fixture", password: "old-fixture"))
        XCTAssertTrue(foreign.save(account: "fixture", password: "old-fixture"))
        Passwords.deleteAll(profileID: profile, dataDir: directory, keychain: keychain.operations)
        XCTAssertEqual(keychain.items.count, 1)
        guard case .missing = own.read() else { return XCTFail("Deleted profile token must not survive") }
        found(foreign.read())
    }
}
