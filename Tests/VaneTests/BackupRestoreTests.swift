import XCTest
@testable import vane
@testable import VaneExtensions
@testable import VaneSync
@testable import VanePasswords
import VaneCore

@MainActor final class BackupRestoreTests: XCTestCase {
    private enum Interrupted: Error { case now }
    private func fixture() throws -> BackupFixture {
        let f = try BackupFixture()
        addTeardownBlock { await MainActor.run { f.cleanup() } }
        _ = f.seed()
        return f
    }
    func testASecondRunningCopyIsNotTakenForDamagedData() throws {
        let f = try fixture()
        let directory = f.library.directory
        let running = try BackupDirectoryLock(directory)
        XCTAssertThrowsError(try BackupDirectoryLock(directory)) { XCTAssertTrue($0 is BackupRestore.InstanceInUse) }
        withExtendedLifetime(running) {}
    }
    private func rememberedSecurityDecisions(profileID: UUID) throws -> [String: Any] {
        let certificateScope = try XCTUnwrap(CertificateTrust.Scope(profileID: profileID, host: "accounts.example", port: 8443))
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let certificateKey = "certException.v2." + (try encoder.encode(certificateScope)).base64EncodedString()
            + "|" + String(repeating: "a", count: 64) + "|selfSigned"
        let site = try XCTUnwrap(SitePermissions.Scope(scheme: "https", host: "accounts.example", port: 8443, profileID: profileID))
        let profile = profileID.uuidString.lowercased()
        let access = ExtensionAccess(permissions: ["tabs", "scripting"], sites: ["https://accounts.example/*"])
        var decisions: [String: Any] = [certificateKey: true,
            "externalApp.v2.\(profile)." + Data(site.origin.utf8).base64EncodedString(): ["zoommtg"],
            "linkHandler.v1.\(profile)." + Data(site.origin.utf8).base64EncodedString(): Data("[]".utf8),
            ExtensionDebuggerAPI.backgroundKey + "." + UUID().uuidString.lowercased(): true,
            ProfileManager.defaultsKey(HTTPSOnly.exceptionsKey, profileID): ["accounts.example"],
            ProfileManager.defaultsKey(ExtensionConsent.baseKey, profileID):
                ["/Applications/Vane extensions/test-extension": try JSONEncoder().encode(access)]]
        for kind in [SitePermissions.Kind.camera, .microphone, .location] {
            decisions["sitePermission.v2.\(profile).\(kind.rawValue).https.8443.accounts.example"] = true
        }
        return decisions
    }
    func testRestoreReplacesOwnedDataRemovesAbsentFilesAndPreservesUnrelatedData() throws {
        let source = try fixture(), target = try fixture()
        let manager = source.seed(), work = manager.create(name: "Work")
        let board = try EaselStore(profileID: work.id, directory: source.root).create(title: "Ideas")
        source.defaults.set("new", forKey: "homepage")
        target.defaults.set("old", forKey: "homepage")
        target.defaults.set("device-local", forKey: "backup.lastPoint")
        try Data("unrelated".utf8).write(to: target.root.appendingPathComponent("keep.txt"))
        try target.write([Space](), name: "spaces.json")
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertEqual(target.defaults.string(forKey: "homepage"), "old")
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)
        XCTAssertEqual(target.defaults.string(forKey: "homepage"), "new")
        XCTAssertEqual(target.defaults.string(forKey: "backup.lastPoint"), "device-local")
        XCTAssertEqual(try Data(contentsOf: target.root.appendingPathComponent("keep.txt")), Data("unrelated".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.root.appendingPathComponent("spaces.json").path))
        XCTAssertEqual(EaselStore(profileID: work.id, directory: target.root).boards.first?.id, board.id)
        XCTAssertEqual(try restore.recoverAtLaunch(), .none)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.root.appendingPathComponent("Recovery/Points").path).filter { $0.hasSuffix(".vanebackup") }.count, 1)
    }
    func testBackupsLeaveOutSavedLoginIndexAndRestoreKeepsThisMacs() throws {
        let source = try fixture(), target = try fixture()
        let id = UUID()
        let lastUsed = ProfileManager.defaultsKey("passwordsLastUsed", id)
        let neverSaved = ProfileManager.defaultsKey("passwordsNeverSaved", id)
        source.defaults.set(["bank.example\nalice": 1.0], forKey: lastUsed)
        source.defaults.set(["mail.example"], forKey: neverSaved)
        target.defaults.set(["local.example\nbob": 2.0], forKey: lastUsed)
        let exported = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: source.library.currentPreferences(), format: nil) as? [String: Any])
        XCTAssertNil(exported[lastUsed]); XCTAssertNil(exported[neverSaved])
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)
        XCTAssertEqual(target.defaults.dictionary(forKey: lastUsed) as? [String: Double], ["local.example\nbob": 2.0])
        XCTAssertNil(target.defaults.object(forKey: neverSaved))
    }
    func testBackupsLeaveOutWhatExtensionsHoldButKeepTheTurnedOffLists() throws {
        let source = try fixture(), id = UUID()
        let left = [ExtensionUserScriptsAPI.storeKey, "extensionSettings"].map { ProfileManager.defaultsKey($0, id) }
        let kept = [ExtensionHost.disabledKey, ExtensionHost.deniedSitesKey].map { ProfileManager.defaultsKey($0, id) }
        for key in left + kept { source.defaults.set(["a"], forKey: key) }
        let exported = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: source.library.currentPreferences(), format: nil) as? [String: Any])
        XCTAssertEqual(left.filter { exported[$0] != nil }, [])
        XCTAssertEqual(kept.filter { exported[$0] == nil }, [])
    }
    func testRestoreInvalidatesOldFallbacksAndInterruptedRestoreRollsThemBack() throws {
        for interrupted in [false, true] {
            let source = try fixture(), target = try fixture()
            let session = target.root.appendingPathComponent("session.json")
            let sidecar = target.root.appendingPathComponent("spacestate.json")
            let bytes = try XCTUnwrap(Session.encode([[.init(url: "https://recovery.invalid/pre-restore")]]))
            try bytes.write(to: session.appendingPathExtension("previous"))
            try Data("{}".utf8).write(to: sidecar.appendingPathExtension("previous"))
            let restore = BackupRestore(library: target.library, checkpoint: { name in
                if interrupted && name == "preferences" { throw Interrupted.now }
            })
            try restore.prepare(source.library.capture(reason: .manual))
            if interrupted {
                XCTAssertThrowsError(try restore.recoverAtLaunch())
                XCTAssertEqual(try BackupRestore(library: target.library).recoverAtLaunch(), .rolledBack)
                XCTAssertEqual(try Data(contentsOf: session.appendingPathExtension("previous")), bytes)
                XCTAssertEqual(try Data(contentsOf: sidecar.appendingPathExtension("previous")), Data("{}".utf8))
            } else {
                XCTAssertEqual(try restore.recoverAtLaunch(), .restored)
                XCTAssertNil(RecoverySnapshots.read(session, valid: Session.readable))
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.appendingPathExtension("previous").path))
            }
        }
    }

    func testRestoredBoostScriptsRequireEnablingAgainWithoutLosingCodeOrStyles() throws {
        let source = try fixture(), target = try fixture()
        let manager = source.seed(), profileID = manager.active.id
        let origin = "https://accounts.example"
        var boost = SiteBoost()
        boost.css = "p { color: red; }"
        boost.script = "document.body.dataset.restoredBoost = 'ran';"
        boost.scriptEnabled = true
        SiteBoostStore(defaults: source.defaults).set(boost, origin: origin, profile: profileID)
        let incoming = try source.library.capture(reason: .manual)
        XCTAssertTrue(SiteBoostStore(defaults: source.defaults).get(origin: origin, profile: profileID).scriptEnabled)

        let restore = BackupRestore(library: target.library)
        try restore.prepare(incoming)
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)

        let restoredStore = SiteBoostStore(defaults: target.defaults)
        var restored = restoredStore.get(origin: origin, profile: profileID)
        XCTAssertEqual(restored.script, "document.body.dataset.restoredBoost = 'ran';")
        XCTAssertEqual(restored.css, "p { color: red; }")
        XCTAssertTrue(restored.enabled)
        XCTAssertFalse(restored.scriptEnabled, "Restored code must wait for an explicit enable in the destination profile.")
        XCTAssertFalse(restored.cssEnabled, "Restored CSS must wait for an explicit enable in the destination profile.")
        XCTAssertFalse(restored.style.contains("color: red"))

        restored.scriptEnabled = true
        restoredStore.set(restored, origin: origin, profile: profileID)
        XCTAssertTrue(restoredStore.get(origin: origin, profile: profileID).scriptEnabled,
                      "A user must still be able to enable the retained script normally.")
    }

    func testRestoredBoostKeepsOnlySingleSelectorHiddenEntries() throws {
        let source = try fixture(), target = try fixture()
        let profileID = source.seed().active.id
        let origin = "https://accounts.example", picked = "#main\\{x > div:nth-of-type(2)"
        let boost = SiteBoost(hidden: [picked, "x{} body{color:red} y"])
        source.defaults.set(try JSONEncoder().encode([origin: boost]), forKey: SiteBoostStore.key(profileID))

        let restore = BackupRestore(library: target.library)
        try restore.prepare(try source.library.capture(reason: .manual))
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)

        let data = try XCTUnwrap(target.defaults.data(forKey: SiteBoostStore.key(profileID)))
        let raw = try XCTUnwrap(try JSONDecoder().decode([String: SiteBoost].self, from: data)[origin])
        XCTAssertEqual(raw.hidden, [picked])
        XCTAssertTrue(raw.cssEnabled, "A Boost without custom CSS keeps its switch on.")
        XCTAssertFalse(SiteBoostStore(defaults: target.defaults).get(origin: origin, profile: profileID).style.contains("color:red"))
    }

    /// v0.3.1, opened again after a newer Vane, copies settings it does not know into its backups.
    func testABackupWithAnotherVersionsLocalSettingsRestoresWithoutThem() throws {
        let source = try fixture(), target = try fixture()
        _ = source.seed()
        source.defaults.set("new", forKey: "homepage")
        let own = try source.library.capture(reason: .manual)
        var preferences = try XCTUnwrap(PropertyListSerialization.propertyList(from: own.preferences, format: nil) as? [String: Any])
        preferences[WebApps.recordsKey] = ["another": ["name": "Mac"]]
        preferences["midiPortSecret"] = Data([1])
        let archive = BackupArchive(preferences: try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0),
                                    files: own.files)
        let restore = BackupRestore(library: target.library)
        try restore.prepare(archive)
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)
        XCTAssertEqual(target.defaults.string(forKey: "homepage"), "new")
        XCTAssertNil(target.defaults.object(forKey: WebApps.recordsKey))
        XCTAssertNil(target.defaults.object(forKey: "midiPortSecret"))
    }

    func testRestoreDiscardsRememberedSecurityDecisionsAcrossProfiles() throws {
        let source = try fixture(), target = try fixture()
        let manager = source.seed(), work = manager.create(name: "Work")
        var decisions: [String: Any] = [:]
        for profileID in [ProfileManager.defaultID, work.id] {
            decisions.merge(try rememberedSecurityDecisions(profileID: profileID)) { _, new in new }
        }
        decisions[PasswordFillGate.requiredKey] = false
        decisions[PasswordPaneLock.requiredKey] = false
        for (key, value) in decisions { source.defaults.set(value, forKey: key) }
        source.defaults.set("https://home.example", forKey: "homepage")
        source.defaults.set(false, forKey: "httpsOnly")
        source.defaults.set("ordinary setting", forKey: "httpsOnlyExceptionsLabel")
        let incoming = try source.library.capture(reason: .manual)
        let restore = BackupRestore(library: target.library)
        try restore.prepare(incoming)
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)

        for key in decisions.keys {
            XCTAssertNotNil(source.defaults.object(forKey: key), "The source retains its own approved decisions.")
            XCTAssertNil(target.defaults.object(forKey: key), "Imported security decisions require fresh consent: \(key)")
        }
        let folder = URL(fileURLWithPath: "/Applications/Vane extensions/test-extension")
        let access = ExtensionAccess(permissions: ["tabs", "scripting"], sites: ["https://accounts.example/*"])
        for profileID in [ProfileManager.defaultID, work.id] {
            let sourceApproval = ExtensionConsent.saved(for: folder, profileID: profileID, in: source.defaults)
            XCTAssertEqual(sourceApproval, access)
            let restoredApproval = ExtensionConsent.saved(for: folder, profileID: profileID, in: target.defaults)
            XCTAssertTrue(ExtensionConsent.Review(name: "Installed extension", requested: access,
                previous: restoredApproval, installing: false).needsApproval,
                "Managed code retained on disk must require a fresh permission review after restore.")
        }
        XCTAssertEqual(target.defaults.string(forKey: "homepage"), "https://home.example")
        XCTAssertEqual(target.defaults.object(forKey: "httpsOnly") as? Bool, false)
        XCTAssertEqual(target.defaults.string(forKey: "httpsOnlyExceptionsLabel"), "ordinary setting")
    }

    func testRestoreKeepsThisMacsExtensionState() throws {
        let source = try fixture(), target = try fixture()
        let work = source.seed().create(name: "Work")
        var keys: [String] = []
        for profileID in [ProfileManager.defaultID, work.id] {
            for base in BackupLibrary.localExtensionStateKeys {
                let key = ProfileManager.defaultsKey(base, profileID)
                keys.append(key)
                source.defaults.set("from the backup", forKey: key)
            }
        }
        let localDisabled = ProfileManager.defaultsKey(ExtensionHost.disabledKey, ProfileManager.defaultID)
        target.defaults.set(["/Applications/Vane extensions/turned-off"], forKey: localDisabled)
        source.defaults.set("https://home.example", forKey: "homepage")
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)

        for key in keys where key != localDisabled {
            XCTAssertNil(target.defaults.object(forKey: key), "Extension state follows this Mac: \(key)")
        }
        XCTAssertEqual(target.defaults.stringArray(forKey: localDisabled), ["/Applications/Vane extensions/turned-off"])
        XCTAssertEqual(target.defaults.string(forKey: "homepage"), "https://home.example")
    }

    func testRestoreKeepsOffEveryExtensionEitherSideTurnedOff() throws {
        let source = try fixture(), target = try fixture()
        let work = source.seed().create(name: "Work")
        let main = ProfileManager.defaultsKey(ExtensionHost.disabledKey, ProfileManager.defaultID)
        let other = ProfileManager.defaultsKey(ExtensionHost.disabledKey, work.id)
        source.defaults.set(["/extensions/a", "/extensions/b"], forKey: main)
        source.defaults.set(["/extensions/c"], forKey: other)
        target.defaults.set(["/extensions/b", "/extensions/d"], forKey: main)
        let sites = ProfileManager.defaultsKey(ExtensionHost.deniedSitesKey, ProfileManager.defaultID)
        source.defaults.set(["/extensions/a": ["*://a.example/*"], "/extensions/b": ["*://b.example/*"]], forKey: sites)
        target.defaults.set(["/extensions/b": ["*://c.example/*"]], forKey: sites)
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)

        XCTAssertEqual(target.defaults.stringArray(forKey: main), ["/extensions/a", "/extensions/b", "/extensions/d"])
        XCTAssertEqual(target.defaults.stringArray(forKey: other), ["/extensions/c"], "a new Mac keeps the backup's turned-off list")
        XCTAssertEqual(target.defaults.dictionary(forKey: sites) as? [String: [String]],
                       ["/extensions/a": ["*://a.example/*"], "/extensions/b": ["*://b.example/*", "*://c.example/*"]])
    }

    func testInterruptedRestoreRollsBackRememberedSecurityDecisionsExactly() throws {
        let source = try fixture(), target = try fixture()
        let decisions = try rememberedSecurityDecisions(profileID: target.seed().active.id)
        for (key, value) in decisions { target.defaults.set(value, forKey: key) }
        let restore = BackupRestore(library: target.library, checkpoint: { name in
            if name == "preferences" { throw Interrupted.now }
        })
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertThrowsError(try restore.recoverAtLaunch())
        XCTAssertEqual(try BackupRestore(library: target.library).recoverAtLaunch(), .rolledBack)
        for (key, value) in decisions {
            XCTAssertEqual(target.defaults.object(forKey: key) as? NSObject, value as? NSObject, key)
        }
    }

    func testSuccessfulDamagedRestoreRetainsRawDatabaseJournalsInRecoveryPoint() throws {
        let source = try fixture(), target = try fixture()
        let originals = ["vane.db": Data("broken db".utf8),
                         "vane.db-wal": Data("original wal".utf8),
                         "vane.db-shm": Data("original shm".utf8)]
        for (name, data) in originals { try data.write(to: target.root.appendingPathComponent(name)) }
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertEqual(try restore.recoverAtLaunch(), .restored)
        let point = try BackupCodec.read(XCTUnwrap(BackupRecovery(library: target.library).points().first?.url))
        XCTAssertNotNil(point.damage)
        for (name, data) in originals { XCTAssertEqual(point.files.first { $0.name == name }?.data, data, name) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.root.appendingPathComponent("Recovery/Pending").path))
        XCTAssertThrowsError(try target.library.validate(point))
        var disguised = point; disguised.damage = nil
        XCTAssertThrowsError(try BackupCodec.validate(disguised))
    }
    func testDamagedDatabaseAndWALRollBackExactly() throws {
        let source = try fixture(), target = try fixture()
        try Data("broken db".utf8).write(to: target.root.appendingPathComponent("vane.db"))
        try Data("original wal".utf8).write(to: target.root.appendingPathComponent("vane.db-wal"))
        let restore = BackupRestore(library: target.library, checkpoint: { name in
            if name == "preferences" { throw Interrupted.now }
        })
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertThrowsError(try restore.recoverAtLaunch())
        XCTAssertEqual(try BackupRestore(library: target.library).recoverAtLaunch(), .rolledBack)
        XCTAssertEqual(try Data(contentsOf: target.root.appendingPathComponent("vane.db")), Data("broken db".utf8))
        XCTAssertEqual(try Data(contentsOf: target.root.appendingPathComponent("vane.db-wal")), Data("original wal".utf8))
    }
    func testCancellationAndInvalidIncomingNeverChangeTheLibrary() throws {
        let source = try fixture(), target = try fixture()
        let before = try target.library.capture(reason: .manual)
        let restore = BackupRestore(library: target.library)
        var bad = try source.library.capture(reason: .manual); bad.files[0].data.append(1)
        XCTAssertThrowsError(try restore.prepare(bad))
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertThrowsError(try restore.prepare(source.library.capture(reason: .manual)))
        try restore.cancelPending()
        XCTAssertEqual(try restore.recoverAtLaunch(), .none)
        XCTAssertEqual(try target.library.capture(reason: .manual).files, before.files)
    }
    func testSymlinkRecoveryAndStagingFailureDoNotTouchOriginals() throws {
        let source = try fixture(), target = try fixture()
        try FileManager.default.createSymbolicLink(at: target.root.appendingPathComponent("Recovery"), withDestinationURL: source.root)
        XCTAssertThrowsError(try BackupRestore(library: target.library).prepare(source.library.capture(reason: .manual)))
        XCTAssertNoThrow(try target.library.capture(reason: .manual))
    }
    func testRollbackFailureRetainsJournalAndOriginals() throws {
        let source = try fixture(), target = try fixture()
        let restore = BackupRestore(library: target.library, checkpoint: { name in
            if name == "preferences" { throw Interrupted.now }
        })
        try restore.prepare(source.library.capture(reason: .manual))
        XCTAssertThrowsError(try restore.recoverAtLaunch())
        try FileManager.default.removeItem(at: target.root.appendingPathComponent("profiles.json"))
        try FileManager.default.createDirectory(at: target.root.appendingPathComponent("profiles.json"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try BackupRestore(library: target.library).recoverAtLaunch())
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.root.appendingPathComponent("Recovery/Pending/journal.plist").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.root.appendingPathComponent("Recovery/Pending/originals.plist").path))
    }
    func testInterruptedPreparationNeverPublishesPendingTransaction() throws {
        let source = try fixture(), target = try fixture()
        let before = try target.library.capture(reason: .manual)
        let restore = BackupRestore(library: target.library, stageCheckpoint: { throw Interrupted.now })
        XCTAssertThrowsError(try restore.prepare(source.library.capture(reason: .manual)))
        XCTAssertEqual(try BackupRestore(library: target.library).recoverAtLaunch(), .none)
        XCTAssertEqual(try target.library.capture(reason: .manual).files, before.files)
    }
    func testARecoveryPointCutOffByAQuitIsRemovedAtTheNextLaunch() throws {
        let target = try fixture(), points = target.root.appendingPathComponent("Recovery/Points")
        let point = try BackupRecovery(library: target.library).save(target.library.capture(reason: .automatic))
        let partial = points.appendingPathComponent(".backup-\(UUID().uuidString)")
        let file = target.root.appendingPathComponent(".backup-\(UUID().uuidString)"), other = target.root.appendingPathComponent(".backup-owner")
        for url in [partial, file, other] { try Data("part of a library".utf8).write(to: url) }
        XCTAssertEqual(try BackupRestore(library: target.library).recoverAtLaunch(), .none)
        for url in [partial, file] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        for url in [point.url, other] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
    }
    func testCorruptedStagedBytesNeverTouchCurrentLibrary() throws {
        let source = try fixture(), target = try fixture()
        let before = try target.library.capture(reason: .manual)
        let restore = BackupRestore(library: target.library)
        try restore.prepare(source.library.capture(reason: .manual))
        try Data("changed".utf8).write(to: target.root.appendingPathComponent("Recovery/Pending/incoming.vanebackup"))
        guard case .notApplied = try restore.recoverAtLaunch() else { return XCTFail("Nothing was replaced, so Vane opens as it was") }
        XCTAssertEqual(try target.library.capture(reason: .manual).files, before.files)
        XCTAssertEqual(try restore.recoverAtLaunch(), .none, "The next launch does not try again")
    }
}
