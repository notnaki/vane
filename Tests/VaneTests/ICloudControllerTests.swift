import XCTest
@testable import vane
@testable import VaneExtensions
@testable import VaneSync
import VaneCore

@MainActor final class ICloudControllerTests: XCTestCase {
    private func fixture() throws -> (URL, UserDefaults) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "vane-icloud-controller-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { try? FileManager.default.removeItem(at: directory); UserDefaults.dropScratchSuite(name) }
        return (directory, defaults)
    }
    func testAccountRebindQuarantinesUnappliedExtensionValues() async throws {
        let (directory, defaults) = try fixture()
        let profile = UUID()
        let namespace = ICloudExtensionNamespace(profileID: profile, extensionID: UUID().uuidString.lowercased())
        let incoming = try ICloudExtensionStorageAdapter.item(namespace: namespace, key: "secret", value: Data("123".utf8))
        let donor = try ICloudJournal(directory: directory.appendingPathComponent("donor"))
        try await donor.capture([incoming], enabled: [.extensionSyncData])
        let transport = ControllerCloud()
        transport.received = await donor.pending(enabled: [.extensionSyncData])
        let adapter = ICloudExtensionStorageAdapter(directory: directory, profileIDs: { [profile] },
            installed: { [] }, open: { _ in nil })
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport,
            adapters: [adapter], recovery: {})
        controller.setEnabled(true, for: .extensionSyncData)
        await controller.setMasterEnabled(true)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(adapter.pendingExtensionCount, 1)
        transport.received = []
        transport.accountName = "another-account"
        transport.sent = []
        await controller.mergeWithCurrentAccount()
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(transport.sent.isEmpty, "Unapplied values from the old account must not be uploaded")
        XCTAssertEqual(adapter.pendingExtensionCount, 0)
    }

    /// Both Macs have it from the Web Store. The one still on the older version keeps it, and
    /// must not send that back over the newer one, or the two would take turns for good.
    func testANewerStoreExtensionFromAnotherMacIsNotAnsweredWithTheOlderOne() async throws {
        let (directory, defaults) = try fixture()
        let profile = UUID(), webStore = try ChromeWebStore(input: String(repeating: "abcdefgh", count: 4))
        func install(_ version: String, on mac: String) throws -> ICloudPreferencesAdapter {
            let folder = directory.appendingPathComponent(mac), source = folder.appendingPathComponent("unpacked")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"Store","version":"\#(version)"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
            let store = ExtensionCodeStore(profileID: profile, directory: folder), none = ExtensionAccess(permissions: [], sites: [])
            let stage = try store.stage(source)
            try store.save([webStore.key: .init(identity: UUID().uuidString, revision: stage.revision, sourcePath: webStore.key, name: "Store",
                version: version, summary: "", required: none, optional: none, compatibility: [], store: webStore)])
            return ICloudPreferencesAdapter(directory: folder, defaults: defaults, profileIDs: { [profile] })
        }
        let transport = ControllerCloud()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport,
            adapters: [try install("1.9", on: "here")], recovery: {})
        for category in ICloudCategory.allCases { controller.setEnabled(category == .extensions, for: category) }
        await controller.setMasterEnabled(true)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(transport.sent.count, 1)
        let other = try ICloudJournal(directory: directory.appendingPathComponent("journal"))
        _ = try await other.merge(transport.sent)
        try await other.markApplied(await other.items(enabled: [.extensions]), enabled: [.extensions])
        try await other.capture(try await install("1.10", on: "there").capture([.extensions]), enabled: [.extensions])
        transport.received = await other.pending(enabled: [.extensions])
        XCTAssertEqual(transport.received.count, 1)
        transport.sent = []
        for _ in 0..<3 { await controller.syncNow() }
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testMasterDefaultsOffAndDoesNotContactCloud() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.syncNow()
        XCTAssertFalse(controller.masterEnabled)
        XCTAssertEqual(transport.calls, 0)
        XCTAssertNil(controller.lastSuccess)
    }
    func testAnUnseenVaneSyncsWhatWasJustChangedThenEveryTenthMinute() {
        XCTAssertEqual((0...30).filter { ICloudController.polls(unseen: $0) }, [0, 1, 2, 10, 20, 30])
    }
    func testSyncSwitchesAndIdentityStayOutOfPortableBackups() {
        XCTAssertTrue(BackupLibrary.isLocalPreference("icloud.enabled"))
        XCTAssertTrue(BackupLibrary.isLocalPreference(WebApps.recordsKey), "the web apps on this Mac")
        XCTAssertTrue(BackupLibrary.isLocalPreference("icloud.deviceID"))
        XCTAssertTrue(BackupLibrary.isLocalPreference("icloud.category.passwords"))
    }
    func testExtensionStorageIsExplicitOptInAndCanBeSelected() throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        XCTAssertFalse(controller.enabledCategories.contains(.extensionSyncData))
        controller.setEnabled(true, for: .extensionSyncData)
        XCTAssertTrue(controller.enabledCategories.contains(.extensionSyncData))
        XCTAssertNil(controller.lastError)
        controller.setEnabled(false, for: .extensionSyncData)
        controller.selectAll()
        XCTAssertTrue(controller.enabledCategories.contains(.extensionSyncData))
        XCTAssertFalse(controller.masterEnabled)
        XCTAssertEqual(transport.calls, 0)
    }
    func testRecoveryFailureDoesNotEnableOrUpload() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {
            throw ICloudFailure.storage("Recovery point failed")
        })
        await controller.setMasterEnabled(true)
        XCTAssertFalse(controller.masterEnabled)
        XCTAssertEqual(transport.calls, 0)
        XCTAssertEqual(controller.lastError, "Recovery point failed")
    }
    func testPendingRemovalPreventsEnablingAndLibraryFetch() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.pendingRemoval = true
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.setMasterEnabled(true)
        XCTAssertFalse(controller.masterEnabled)
        XCTAssertTrue(controller.pendingRemoval)
        XCTAssertEqual(transport.calls, 0, "Pending cleanup must be checked locally before cloud fetch/upload")
    }
    func testResumingConfirmedRemovalKeepsLibrarySyncOff() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.pendingRemoval = true
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.setMasterEnabled(true)
        await controller.resumeCloudRemoval()
        XCTAssertEqual(transport.resumes, 1)
        XCTAssertFalse(controller.pendingRemoval)
        XCTAssertFalse(controller.masterEnabled, "Cleanup completion is not permission to re-enable sync")
        XCTAssertEqual(transport.calls, 0)
    }
    func testConfirmedRemovalRejectsReenableBeforeReceiptIsWritten() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        transport.onRemove = {
            XCTAssertTrue(controller.busy)
            await controller.setMasterEnabled(true)
            await controller.mergeWithCurrentAccount()
            await controller.syncNow()
            XCTAssertFalse(controller.masterEnabled, "Confirmed removal must own sync admission before its first receipt exists")
        }
        await controller.removeCloudData([.bookmarks])
        XCTAssertFalse(controller.masterEnabled)
        XCTAssertFalse(controller.busy)
        XCTAssertTrue(transport.enabled.isEmpty, "Removal must not interleave an exchange that reuploads the library")
    }
    func testSecretsOnlyRemovalFinishesEarlierLibraryCleanup() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.pendingRemoval = true
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.removeCloudData([.passwords])
        XCTAssertEqual(transport.resumes, 1)
        XCTAssertFalse(transport.pendingRemoval)
        XCTAssertFalse(controller.pendingRemoval)
        XCTAssertNil(controller.lastError)
    }
    func testSecretsOnlyRemovalKeepsFailedEarlierLibraryCleanupVisible() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.pendingRemoval = true; transport.failResume = true
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.removeCloudData([.passwords])
        XCTAssertEqual(transport.resumes, 1)
        XCTAssertTrue(controller.pendingRemoval)
        XCTAssertTrue(transport.pendingRemoval)
        XCTAssertNotNil(controller.lastError)
        XCTAssertFalse(controller.masterEnabled)
    }
    func testRemovingDataHereIsNotReportedAsRemovedElsewhere() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.controls = [:]
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.setMasterEnabled(true)
        let synced = await (try ICloudJournal(directory: directory)).epochs
        XCTAssertNotNil(synced[.bookmarks])
        await controller.removeCloudData([.bookmarks])
        XCTAssertNil(controller.lastError)
        let removed = await (try ICloudJournal(directory: directory)).epochs
        XCTAssertNil(removed[.bookmarks], "This Mac's removal forgets the epoch it replaced")
        await controller.setMasterEnabled(true)
        XCTAssertTrue(controller.enabledCategories.contains(.bookmarks))
        XCTAssertEqual(controller.status, "Your selected data is up to date")
    }
    func testRemovalElsewhereNamesWhatWasRemoved() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.controls = [:]
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.setMasterEnabled(true)
        transport.controls?[.bookmarks] = UUID().uuidString
        await controller.syncNow()
        XCTAssertFalse(controller.enabledCategories.contains(.bookmarks))
        XCTAssertEqual(controller.status, "iCloud data for Bookmarks was removed on another Mac or in iCloud settings. Local copies are kept; review your choices to resume.")
    }
    func testFinishingAnInterruptedRemovalForgetsItsCategory() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(); transport.controls = [:]
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [], recovery: {})
        await controller.setMasterEnabled(true)
        transport.pendingRemoval = true; transport.pendingCategories = [.bookmarks]
        await controller.resumeCloudRemoval()
        XCTAssertNil(controller.lastError)
        let epochs = await (try ICloudJournal(directory: directory)).epochs
        XCTAssertNil(epochs[.bookmarks])
        await controller.setMasterEnabled(true)
        XCTAssertEqual(controller.status, "Your selected data is up to date")
    }
    func testCategoryDisabledDuringFetchCannotApplyLateResponse() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let adapter = ControllerAdapter()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        transport.onExchange = { controller.setEnabled(false, for: .bookmarks) }
        await controller.setMasterEnabled(true)
        XCTAssertEqual(adapter.applications, 0)
        XCTAssertNil(controller.lastSuccess)
        XCTAssertFalse(controller.enabledCategories.contains(.bookmarks))
    }
    func testDisabledCategoriesNeverReachAdapterOrTransport() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let adapter = ControllerAdapter()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        controller.setEnabled(false, for: .bookmarks)
        await controller.setMasterEnabled(true)
        XCTAssertEqual(adapter.captures, 0)
        XCTAssertFalse(transport.enabled.contains(.bookmarks))
        XCTAssertFalse(transport.enabled.contains(.passwords))
        XCTAssertFalse(transport.enabled.contains(.aiKeys))
    }
    func testApplyFailureDoesNotAdvanceSuccessOrAcknowledgeOutgoing() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud()
        let adapter = ControllerAdapter()
        adapter.failApply = true
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await controller.setMasterEnabled(true)
        XCTAssertNil(controller.lastSuccess)
        XCTAssertNotNil(controller.lastError)
        let journal = try ICloudJournal(directory: directory)
        let pending = await journal.pending(enabled: [.bookmarks])
        XCTAssertEqual(pending.count, 1)
    }
    func testARoundThatBringsNothingLeavesTheLibraryAlone() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(), adapter = ControllerAdapter()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await controller.setMasterEnabled(true)
        await controller.syncNow()
        XCTAssertNil(controller.lastError)
        let applied = adapter.applications, captured = adapter.captures
        for _ in 0..<3 { await controller.syncNow() }
        XCTAssertEqual(adapter.applications, applied)
        XCTAssertEqual(adapter.captures, captured + 3, "read once a round, for changes made here")
        XCTAssertEqual(controller.status, "Your selected data is up to date")

        // A change made here is sent, and one made elsewhere is applied.
        transport.sent = []
        adapter.title = "renamed"
        await controller.syncNow()
        XCTAssertEqual(transport.sent.map(\.id), ["local"])
        XCTAssertGreaterThan(adapter.applications, applied)
        await controller.syncNow()
        let donor = try ICloudJournal(directory: directory.appendingPathComponent("donor"))
        try await donor.capture([ICloudItem(category: .bookmarks, id: "there", profileID: nil, parentID: nil, fields: [:])], enabled: [.bookmarks])
        let before = adapter.applications
        transport.received = await donor.pending(enabled: [.bookmarks])
        await controller.syncNow()
        XCTAssertEqual(adapter.applications, before + 1)
        XCTAssertNil(controller.lastError)
        transport.received = []
        await controller.syncNow()
        let quiet = adapter.applications
        await controller.syncNow()
        XCTAssertEqual(adapter.applications, quiet)
        await controller.syncEverything()
        XCTAssertEqual(adapter.applications, quiet + 1, "the Sync Now button does it all")
    }

    func testAnItemDeletedElsewhereAndStillHereIsNotTakenAsDone() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(), adapter = ControllerAdapter()    // it keeps its one item, whatever is deleted
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await controller.setMasterEnabled(true)
        let other = try ICloudJournal(directory: directory.appendingPathComponent("other"))
        _ = try await other.merge(transport.sent)
        try await other.markApplied(await other.items(enabled: [.bookmarks]), enabled: [.bookmarks])
        try await other.capture([], enabled: [.bookmarks])
        transport.received = await other.pending(enabled: [.bookmarks])
        XCTAssertEqual(transport.received.compactMap(\.deletion).count, 1)
        await controller.syncNow()
        transport.received = []
        let before = adapter.applications
        await controller.syncNow()
        await controller.syncNow()
        XCTAssertEqual(adapter.applications, before + 2, "tried again each round")
        XCTAssertNil(controller.lastError)
    }
    /// Each sync applies every deletion there ever was. One of a page's favourite that is long gone
    /// took the name of a tab at that address with it, and the favourite if it was just added again.
    func testAFavouriteRemovedHereIsNotRemovedAgainEachSync() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(), adapter = FavouriteAdapter()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await controller.setMasterEnabled(true)
        adapter.isHere = false
        await controller.syncNow()
        XCTAssertNotNil(transport.sent.last?.deletion)
        await controller.syncEverything()
        XCTAssertEqual(adapter.deletions, 0)
        adapter.onApply = { adapter.isHere = true }
        await controller.syncEverything()
        adapter.onApply = nil
        await controller.syncNow()
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(adapter.deletions, 0)
        XCTAssertNil(try XCTUnwrap(transport.sent.last).deletion, "added while that sync ran, it is sent by the next")
    }
    /// The settings were reset and the data folder stayed. What was in them is lost here, not deleted.
    func testResetSettingsDeleteNothingElsewhere() async throws {
        let (directory, defaults) = try fixture(), reset = try fixture().1
        let transport = ControllerCloud(), adapter = FavouriteAdapter()
        let first = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await first.setMasterEnabled(true)
        XCTAssertEqual(transport.sent.map(\.category), [.favourites])
        transport.received = transport.sent
        transport.sent = []
        adapter.isHere = false
        let second = ICloudController(directory: directory, defaults: reset, transport: transport, adapters: [adapter], recovery: {})
        await second.setMasterEnabled(true)
        XCTAssertNil(second.lastError)
        XCTAssertTrue(transport.sent.isEmpty)
    }
    /// The profile list was missing and made again: its first profile has the name of a new one.
    func testAProfileListMadeAgainRenamesNothingElsewhere() async throws {
        let (directory, defaults) = try fixture()
        let transport = ControllerCloud(), adapter = ProfileAdapter()
        let first = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await first.setMasterEnabled(true)
        XCTAssertEqual(transport.sent.map(\.category), [.profiles])
        transport.received = transport.sent
        transport.sent = []
        adapter.name = "Personal"
        defaults.set(true, forKey: ProfileManager.madeAgain)
        let second = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await second.syncNow()
        XCTAssertNil(second.lastError)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(adapter.name, "Work")
        XCTAssertFalse(defaults.bool(forKey: ProfileManager.madeAgain))
    }
    /// Launched offline and quit: what other devices sent is not known yet, and not deleted here.
    func testQuittingBeforeTheAccountIsReachedDeletesNothingElsewhere() async throws {
        let (directory, defaults) = try fixture()
        let synced = ICloudController(directory: directory, defaults: defaults, transport: ControllerCloud(), adapters: [FavouriteAdapter()], recovery: {})
        synced.setEnabled(true, for: .favourites)
        await synced.setMasterEnabled(true)
        XCTAssertNil(synced.lastError)
        let transport = ControllerCloud(), adapter = FavouriteAdapter()
        transport.offline = true; adapter.isHere = false
        let next = ICloudController(directory: directory, defaults: defaults, transport: transport, adapters: [adapter], recovery: {})
        await next.syncNow()
        XCTAssertNotNil(next.lastError)
        let finished = await next.flushAndStop()
        XCTAssertTrue(finished)
        let journal = try ICloudJournal(directory: directory, deviceID: XCTUnwrap(defaults.string(forKey: "icloud.deviceID")))
        let deleted = await journal.deleted(enabled: [.favourites]), kept = await journal.items(enabled: [.favourites])
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(kept.count, 1)
    }
    func testRevocationCancelsInFlightAdapterWork() async throws {
        let (directory, defaults) = try fixture()
        let adapter = ControllerAdapter()
        let controller = ICloudController(directory: directory, defaults: defaults, transport: ControllerCloud(), adapters: [adapter], recovery: {})
        adapter.onApply = {
            controller.setEnabled(false, for: .bookmarks)
            try Task.checkCancellation()
        }
        await controller.setMasterEnabled(true)
        XCTAssertEqual(adapter.applications, 0, "Revoked asynchronous work must receive cancellation before local writes")
    }
}

