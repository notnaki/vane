import Foundation
import Darwin
import XCTest
@testable import vane
@testable import VaneExtensions

final class ExtensionCodeStoreTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var store: ExtensionCodeStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("extension-code-store-\(UUID())")
        source = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        store = ExtensionCodeStore(profileID: UUID(), directory: directory)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// Review, icon and load all read a Safari extension's manifest from where staging froze it.
    func testResourcesFolderIsWhereStagingPutTheManifest() throws {
        let resources = source.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3}"#.utf8).write(to: resources.appendingPathComponent("manifest.json"))
        let stage = try store.stage(source, appExtension: true)
        var record = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: stage.revision, sourcePath: source.path,
            name: "Safari", version: "1", summary: "", required: .init(permissions: [], sites: []),
            optional: .init(permissions: [], sites: []), compatibility: [],
            safari: SafariExtensionSource(appBundleID: "com.example.app", extensionBundleID: "com.example.app.ext",
                                          teamID: "ABCDE12345", appPath: "/Applications/Example.app",
                                          signatureHash: String(repeating: "a", count: 40)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.resources(for: record).appendingPathComponent("manifest.json").path))
        XCTAssertEqual(store.bundle(for: record)?.appendingPathComponent("Contents/Resources", isDirectory: true), store.resources(for: record))
        record.safari = nil
        XCTAssertNil(store.bundle(for: record))
        XCTAssertEqual(store.resources(for: record), store.code(for: record))
    }

    func testNativeErrorApprovalMetadataRoundTripsOnlyInItsProfile() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "identity": UUID().uuidString, "revision": UUID().uuidString,
            "sourcePath": source.path, "name": "Native error fixture", "version": "1", "summary": "",
            "required": ["permissions": ["nativeMessaging"], "sites": []],
            "optional": ["permissions": [], "sites": []], "compatibility": [],
            "nativeMessagingErrorCompatibilityVersion": 1
        ])
        let approved = try JSONDecoder().decode(ExtensionCodeStore.Record.self, from: data)
        try store.save([source.path: approved])
        let restored = try XCTUnwrap(store.records()[source.path])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
        XCTAssertEqual(encoded["nativeMessagingErrorCompatibilityVersion"] as? Int, 1,
                       "Separate error-only approval must survive the accepted-record commit point")
        let other = ExtensionCodeStore(profileID: UUID(), directory: directory)
        XCTAssertTrue(try other.records().isEmpty, "Another profile must not inherit this approval")
    }

    func testNativeErrorModeRequiresKnownApprovalAndDeclaredPermission() {
        let native = ExtensionAccess(permissions: ["nativeMessaging"], sites: [])
        let empty = ExtensionAccess(permissions: [], sites: [])
        for version: Int? in [-1, 0, 2] {
            XCTAssertFalse(ExtensionNativeMessagingErrors.isApproved(version: version, required: native, optional: empty))
        }
        XCTAssertTrue(ExtensionNativeMessagingErrors.isApproved(version: nil, required: native, optional: empty), "On by default, as in Chrome")
        XCTAssertFalse(ExtensionNativeMessagingErrors.isApproved(version: nil, required: empty, optional: empty))
        XCTAssertTrue(ExtensionNativeMessagingErrors.isApproved(version: 1, required: native, optional: empty))
        XCTAssertTrue(ExtensionNativeMessagingErrors.isApproved(version: 1, required: empty, optional: native))
        XCTAssertFalse(ExtensionNativeMessagingErrors.isApproved(version: 1, required: empty, optional: empty))
    }

    func testOnlyTheOffChoiceCarriesAcrossUpdates() {
        let native = ExtensionAccess(permissions: ["nativeMessaging"], sites: [])
        let empty = ExtensionAccess(permissions: [], sites: [])
        var old = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: UUID().uuidString,
            sourcePath: source.path, name: "Native fixture", version: "1", summary: "", required: native,
            optional: empty, compatibility: [], nativeMessagingErrorCompatibilityVersion: 1)
        XCTAssertNil(ExtensionNativeMessagingErrors.retainedVersion(from: old, for: native, optional: empty), "On is the default; nothing to keep")
        old.nativeMessagingErrorCompatibilityVersion = ExtensionNativeMessagingErrors.disabledVersion
        XCTAssertEqual(ExtensionNativeMessagingErrors.retainedVersion(from: old, for: native, optional: empty), ExtensionNativeMessagingErrors.disabledVersion)
        old.nativeMessagingErrorCompatibilityVersion = 2
        XCTAssertNil(ExtensionNativeMessagingErrors.retainedVersion(from: old, for: native, optional: empty))
        XCTAssertNil(ExtensionNativeMessagingErrors.retainedVersion(from: nil, for: native, optional: empty))
    }

    func testSnapshotContainsSeparateRegularFilesAndProfileStorage() throws {
        let file = source.appendingPathComponent("file.js")
        try Data("accepted".utf8).write(to: file)
        let stage = try store.stage(source)
        try Data("changed".utf8).write(to: file)
        XCTAssertEqual(try String(contentsOf: stage.url.appendingPathComponent("file.js"), encoding: .utf8), "accepted")
        let other = ExtensionCodeStore(profileID: UUID(), directory: directory)
        XCTAssertNotEqual(stage.url.deletingLastPathComponent(), other.root.appendingPathComponent("revisions"))
        store.discard(stage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.url.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "changed")
    }

    func testRejectsInternalFileAndDirectorySymlinksWithoutKeepingPartialCopy() throws {
        for directoryLink in [false, true] {
            let target = directoryLink ? directory! : directory.appendingPathComponent("outside.js")
            if !directoryLink { try Data("outside".utf8).write(to: target) }
            let link = source.appendingPathComponent("linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertThrowsError(try store.stage(source))
            let revisions = store.root.appendingPathComponent("revisions")
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: revisions.path).isEmpty)
            try FileManager.default.removeItem(at: link)
        }
    }

    func testRejectsFIFOWithoutBlockingAndOversizedSparseFile() throws {
        let fifo = source.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try store.stage(source))
        try FileManager.default.removeItem(at: fifo)
        let huge = source.appendingPathComponent("huge")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(ExtensionCodeStore.fileLimit + 1))
        try handle.close()
        XCTAssertThrowsError(try store.stage(source))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent("revisions").path).isEmpty)
    }

    func testRejectsSymlinkedManagedStorageAndCorruptRecords() throws {
        let storage = directory.appendingPathComponent("Extensions")
        try FileManager.default.createSymbolicLink(at: storage, withDestinationURL: source)
        XCTAssertThrowsError(try store.stage(source))
        try FileManager.default.removeItem(at: storage)
        _ = try store.stage(source)
        try Data("corrupt".utf8).write(to: store.root.appendingPathComponent("installations.json"))
        XCTAssertThrowsError(try store.records())
    }
    func testWriterRejectsUnreadableIndexBeforeCommit() throws {
        try store.save([:])
        var records: [String: ExtensionCodeStore.Record] = [:]
        for number in 0...1000 {
            records[String(number)] = .init(identity: UUID().uuidString, revision: UUID().uuidString,
                sourcePath: source.path, name: "Fixture", version: "1.0", summary: "",
                required: .init(permissions: [], sites: []), optional: .init(permissions: [], sites: []), compatibility: [])
        }
        XCTAssertThrowsError(try store.save(records))
        XCTAssertTrue(try store.records().isEmpty)
        var invalid = try XCTUnwrap(records["0"])
        invalid.revision = "../outside"
        XCTAssertThrowsError(try store.save(["fixture": invalid]))
        XCTAssertTrue(try store.records().isEmpty)
    }

}

