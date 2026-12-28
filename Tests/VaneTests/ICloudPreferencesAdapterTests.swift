import Foundation
import WebKit
import Synchronization
import XCTest
@testable import vane
@testable import VaneExtensions
@testable import VaneSync
import VaneCore

final class ICloudPreferencesAdapterTests: XCTestCase {
    func testExtensionFieldsDigestIgnoresOrderButNotBoundaries() {
        let digest = ICloudPreferencesAdapter.fieldsDigest
        XCTAssertEqual(digest(["a": Data("1".utf8), "b": Data("2".utf8)]), digest(["b": Data("2".utf8), "a": Data("1".utf8)]))
        XCTAssertNotEqual(digest(["a": Data("bc".utf8)]), digest(["ab": Data("c".utf8)]))
        XCTAssertNotEqual(digest(["a": Data("1".utf8)]), digest(["a": Data("2".utf8)]))
    }

    @MainActor private func fixture(_ body: @MainActor (URL, UserDefaults, UUID) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icloud-preferences-\(UUID())")
        let suite = "icloud-preferences-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.dropScratchSuite(suite); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await body(root, defaults, UUID())
    }

    @MainActor func testAllowlistedSettingsMergeIndependentlyAndNeverExportSecurityState() async throws {
        try await fixture { root, defaults, profile in
            defaults.set(24, forKey: "readerFontSize")
            defaults.set(false, forKey: "readerSerif")
            defaults.set("duckduckgo", forKey: "searchEngine")
            for key in ["extensionConsent.v1", "extensionBookmarks", "sitePermission.v2.camera", "downloadDirectory", "iCloud.masterEnabled", "AIKeys", "unknownFuturePreference"] {
                defaults.set("secret", forKey: key)
            }
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let captured = try await adapter.capture([.readerPreferences, .search])
            XCTAssertEqual(Set(captured.map(\.id)), ["readerFontSize", "readerSerif", "searchEngine"])
            defaults.set(17, forKey: "readerFontSize")
            defaults.set(true, forKey: "readerSerif")
            try await adapter.apply(captured.filter { $0.id == "readerFontSize" }, deleted: [], enabled: [.readerPreferences])
            XCTAssertEqual(defaults.integer(forKey: "readerFontSize"), 24)
            XCTAssertTrue(defaults.bool(forKey: "readerSerif"))
            let poison = ICloudItem(category: .search, id: "extensionConsent.v1", profileID: nil, parentID: nil,
                                   fields: ["value": try PropertyListSerialization.data(fromPropertyList: "poison", format: .binary, options: 0)])
            try await adapter.apply([poison], deleted: [], enabled: [.search])
            XCTAssertEqual(defaults.string(forKey: "extensionConsent.v1"), "secret")
        }
    }