@MainActor private final class ControllerCloud: ICloudTransport {
    var calls = 0
    var accountName = "test-account"
    var received: [ICloudRecord] = []
    var sent: [ICloudRecord] = []
    var enabled: Set<ICloudCategory> = []
    var onExchange: (() -> Void)?
    var onRemove: (() async -> Void)?
    var pendingRemoval = false
    var pendingCategories: Set<ICloudCategory> = []
    var resumes = 0
    var failResume = false
    /// Each category's namespace marker, as CloudKit's control records hold it. Nil leaves
    /// epochs out of the exchange altogether.
    var controls: [ICloudCategory: String]?
    func hasPendingRemovals() async throws -> Bool { pendingRemoval }
    func pendingRemovalCategories() async throws -> Set<ICloudCategory> { pendingCategories }
    func resumeRemovals() async throws {
        resumes += 1
        if failResume { throw ICloudFailure.storage("Earlier library removal is still pending") }
        replaceControls(pendingCategories)
        pendingRemoval = false; pendingCategories = []
    }
    var offline = false
    func account() async throws -> String {
        calls += 1
        if offline { throw ICloudFailure.unavailable("No connection") }
        return accountName
    }
    func exchange(pending: [ICloudRecord], enabled: Set<ICloudCategory>, state: Data?, epochs: [ICloudCategory: String],
                  persistState: @escaping @Sendable (Data) async throws -> Void) async throws -> ICloudExchange {
        calls += 1; self.enabled = enabled
        guard var controls else {
            sent += pending; onExchange?()
            return ICloudExchange(received: received, acknowledged: pending, state: Data("saved".utf8))
        }
        for category in enabled where controls[category] == nil { controls[category] = UUID().uuidString }
        self.controls = controls
        let current = controls.filter { enabled.contains($0.key) }
        let reset = Set(enabled.filter { epochs[$0] != nil && epochs[$0] != controls[$0] })
        if !reset.isEmpty { return ICloudExchange(state: Data("saved".utf8), reset: reset, epochs: current) }
        sent += pending; onExchange?()
        return ICloudExchange(received: received, acknowledged: pending, state: Data("saved".utf8), epochs: current)
    }
    func remove(_ categories: Set<ICloudCategory>) async throws {
        calls += 1; await onRemove?()
        replaceControls(categories.union(pendingCategories))
        pendingRemoval = false; pendingCategories = []
    }
    private func replaceControls(_ categories: Set<ICloudCategory>) {
        guard controls != nil else { return }
        for category in categories { controls?[category] = UUID().uuidString }
    }
}

