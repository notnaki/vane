import XCTest
@testable import vane

/// A file this build can't decode (a newer Vane's data after a downgrade, or a damaged
/// write) must survive the first save that replaces it.
@MainActor final class UnreadableStoreTests: XCTestCase {
    private let unreadable = Data(#"[{"from":"a newer Vane"}]"#.utf8)

    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func keptCopies(of file: URL) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(file.lastPathComponent + ".unreadable-") }
            .map { try Data(contentsOf: $0) }
    }

    func testUnreadableSpacesAreKeptBeforeTheDefaultSpaceReplacesThem() throws {
        let manager = ProfileManager(directory: try directory(), sandboxed: true)
        let file = ProfileManager.spacesURL(for: manager.active.id, in: manager.directory)
        try unreadable.write(to: file)

        XCTAssertEqual(manager.ensureSpaces(for: manager.active).count, 1, "The app still gets a usable Space")
        XCTAssertEqual(try keptCopies(of: file), [unreadable])
        XCTAssertTrue(manager.saveFailures.contains { $0.id == .unreadableSpaces(manager.active.id) })

        // Later saves read the repaired file and make no more copies.
        XCTAssertTrue(manager.saveSpaces([Space(name: "Next", profileID: manager.active.id)], for: manager.active.id))
        XCTAssertEqual(try keptCopies(of: file).count, 1)
    }

    func testUnreadableDownloadHistoryIsKeptBeforeTheNextSave() throws {
        let directory = try directory(), profile = UUID()
        let file = Downloads.listURL(for: profile, in: directory)
        try unreadable.write(to: file)

        let downloads = Downloads(profileID: profile, directory: directory, sandboxed: true)
        XCTAssertTrue(downloads.items.isEmpty)
        downloads.add(.init(name: "new.zip", state: "done"))
        XCTAssertEqual(try keptCopies(of: file), [unreadable])
        XCTAssertEqual(Downloads(profileID: profile, directory: directory, sandboxed: true).items.map(\.name), ["new.zip"])
        SnapshotPersistence.removeUnreadableCopies(of: file)
        XCTAssertTrue(try keptCopies(of: file).isEmpty)
    }

    func testClearingDownloadHistoryLeavesNoUnreadableCopy() throws {
        let directory = try directory(), profile = UUID()
        let file = Downloads.listURL(for: profile, in: directory)
        try unreadable.write(to: file)
        let downloads = Downloads(profileID: profile, directory: directory, sandboxed: true)
        downloads.add(.init(name: "new.zip", state: "done"))
        XCTAssertEqual(try keptCopies(of: file), [unreadable])

        downloads.clear()
        XCTAssertTrue(try keptCopies(of: file).isEmpty)
        XCTAssertTrue(Downloads(profileID: profile, directory: directory, sandboxed: true).items.isEmpty)
    }

    func testClearingUnreadDownloadHistoryMakesNoCopy() throws {
        let directory = try directory(), profile = UUID()
        let file = Downloads.listURL(for: profile, in: directory)
        try unreadable.write(to: file)
        Downloads(profileID: profile, directory: directory, sandboxed: true).clear()
        XCTAssertTrue(try keptCopies(of: file).isEmpty)
    }

    func testUnreadableBoostsAreKeptBeforeTheFirstEdit() async throws {
        let suite = "vane-unreadable-boosts-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profile = UUID(), key = SiteBoostStore.key(profile)
        defaults.set(unreadable, forKey: key)

        let store = SiteBoostStore(defaults: defaults)
        var boost = SiteBoost()
        boost.css = "p { color: red; }"
        store.set(boost, origin: "https://example.com", profile: profile)
        let kept = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(key + ".unreadable-") }
        XCTAssertEqual(kept.values.compactMap { $0 as? Data }, [unreadable])
        XCTAssertEqual(store.get(origin: "https://example.com", profile: profile).css, "p { color: red; }")

        // Reset keeps another copy; deleting the profile deletes every copy.
        defaults.set(unreadable, forKey: key)
        store.forget(profile: profile)
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key + ".unreadable-") }.count, 2)
        store.forget(profile: profile, deleting: true)
        let flushed = await store.flush()
        XCTAssertTrue(flushed)
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key + ".unreadable-") }.isEmpty)
    }

    func testDeletingAProfileRightAfterAnEditLeavesNoBoostCopy() async throws {
        let suite = "vane-unreadable-boosts-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profile = UUID(), key = SiteBoostStore.key(profile)
        defaults.set(unreadable, forKey: key)

        // The app's store debounces writes; the edit is still queued when deletion runs.
        let store = SiteBoostStore(defaults: defaults, background: true)
        var boost = SiteBoost()
        boost.css = "p { color: red; }"
        store.set(boost, origin: "https://example.com", profile: profile)
        store.forget(profile: profile, deleting: true)
        let flushed = await store.flush()
        XCTAssertTrue(flushed)
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key) }.isEmpty)
    }
}