extension ExtensionCodeStoreTests {
    func testSweepPreservesActiveStageAcrossStoreValuesThenCollectsReleasedStage() throws {
        var active: ExtensionCodeStore.Stage? = try store.stage(source)
        let revision = try XCTUnwrap(active?.url)
        let otherValue = ExtensionCodeStore(profileID: try XCTUnwrap(UUID(uuidString: store.root.lastPathComponent)), directory: directory)
        try otherValue.sweepUnreferencedRevisions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: revision.path))
        active = nil
        try otherValue.sweepUnreferencedRevisions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: revision.path))
    }

    func testSweepKeepsTheRevisionsItsCallerNames() throws {
        var revisions: [URL] = []
        for _ in 0..<2 { revisions.append(try store.stage(source).url) }
        try store.sweepUnreferencedRevisions(keeping: [revisions[0].lastPathComponent])
        XCTAssertEqual(revisions.map { FileManager.default.fileExists(atPath: $0.path) }, [true, false])
    }

    func testSweepUnlinksNestedSymlinksWithoutDeletingTheirTargets() throws {
        let outside = source.appendingPathComponent("keep.js")
        try Data("keep".utf8).write(to: outside)
        var orphan: URL!
        do {
            let stage = try store.stage(source)
            orphan = stage.url
            try FileManager.default.createSymbolicLink(at: stage.url.appendingPathComponent("external"), withDestinationURL: source)
        }
        try store.sweepUnreferencedRevisions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
    }

    func testSweepRefusesSymlinkedExtensionsParent() throws {
        var orphanName: String!
        do { orphanName = try store.stage(source).url.lastPathComponent }
        let extensions = directory.appendingPathComponent("Extensions")
        let protected = directory.appendingPathComponent("protected")
        try FileManager.default.moveItem(at: extensions, to: protected)
        try FileManager.default.createSymbolicLink(at: extensions, withDestinationURL: protected)
        try store.sweepUnreferencedRevisions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: protected.appendingPathComponent(store.root.lastPathComponent)
            .appendingPathComponent("revisions").appendingPathComponent(orphanName).path))
    }
}

extension ExtensionCodeStoreTests {
    func testSweepPreservesUnleasedRevisionFromAnOlderProcess() throws {
        try store.save([:])
        let legacy = store.root.appendingPathComponent("revisions").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
        try Data("legacy code".utf8).write(to: legacy.appendingPathComponent("bg.js"))
        try store.sweepUnreferencedRevisions()
        XCTAssertEqual(try String(contentsOf: legacy.appendingPathComponent("bg.js"), encoding: .utf8), "legacy code")
    }
}

extension ExtensionCodeStoreTests {
    func testSweepSkipsUnusableTransactionAndRevisionLocksWithoutBlocking() throws {
        var revision: String!
        var code: URL!
        do { let stage = try store.stage(source); revision = stage.revision; code = stage.url }
        let transaction = store.root.appendingPathComponent(".revisions.lock")
        try FileManager.default.removeItem(at: transaction)
        XCTAssertEqual(mkfifo(transaction.path, 0o600), 0)
        try store.sweepUnreferencedRevisions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: code.path))
        try FileManager.default.removeItem(at: transaction)
        let lease = store.root.appendingPathComponent(".revision-" + revision + ".lease")
        try FileManager.default.removeItem(at: lease)
        XCTAssertEqual(mkfifo(lease.path, 0o600), 0)
        try store.sweepUnreferencedRevisions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: code.path))
    }
}