@MainActor private final class ControllerAdapter: ICloudAdapter {
    let categories: Set<ICloudCategory> = [.bookmarks]
    var captures = 0
    var applications = 0
    var failApply = false
    var title = "title"
    var onApply: (() async throws -> Void)?
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        captures += 1
        return [ICloudItem(category: .bookmarks, id: "local", profileID: nil, parentID: nil, fields: ["title": Data(title.utf8)])]
    }
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        try await onApply?()
        applications += 1
        if failApply { throw ICloudFailure.storage("Local apply failed") }
    }
}

@MainActor private final class ProfileAdapter: ICloudAdapter {
    let categories: Set<ICloudCategory> = [.profiles]
    var name = "Work"
    private let profile = ProfileManager.defaultID
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        [ICloudItem(category: .profiles, id: profile.uuidString, profileID: profile, fields: ["name": try JSONEncoder().encode(name)])]
    }
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        if let data = items.first?.fields["name"] { name = try JSONDecoder().decode(String.self, from: data) }
    }
}
@MainActor private final class FavouriteAdapter: ICloudAdapter {
    let categories: Set<ICloudCategory> = [.favourites]
    var isHere = true
    var deletions = 0
    var onApply: (() -> Void)?
    private let item = ICloudItem(category: .favourites, id: "page", profileID: UUID(), fields: ["url": Data("\"https://a.example\"".utf8)])
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] { isHere ? [item] : [] }
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        deletions += deleted.count
        onApply?()
    }
}