    @MainActor func testDisabledCategoriesAndPrivateOrUnknownProfilesCannotMutateSettings() async throws {
        try await fixture { root, defaults, profile in
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile, Profile.incognito.id] })
            let value = try PropertyListSerialization.data(fromPropertyList: 1.5, format: .binary, options: 0)
            let host = try PropertyListSerialization.data(fromPropertyList: "example.com", format: .binary, options: 0)
            let rows = [profile, Profile.incognito.id, UUID()].map {
                ICloudItem(category: .siteSettings, id: $0.uuidString.lowercased() + "/siteZoom/" + ICloudIdentity.digest("example.com"), profileID: $0, parentID: nil, fields: ["host": host, "value": value])
            }
            try await adapter.apply(rows, deleted: [], enabled: [])
            XCTAssertNil(defaults.object(forKey: ProfileManager.defaultsKey("siteZoom", profile)))
            try await adapter.apply(rows, deleted: [], enabled: [.siteSettings])
            XCTAssertEqual(defaults.dictionary(forKey: ProfileManager.defaultsKey("siteZoom", profile))?["example.com"] as? Double, 1.5)
            XCTAssertNil(defaults.object(forKey: ProfileManager.defaultsKey("siteZoom", Profile.incognito.id)))
            let captured = try await adapter.capture([.siteSettings])
            XCTAssertEqual(captured.map(\.profileID), [profile])
        }
    }

    @MainActor func testSiteSettingImportAndDeletionPreserveOtherHosts() async throws {
        try await fixture { root, defaults, profile in
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let key = ProfileManager.defaultsKey("siteZoom", profile)
            defaults.set(["example.com": 1.5], forKey: key)
            let captured = try await adapter.capture([.siteSettings])
            defaults.set(["other.example": 0.75], forKey: key)
            try await adapter.apply(captured, deleted: [], enabled: [.siteSettings])
            XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: Double], ["example.com": 1.5, "other.example": 0.75])
            try await adapter.apply([], deleted: captured, enabled: [.siteSettings])
            XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: Double], ["other.example": 0.75])
        }
    }

    @MainActor func testShortcutPayloadDropsUnknownFieldsAndKeepsUnknownActions() async throws {
        try await fixture { root, defaults, profile in
            let binding = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Keybinding("x")))
            let table: [String: Any] = ["bindings": ["unknownAction": binding],
                "priorities": [:], "migrated": 2, "securityScopedBookmark": "secret"]
            defaults.set(try JSONSerialization.data(withJSONObject: table), forKey: "keybindings.v1")
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let rows = try await adapter.capture([.keyboardShortcuts])
            let plist = try PropertyListSerialization.propertyList(from: XCTUnwrap(rows.first?.fields["value"]), format: nil)
            let blob = try XCTUnwrap(plist as? Data)
            let portable = try XCTUnwrap(JSONSerialization.jsonObject(with: blob) as? [String: Any])
            XCTAssertNil(portable["securityScopedBookmark"])
            XCTAssertEqual((portable["bindings"] as? [String: Any])?.keys.map { $0 }, ["unknownAction"], "a newer Vane's shortcut is not one removed here")
        }
    }

    @MainActor func testExtensionPackageArrivesDisabledWithoutPermissionsPathsOrRuntimeData() async throws {
        try await fixture { root, defaults, profile in
            let sourceRoot = root.appendingPathComponent("source")
            let targetRoot = root.appendingPathComponent("target")
            let source = sourceRoot.appendingPathComponent("unpacked")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"Portable","version":"1","permissions":["storage","tabs"]}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
            try Data("console.log('portable');".utf8).write(to: source.appendingPathComponent("code.js"))
            let store = ExtensionCodeStore(profileID: profile, directory: sourceRoot)
            let stage = try store.stage(source)
            let record = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: stage.revision,
                sourcePath: "/private/local/source", name: "Portable", version: "1", summary: "",
                required: .init(permissions: ["storage", "tabs"], sites: []), optional: .init(permissions: [], sites: []), compatibility: [])
            try store.save([source.path: record])
            defaults.set([source.path: "local-grant"], forKey: ProfileManager.defaultsKey("extensionConsent.v1", profile))
            defaults.set(["vault": "local-secret"], forKey: "extension.storage.local")
            let sender = ICloudPreferencesAdapter(directory: sourceRoot, defaults: defaults, profileIDs: { [profile] })
            let captured = try await sender.capture([.extensions])
            XCTAssertEqual(captured.count, 1)
            let portable = try XCTUnwrap(captured.first).decode(ICloudPreferencesAdapter.ExtensionPackage.self)
            XCTAssertEqual(Set(portable.resources.keys), ["manifest.json", "code.js"])
            let wire = try JSONEncoder().encode(captured)
            XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("/private/local/source"))
            let receiver = ICloudPreferencesAdapter(directory: targetRoot, defaults: defaults, profileIDs: { [profile] })
            try await receiver.apply(captured, deleted: [], enabled: [.extensions])
            let imported = try ExtensionCodeStore(profileID: profile, directory: targetRoot).records()
            let installation = try XCTUnwrap(imported.first)
            XCTAssertEqual(installation.value.identity.lowercased(), record.identity.lowercased())
            XCTAssertTrue((defaults.stringArray(forKey: ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile)) ?? []).contains(installation.key))
            XCTAssertNil(ExtensionConsent.saved(for: URL(fileURLWithPath: installation.key), profileID: profile, in: defaults))
            XCTAssertNil(installation.value.nativeMessagingErrorCompatibilityVersion)
            XCTAssertEqual(try Data(contentsOf: ExtensionCodeStore(profileID: profile, directory: targetRoot).code(for: installation.value).appendingPathComponent("code.js")), Data("console.log('portable');".utf8))
            XCTAssertEqual(installation.value.usesSafariWebExtensionScheme, true)
            let target = ExtensionCodeStore(profileID: profile, directory: targetRoot)
            var legacy = installation.value
            legacy.usesSafariWebExtensionScheme = nil
            try target.save([installation.key: legacy])
            try Data("console.log('updated');".utf8).write(to: source.appendingPathComponent("code.js"))
            var updated = record
            updated.revision = try store.stage(source).revision
            try store.save([source.path: updated])
            let change = try await sender.capture([.extensions])
            try await receiver.apply(change, deleted: [], enabled: [.extensions])
            let replaced = try XCTUnwrap(target.records()[installation.key])
            XCTAssertNotEqual(replaced.revision, legacy.revision)
            XCTAssertNil(replaced.usesSafariWebExtensionScheme)
            XCTAssertEqual(replaced.installedAt, legacy.installedAt)
        }
    }

    @MainActor func testStoreInstallationIsKeptOnImportAndRemovedOnDeletion() async throws {
        try await fixture { root, defaults, profile in
            let source = try ChromeWebStore(input: String(repeating: "b", count: 32))
            let folder = root.appendingPathComponent("code")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"Cloud","version":"1"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
            let store = ExtensionCodeStore(profileID: profile, directory: root)
            let stage = try store.stage(folder)
            let none = ExtensionAccess(permissions: [], sites: [])
            let identity = UUID().uuidString
            var record = ExtensionCodeStore.Record(identity: identity, revision: stage.revision, sourcePath: folder.path,
                name: "Cloud", version: "1", summary: "", required: none, optional: none, compatibility: [], store: source)
            record.usesSafariWebExtensionScheme = true
            record.storeHostSuffix = source.id
            try store.save([source.key: record])
            let ids = ProfileManager.defaultsKey(ExtensionHost.identifiersKey, profile)
            let names = ProfileManager.defaultsKey(ExtensionHost.namesKey, profile)
            let hosts = ProfileManager.defaultsKey(ExtensionHost.schemeIDsKey, profile)
            defaults.set([source.key: identity], forKey: ids)
            defaults.set([source.key: "Cloud"], forKey: names)
            defaults.set([identity + "." + source.id], forKey: hosts)
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let rows = try await adapter.capture([.extensions])
            // Identical packages are ignored anyway: give the local copy a different revision.
            try Data("local".utf8).write(to: folder.appendingPathComponent("local.txt"))
            record.revision = try store.stage(folder).revision
            try store.save([source.key: record])
            try await adapter.apply(rows, deleted: [], enabled: [.extensions])
            let imported = try XCTUnwrap(store.records().first)
            XCTAssertEqual(imported.key, source.key)
            XCTAssertEqual(imported.value.revision, record.revision)
            XCTAssertEqual(defaults.dictionary(forKey: ids) as? [String: String], [source.key: identity])
            try await adapter.apply([], deleted: rows, enabled: [.extensions])
            XCTAssertTrue(try store.records().isEmpty)
            XCTAssertEqual(defaults.dictionary(forKey: ids)?.count, 0)
            XCTAssertEqual(defaults.stringArray(forKey: hosts), [])
        }
    }

    /// The copy another Mac sent arrives off; adding the extension from the Web Store here too
    /// left two rows with one identity, which stops every sync.
    @MainActor func testAStoreInstallationBesideItsSyncedCopyIsOneItem() async throws {
        try await fixture { root, defaults, profile in
            let source = try ChromeWebStore(input: String(repeating: "c", count: 32))
            let folder = root.appendingPathComponent("code")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = ExtensionCodeStore(profileID: profile, directory: root)
            let none = ExtensionAccess(permissions: [], sites: [])
            func record(_ version: String, store webStore: ChromeWebStore?) throws -> ExtensionCodeStore.Record {
                try Data(#"{"manifest_version":3,"name":"Twice","version":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
                var record = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: try store.stage(folder).revision, sourcePath: folder.path,
                    name: "Twice", version: version, summary: "", required: none, optional: none, compatibility: [], store: webStore)
                if webStore == nil { record.iCloudStoreID = source.id }
                return record
            }
            try store.save(["/icloud-extension/copy": record("1", store: nil), source.key: record("2", store: source)])
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let rows = try await adapter.capture([.extensions])
            XCTAssertEqual(rows.count, 1)
            let sent = try XCTUnwrap(rows.first).decode(ICloudPreferencesAdapter.ExtensionPackage.self)
            XCTAssertTrue(String(decoding: try XCTUnwrap(sent.resources["manifest.json"]), as: UTF8.self).contains(#""version":"2""#))
            try await adapter.apply([], deleted: rows, enabled: [.extensions])
            XCTAssertTrue(try store.records().isEmpty)
        }
    }

    /// Every update made on the Mac it came from turned the extension off here.
    @MainActor func testASyncedExtensionStaysOnThroughAnUpdateThatAsksForNothingMore() async throws {
        try await fixture { root, defaults, profile in
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let store = ExtensionCodeStore(profileID: profile, directory: root)
            let identity = UUID().uuidString, off = ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile)
            try await adapter.apply([packageItem(profile: profile, identity: identity)], deleted: [], enabled: [.extensions])
            let first = try XCTUnwrap(store.records().first)
            let source = URL(fileURLWithPath: first.key)
            XCTAssertEqual(defaults.stringArray(forKey: off), [first.key])
            // Turned on, with its access approved.
            defaults.set([String](), forKey: off)
            try ExtensionConsent.save(first.value.required, for: source, profileID: profile, in: defaults)
            try await adapter.apply([packageItem(profile: profile, identity: identity, code: "update")], deleted: [], enabled: [.extensions])
            XCTAssertNotEqual(try store.records()[first.key]?.revision, first.value.revision)
            XCTAssertEqual(defaults.stringArray(forKey: off), [])
            XCTAssertEqual(ExtensionConsent.saved(for: source, profileID: profile, in: defaults), first.value.required)
            // One that asks for more waits for the person.
            try await adapter.apply([packageItem(profile: profile, identity: identity, code: "more", permissions: #""storage","tabs""#)],
                                    deleted: [], enabled: [.extensions])
            XCTAssertEqual(defaults.stringArray(forKey: off), [first.key])
            XCTAssertNil(ExtensionConsent.saved(for: source, profileID: profile, in: defaults))
        }
    }

    @MainActor func testDamagedAndTraversalPackagesAreRejectedBeforeInstallation() async throws {
        try await fixture { root, defaults, profile in
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            for path in ["../escape", "/absolute", "code.js"] {
                let package = ICloudPreferencesAdapter.ExtensionPackage(identity: UUID().uuidString,
                    resources: [path: Data("code".utf8)], digests: [path: String(repeating: "0", count: 64)], safari: nil, storeID: nil)
                let item = ICloudItem(category: .extensions, id: profile.uuidString.lowercased() + "/" + package.identity.lowercased(), profileID: profile, parentID: nil,
                                      fields: try ICloudItem.encodedFields(package))
                try await adapter.apply([item], deleted: [], enabled: [.extensions])
            }
            XCTAssertTrue(try ExtensionCodeStore(profileID: profile, directory: root).records().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path))
        }
    }

    @MainActor func testSafariSourceRequiresItsVerifiedLocallyInstalledHost() async throws {
        try await fixture { root, defaults, profile in
            let source = SafariExtensionSource(appBundleID: "invalid.vane.icloud.missinghost",
                extensionBundleID: "invalid.vane.icloud.missinghost.extension", teamID: "AAAAAAAAAA",
                appPath: "/Applications/CloudOnlyMissingHost.app", signatureHash: String(repeating: "a", count: 64))
            let package = ICloudPreferencesAdapter.ExtensionPackage(identity: UUID().uuidString,
                resources: [:], digests: [:], safari: .init(source), storeID: nil)
            let item = ICloudItem(category: .extensions,
                id: profile.uuidString.lowercased() + "/" + package.identity.lowercased(), profileID: profile,
                parentID: nil, fields: try ICloudItem.encodedFields(package))
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let search = ICloudItem(category: .search, id: "searchEngine", profileID: nil, parentID: nil,
                fields: ["value": try PropertyListSerialization.data(fromPropertyList: "kagi", format: .binary, options: 0)])
            try await adapter.apply([item, search], deleted: [], enabled: [.extensions, .search])
            XCTAssertEqual(defaults.string(forKey: "searchEngine"), "kagi", "one app missing here does not stop the rest")
            XCTAssertTrue(try ExtensionCodeStore(profileID: profile, directory: root).records().isEmpty)
        }
    }

    @MainActor func testIncomingOversizedPreferenceRetainsCurrentValue() async throws {
        try await fixture { root, defaults, profile in
            defaults.set("google", forKey: "searchEngine")
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let item = ICloudItem(category: .search, id: "searchEngine", profileID: nil, parentID: nil,
                fields: ["value": Data(repeating: 0, count: ICloudLimits.inlineBytes + 1)])
            do { try await adapter.apply([item], deleted: [], enabled: [.search]); XCTFail("Oversize input must not overwrite a setting") }
            catch { }
            XCTAssertEqual(defaults.string(forKey: "searchEngine"), "google")
        }
    }

    @MainActor func testAValueOtherMacsCannotUseStaysHereWithoutStoppingSync() async throws {
        try await fixture { root, defaults, profile in
            defaults.set("about:blank", forKey: "homepage")
            defaults.set("google", forKey: "searchEngine")
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let items = try await adapter.capture([.search])
            XCTAssertEqual(items.first { $0.id == "homepage" }?.isUnsyncable, true, "present, so not a deletion")
            XCTAssertEqual(items.first { $0.id == "searchEngine" }?.isUnsyncable, false)

            let value = try PropertyListSerialization.data(fromPropertyList: "https://example.com", format: .binary, options: 0)
            try await adapter.apply([ICloudItem(category: .search, id: "homepage", profileID: nil, parentID: nil,
                                                fields: ["value": value])], deleted: [], enabled: [.search])
            XCTAssertEqual(defaults.string(forKey: "homepage"), "about:blank")
        }
    }

    /// Settings' Homepage field writes each letter; a sync in between must not rewrite it.
    @MainActor func testAHomepageBeingTypedStaysAsTyped() async throws {
        try await fixture { root, defaults, profile in
            defaults.set("exam", forKey: "homepage")
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            let items = try await adapter.capture([.search])
            XCTAssertEqual(items.first { $0.id == "homepage" }?.isUnsyncable, false)
            try await adapter.apply(items, deleted: [], enabled: [.search])
            XCTAssertEqual(defaults.string(forKey: "homepage"), "exam")
        }
    }

    @MainActor private final class ParserGate {
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?
        func hold() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        func open() { continuation?.resume(); continuation = nil }
        func waitUntilEntered() async throws {
            let deadline = Date().addingTimeInterval(5)
            while !entered {
                guard Date() < deadline else { throw ICloudFailure.invalid("The parser did not start before its test deadline.") }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    @MainActor private func packageItem(profile: UUID, identity: String = UUID().uuidString,
                                        code: String = "remote code", permissions: String = #""storage""#) throws -> ICloudItem {
        let resources = ["manifest.json": Data(#"{"manifest_version":3,"name":"Portable","version":"1","permissions":[\#(permissions)]}"#.utf8),
                         "code.js": Data(code.utf8)]
        let package = ICloudPreferencesAdapter.ExtensionPackage(identity: identity.lowercased(), resources: resources,
            digests: resources.mapValues { ICloudIdentity.digest(String(decoding: $0, as: UTF8.self)) }, safari: nil, storeID: nil)
        return ICloudItem(category: .extensions,
            id: profile.uuidString.lowercased() + "/" + identity.lowercased(), profileID: profile, parentID: nil,
            fields: try ICloudItem.encodedFields(package))
    }

    @MainActor func testChildOnlySitePreferenceCreatesOnlyAnOpaqueMissingProfile() async throws {
        try await fixture { root, defaults, profile in
            var profiles: [UUID] = []
            var ensured: [UUID] = []
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { profiles },
                ensureProfile: { id in ensured.append(id); profiles.append(id) })
            let item = ICloudItem(category: .siteSettings,
                id: profile.uuidString.lowercased() + "/siteZoom/" + ICloudIdentity.digest("example.com"),
                profileID: profile, parentID: nil, fields: [
                    "host": try PropertyListSerialization.data(fromPropertyList: "example.com", format: .binary, options: 0),
                    "value": try PropertyListSerialization.data(fromPropertyList: 1.5, format: .binary, options: 0)])
            try await adapter.apply([item], deleted: [], enabled: [.siteSettings])
            XCTAssertEqual(ensured, [profile])
            XCTAssertEqual(profiles, [profile])
            XCTAssertEqual(defaults.dictionary(forKey: ProfileManager.defaultsKey("siteZoom", profile))?["example.com"] as? Double, 1.5)
            let privateItem = ICloudItem(category: .siteSettings, id: item.id, profileID: Profile.incognito.id,
                parentID: nil, fields: item.fields)
            do { try await adapter.apply([privateItem], deleted: [], enabled: [.siteSettings]) } catch { }
            XCTAssertEqual(ensured, [profile], "Private identities must never reach placeholder creation")
        }
    }

    @MainActor func testLocalPreferenceEditDuringExtensionParsingSurvivesIncomingApply() async throws {
        try await fixture { root, defaults, profile in
            defaults.set(17, forKey: "readerFontSize")
            let gate = ParserGate()
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] },
                parseExtension: { url in await gate.hold(); return try await WKWebExtension(resourceBaseURL: url) })
            let baseline = try await adapter.capture([.readerPreferences, .extensions])
            let preference = ICloudItem(category: .readerPreferences, id: "readerFontSize", profileID: nil,
                parentID: nil, fields: ["value": try PropertyListSerialization.data(fromPropertyList: 24, format: .binary, options: 0)])
            let package = try packageItem(profile: profile)
            let task = Task { @MainActor in
                try await ICloudApplyContext.$baseline.withValue(Dictionary(uniqueKeysWithValues: baseline.map { ($0.key, $0) })) {
                    try await adapter.apply([preference, package], deleted: [], enabled: [.readerPreferences, .extensions])
                }
            }
            defer { gate.open() }
            try await gate.waitUntilEntered()
            defaults.set(20, forKey: "readerFontSize")
            gate.open()
            try await task.value
            XCTAssertEqual(defaults.integer(forKey: "readerFontSize"), 20)
        }
    }

    /// Both Macs installed it from the store: each keeps its own copy, on, and iCloud keeps the newest.
    @MainActor func testStoreExtensionUpdatedOnAnotherMacStaysOnHere() async throws {
        try await fixture { root, defaults, profile in
            let webStore = try ChromeWebStore(input: String(repeating: "abcdefgh", count: 4))
            @MainActor func install(_ version: String, on mac: String) throws -> ICloudPreferencesAdapter {
                let folder = root.appendingPathComponent(mac), source = folder.appendingPathComponent("unpacked-" + version)
                try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                try Data(#"{"manifest_version":3,"name":"Store","version":"\#(version)"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
                let store = ExtensionCodeStore(profileID: profile, directory: folder)
                let stage = try store.stage(source)
                try store.save([webStore.key: .init(identity: UUID().uuidString, revision: stage.revision, sourcePath: webStore.key, name: "Store",
                    version: version, summary: "", required: .init(permissions: [], sites: []), optional: .init(permissions: [], sites: []),
                    compatibility: [], store: webStore)])
                return ICloudPreferencesAdapter(directory: folder, defaults: defaults, profileIDs: { [profile] })
            }
            let older = try install("1.9", on: "older"), newer = try install("1.10", on: "newer")
            let incoming = try await newer.capture([.extensions])
            try await older.apply(incoming, deleted: [], enabled: [.extensions])
            let kept = try ExtensionCodeStore(profileID: profile, directory: root.appendingPathComponent("older")).records()
            XCTAssertEqual(kept.mapValues(\.version), [webStore.key: "1.9"])
            XCTAssertNotNil(kept[webStore.key]?.store)
            XCTAssertNil(defaults.stringArray(forKey: ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile)))
            @MainActor func upload(_ adapter: ICloudPreferencesAdapter, over base: [ICloudItem]) async throws -> [ICloudItem] {
                try await ICloudPreferencesAdapter.$extensionBaseline.withValue(Dictionary(uniqueKeysWithValues: base.map { ($0.key, $0) })) {
                    try await adapter.capture([.extensions])
                }
            }
            let held = try await upload(older, over: incoming)
            XCTAssertEqual(held, incoming, "An older copy is not sent back over a newer one")
            let updated = try await upload(newer, over: try await older.capture([.extensions]))
            XCTAssertEqual(updated, incoming)
        }
    }

    @MainActor func testLocalExtensionRevisionChangedWhileParserHeldSurvivesRemoteUpdate() async throws {
        try await fixture { root, defaults, profile in
            let identity = UUID().uuidString.lowercased()
            let initial = try packageItem(profile: profile, identity: identity, code: "initial code")
            let receiver = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] })
            try await receiver.apply([initial], deleted: [], enabled: [.extensions])
            let baseline = try await receiver.capture([.extensions])
            let incoming = try packageItem(profile: profile, identity: identity, code: "remote update")
            let gate = ParserGate()
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] },
                parseExtension: { url in await gate.hold(); return try await WKWebExtension(resourceBaseURL: url) })
            let task = Task { @MainActor in
                try await ICloudApplyContext.$baseline.withValue(Dictionary(uniqueKeysWithValues: baseline.map { ($0.key, $0) })) {
                    try await adapter.apply([incoming], deleted: [], enabled: [.extensions])
                }
            }
            defer { gate.open() }
            try await gate.waitUntilEntered()
            let store = ExtensionCodeStore(profileID: profile, directory: root)
            var records = try store.records()
            let current = try XCTUnwrap(records.first)
            let localSource = root.appendingPathComponent("local-edit")
            try FileManager.default.createDirectory(at: localSource, withIntermediateDirectories: true)
            let resources = try store.resources(in: store.code(for: current.value))
            for (path, data) in resources { try data.write(to: localSource.appendingPathComponent(path)) }
            try Data("local update".utf8).write(to: localSource.appendingPathComponent("code.js"))
            let localStage = try store.stage(localSource)
            var revised = current.value
            revised.revision = localStage.revision
            records[current.key] = revised
            try store.save(records)
            gate.open()
            try await task.value
            let retained = try XCTUnwrap(store.records()[current.key])
            XCTAssertEqual(retained.revision, localStage.revision)
            XCTAssertEqual(try Data(contentsOf: store.code(for: retained).appendingPathComponent("code.js")), Data("local update".utf8))
        }
    }

    @MainActor func testAdmissionRevocationWhileParserHeldPreventsExtensionCommit() async throws {
        try await fixture { root, defaults, profile in
            let gate = ParserGate(), admission = ICloudAdmission()
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { [profile] },
                parseExtension: { url in await gate.hold(); return try await WKWebExtension(resourceBaseURL: url) })
            let package = try packageItem(profile: profile)
            let task = Task { @MainActor in
                try await ICloudApplyContext.$admission.withValue(admission) {
                    try await adapter.apply([package], deleted: [], enabled: [.extensions])
                }
            }
            defer { gate.open() }
            try await gate.waitUntilEntered()
            admission.revoke()
            gate.open()
            do { try await task.value; XCTFail("Revoked import must not commit") } catch { }
            XCTAssertTrue(try ExtensionCodeStore(profileID: profile, directory: root).records().isEmpty)
            XCTAssertNil(defaults.object(forKey: ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile)))
        }
    }

    @MainActor func testProfileRetiredWhileParserHeldIsNotRecreated() async throws {
        try await fixture { root, defaults, profile in
            let gate = ParserGate()
            var profiles = [profile]
            final class Flag { var on = false }
            let retired = Flag()
            let adapter = ICloudPreferencesAdapter(directory: root, defaults: defaults, profileIDs: { profiles },
                ensureProfile: { id in
                    guard !retired.on else { throw CancellationError() }
                    if !profiles.contains(id) { profiles.append(id) }
                }, parseExtension: { url in await gate.hold(); return try await WKWebExtension(resourceBaseURL: url) })
            let package = try packageItem(profile: profile)
            let task = Task { @MainActor in try await adapter.apply([package], deleted: [], enabled: [.extensions]) }
            defer { gate.open() }
            try await gate.waitUntilEntered()
            retired.on = true; profiles = []
            gate.open()
            do { try await task.value; XCTFail("A retired profile must not be recreated by an old import") } catch { }
            XCTAssertTrue(profiles.isEmpty)
            XCTAssertTrue(try ExtensionCodeStore(profileID: profile, directory: root).records().isEmpty)
        }
    }
}
