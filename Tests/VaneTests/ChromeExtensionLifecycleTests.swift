import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

@MainActor final class ChromeExtensionLifecycleTests: XCTestCase {
    private var profile: UUID!
    private var folder: URL!
    private var source: ChromeWebStore!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        source = try ChromeWebStore(input: String(repeating: "a", count: 32))
        folder = Store.directory.appendingPathComponent("store-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(version: "1.0")
    }

    override func tearDown() async throws {
        let host = ExtensionHost.host(for: profile)
        for entry in host.entries { try? host.remove(folder: entry.path) }
        ExtensionHost.forget(profile)
        for key in [ExtensionHost.baseKey, ExtensionHost.identifiersKey, ExtensionHost.namesKey,
                    ExtensionHost.disabledKey, ExtensionHost.bookmarksKey, ExtensionConsent.baseKey, ExtensionPins.key] {
            UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey(key, profile))
        }
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func write(version: String, permissions: [String] = ["storage"]) throws {
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Store Fixture", "description": "Store lifecycle test", "version": version, "permissions": permissions, "options_ui": ["page": "options.html"]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<title>Store options</title>".utf8).write(to: folder.appendingPathComponent("options.html"))
    }

    @discardableResult private func install(_ host: ExtensionHost, automatic: Bool = false,
        review: @escaping @MainActor (ExtensionConsent.Review) -> Bool = { _ in true }) async throws -> Bool {
        let folder = folder!
        return try await host.installStore(source, automatic: automatic, fetch: { _, _ in folder }, review: review)
    }

    func testStoreIdentitySurvivesUpdateAndSourceDeletion() async throws {
        let host = ExtensionHost.host(for: profile)
        let accepted = try await install(host)
        XCTAssertTrue(accepted)
        XCTAssertEqual(host.installed.first?.uniqueIdentifier, source.id)
        let origin = try XCTUnwrap(host.installed.first?.baseURL)
        let uuid = try XCTUnwrap(host.records[source.key]?.identity)
        XCTAssertEqual(origin.host, uuid.lowercased() + "." + source.id)
        XCTAssertTrue(host.extensionHosts.contains(try XCTUnwrap(origin.host)))
        host.togglePin(source.key)
        try write(version: "2.0")
        let updated = try await install(host)
        XCTAssertTrue(updated)
        XCTAssertEqual(host.entries.count, 1)
        XCTAssertEqual(host.installed.first?.uniqueIdentifier, source.id)
        XCTAssertEqual(host.installed.first?.baseURL, origin)
        XCTAssertEqual(host.pins, [source.key])
        XCTAssertEqual(host.entries.first?.storeID, source.id)
        try FileManager.default.removeItem(at: folder)
        ExtensionHost.forget(profile)
        let restored = ExtensionHost.host(for: profile)
        let deadline = ContinuousClock.now + .seconds(5)
        while restored.entries.contains(where: \.busy), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(restored.installed.first?.webExtension.version, "2.0")
        XCTAssertEqual(restored.installed.first?.uniqueIdentifier, source.id)
    }

    func testAFirstInstallForgetsWhatAFailedOneLeft() async throws {
        let host = ExtensionHost.host(for: profile), id = source.id
        ExtensionStartup.update(owner: id, profileID: profile) { $0.installed = true }
        _ = try await install(host)
        XCTAssertFalse(ExtensionStartup.state(owner: id, profileID: profile).installed)
    }

    /// Beside the copy iCloud sent, off as it arrives, it was a second entry. One that has run
    /// here keeps what it saved, and its entry.
    func testAStoreInstallReplacesTheUnusedCopyFromICloud() async throws {
        let codes = ExtensionCodeStore(profileID: profile), copy = "/icloud-extension/copy"
        let record = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: try codes.stage(folder).revision,
            sourcePath: folder.path, name: "Store Fixture", version: "1.0", summary: "",
            required: ExtensionAccess(permissions: ["storage"], sites: []), optional: ExtensionAccess(permissions: [], sites: []),
            compatibility: [], iCloudStoreID: source.id)
        try codes.save([copy: record])
        UserDefaults.vane.set([copy], forKey: ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile))
        let host = ExtensionHost.host(for: profile)
        XCTAssertEqual(host.entries.map(\.path), [copy])
        let saved = try XCTUnwrap(ExtensionHost.storageFolder(of: host.controller, runtimeID: record.identity.lowercased()))
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        _ = try await install(host)
        XCTAssertEqual(Set(host.entries.map(\.path)), [copy, source.key])
        try FileManager.default.removeItem(at: saved)
        try write(version: "2.0")
        _ = try await install(host)
        XCTAssertEqual(host.entries.map(\.path), [source.key])
        XCTAssertEqual(try codes.records().keys.sorted(), [source.key])
    }

    func testStoreUpdatePreservesAnExistingUUIDOnlyHost() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        try await host.setEnabled(false, for: source.key)
        var legacy = try XCTUnwrap(host.records[source.key])
        legacy.storeHostSuffix = nil
        host.safariSchemeIDs = [legacy.identity]
        ExtensionHost.forget(profile)
        try ExtensionCodeStore(profileID: profile).save([source.key: legacy])
        let restored = ExtensionHost.host(for: profile)
        let origin = try XCTUnwrap(restored.baseURL(of: source.key))
        XCTAssertEqual(origin.host, legacy.identity.lowercased())
        try write(version: "2.0")
        _ = try await install(restored, automatic: true)
        XCTAssertEqual(restored.baseURL(of: source.key), origin)
        try await restored.setEnabled(true, for: source.key)
        XCTAssertEqual(restored.installed.first?.baseURL, origin)
    }

    func testAutomaticUpdateDoesNotGrantAddedAccess() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        try write(version: "2.0", permissions: ["storage", "tabs"])
        let declined = try await install(host, automatic: true, review: { review in
            XCTAssertTrue(review.needsApproval)
            XCTAssertTrue(review.requested.permissions.contains("tabs"))
            return false
        })
        XCTAssertFalse(declined)
        XCTAssertEqual(host.installed.first?.webExtension.version, "1.0")
        XCTAssertEqual(host.entries.first?.requiredAccess?.permissions, ["storage"])
        XCTAssertNotNil(host.entries.first?.failure)
        let reviewed = try await install(host)
        XCTAssertTrue(reviewed)
        XCTAssertEqual(host.installed.first?.webExtension.version, "2.0")
    }

    func testAutomaticSameAccessUpdateAndDisabledState() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        try write(version: "1.1")
        let automatic = try await install(host, automatic: true, review: { _ in XCTFail("Same-access update should not prompt"); return false })
        XCTAssertTrue(automatic)
        try await host.setEnabled(false, for: source.key)
        try write(version: "1.2")
        let disabledUpdate = try await install(host, automatic: true)
        XCTAssertTrue(disabledUpdate)
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertEqual(host.entries.first?.version, "1.2")
        XCTAssertEqual(host.entries.first?.status, "Disabled")
        try write(version: "1.0")
        let downgrade = try await install(host)
        XCTAssertFalse(downgrade)
        XCTAssertEqual(host.entries.first?.version, "1.2")
    }

    func testAnAutomaticUpdateDownloadsOnlyWhatIsNew() async throws {
        let host = ExtensionHost.host(for: profile), folder = folder!
        _ = try await install(host)
        let current = try await host.installStore(source, automatic: true, latest: { _ in "1.0" }, fetch: { _, _ in
            XCTFail("Downloaded what is installed already"); return folder
        }, review: { _ in false })
        XCTAssertFalse(current)
        XCTAssertNotNil(host.records[source.key]?.store?.checkedAt)
        try write(version: "2.0")
        let updated = try await host.installStore(source, automatic: true, latest: { _ in "2.0" }, fetch: { _, _ in folder },
            review: { _ in false })
        XCTAssertTrue(updated)
        XCTAssertEqual(host.installed.first?.webExtension.version, "2.0")
    }

    func testUninstallDeletesPersistentStorageWithoutReinstallationIncludingDisabledExtension() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let context = try XCTUnwrap(host.installed.first)
        let web = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        web.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
        try await compatibilityWait { !web.isLoading && web.title == "Store options" }
        _ = try await web.callAsyncJavaScript("await browser.storage.local.set({secret:'fixture'}); await browser.storage.sync.set({secret:'fixture'}); return true;",
            arguments: [:], in: nil, contentWorld: .page)
        web.stopLoading()
        try host.disable(source.key)
        let before = await host.controller.dataRecords(ofTypes: [.local, .synchronized])
        XCTAssertTrue(before.contains { $0.uniqueIdentifier == context.uniqueIdentifier && $0.totalSizeInBytes > 0 })
        try host.remove(folder: source.key)
        let deadline = ContinuousClock.now + .seconds(5)
        var remaining = true
        repeat {
            let records = await host.controller.dataRecords(ofTypes: [.local, .synchronized])
            remaining = records.contains { $0.uniqueIdentifier == context.uniqueIdentifier && $0.totalSizeInBytes > 0 }
            if remaining { try await Task.sleep(for: .milliseconds(20)) }
        } while remaining && ContinuousClock.now < deadline
        XCTAssertFalse(remaining, "Uninstall must delete storage even when the extension is never installed again")
    }

    /// What it registered by itself: WebKit's data types do not include it.
    func testReinstallingStartsWithoutTheOldRulesAndScripts() async throws {
        try write(version: "1.0", permissions: ["storage", "declarativeNetRequest", "scripting"])
        try Data("true;".utf8).write(to: folder.appendingPathComponent("added.js"))
        let host = ExtensionHost.host(for: profile)
        func registered(_ script: String) async throws -> String? {
            let context = try XCTUnwrap(host.installed.first)
            let web = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
            defer { web.stopLoading() }
            web.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
            try await compatibilityWait { !web.isLoading && web.title == "Store options" }
            return try await web.callAsyncJavaScript(script + """
                return [(await browser.declarativeNetRequest.getDynamicRules()).length,
                        (await browser.scripting.getRegisteredContentScripts()).length].join();
                """, arguments: [:], in: nil, contentWorld: .page) as? String
        }
        _ = try await install(host)
        let before = try await registered("""
            await browser.declarativeNetRequest.updateDynamicRules({ addRules: [{ id: 1, action: { type: 'block' }, condition: { urlFilter: 'ads' } }] });
            await browser.scripting.registerContentScripts([{ id: 'a', js: ['added.js'], matches: ['https://store.test/*'] }]);
            """)
        XCTAssertEqual(before, "1,1")
        try host.remove(folder: source.key)
        _ = try await install(host)
        let after = try await registered("")
        XCTAssertEqual(after, "0,0")
    }

    func testProfileDeletionPurgeDeletesPersistentStorage() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let context = try XCTUnwrap(host.installed.first)
        let web = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        web.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
        try await compatibilityWait { !web.isLoading && web.title == "Store options" }
        _ = try await web.callAsyncJavaScript("await browser.storage.local.set({secret:'fixture'}); return true;",
            arguments: [:], in: nil, contentWorld: .page)
        web.stopLoading()
        let stored: (WKWebExtensionController) async -> Bool = { controller in
            await controller.dataRecords(ofTypes: [.local, .synchronized])
                .contains { $0.uniqueIdentifier == context.uniqueIdentifier && $0.totalSizeInBytes > 0 }
        }
        let before = await stored(host.controller)
        XCTAssertTrue(before)
        await ExtensionHost.removePersistentData(for: profile)
        let after = await stored(host.controller)
        XCTAssertFalse(after, "Deleting a profile must erase its extensions' storage")
    }

    func testRemoveDuringDownloadCannotResurrectInstallation() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let source = source!, folder = folder!
        let task = Task {
            try await host.installStore(source, fetch: { _, _ in
                for await _ in stream { break }
                return folder
            }, review: { _ in true })
        }
        // Bounded: an install that fails before it is busy hung CI shard 4 for 20 min (run 46043672056).
        try await compatibilityWait { host.entries.contains(where: \.busy) }
        try host.remove(folder: source.key)
        continuation.finish()
        do { _ = try await task.value; XCTFail("Removed installation must cancel") }
        catch is CancellationError { }
        XCTAssertTrue(host.entries.isEmpty)
        XCTAssertTrue(host.installed.isEmpty)
    }

    func testPrivateProfileCannotFetchStorePackages() async throws {
        let host = ExtensionHost.host(for: Profile.incognito.id)
        do {
            _ = try await host.installStore(source, fetch: { _, _ in XCTFail("Private install fetched a package"); throw CancellationError() }, review: { _ in true })
            XCTFail("Private installs must be rejected")
        } catch is CancellationError { }
        XCTAssertTrue(host.entries.isEmpty)
    }

    func testExplicitStoreInstallRepairsUnreadableMetadataWithoutChangingOrigin() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let origin = host.installed.first?.baseURL
        ExtensionHost.forget(profile)
        let store = ExtensionCodeStore(profileID: profile)
        try Data("corrupt".utf8).write(to: store.root.appendingPathComponent("installations.json"))
        let restored = ExtensionHost.host(for: profile)
        XCTAssertEqual(restored.entries.first?.storeID, source.id)
        XCTAssertTrue(restored.installed.isEmpty)
        var reviewed = false
        let accepted = try await install(restored, review: { review in
            reviewed = true; XCTAssertTrue(review.needsApproval); return true
        })
        XCTAssertTrue(accepted)
        XCTAssertTrue(reviewed)
        XCTAssertEqual(restored.installed.first?.baseURL, origin)
        XCTAssertNil(restored.entries.first?.failure)
    }

    func testExplicitSameVersionUpdateRepairsMissingCodeWithoutChangingOrigin() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let origin = host.installed.first?.baseURL
        ExtensionHost.forget(profile)
        let store = ExtensionCodeStore(profileID: profile)
        let record = try XCTUnwrap(store.records()[source.key])
        try FileManager.default.removeItem(at: store.code(for: record).appendingPathComponent("manifest.json"))
        let restored = ExtensionHost.host(for: profile)
        let deadline = ContinuousClock.now + .seconds(5)
        while restored.entries.contains(where: \.busy), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(restored.installed.isEmpty)
        var reviewed = false
        let accepted = try await install(restored, review: { review in
            reviewed = true; XCTAssertTrue(review.updating); return true
        })
        XCTAssertTrue(accepted)
        XCTAssertTrue(reviewed)
        XCTAssertEqual(restored.installed.first?.baseURL, origin)
        XCTAssertNil(restored.entries.first?.failure)
    }

    func testSuccessfulUnchangedCheckClearsResolvedAttentionWithoutReplacingHealthyCode() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await install(host)
        let store = ExtensionCodeStore(profileID: profile)
        let revision = try XCTUnwrap(store.records()[source.key]?.revision)
        try write(version: "2.0", permissions: ["storage", "tabs"])
        _ = try await install(host, automatic: true, review: { _ in false })
        XCTAssertNotNil(host.entries.first?.failure)
        // The store withdrew the permission-increasing release; the accepted version is current again.
        try write(version: "1.0")
        let changed = try await install(host)
        XCTAssertFalse(changed)
        XCTAssertNil(host.entries.first?.failure)
        XCTAssertEqual(try store.records()[source.key]?.revision, revision)
    }
}
