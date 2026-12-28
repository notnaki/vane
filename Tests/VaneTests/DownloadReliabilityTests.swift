import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class DownloadReliabilityTests: XCTestCase {
    func testDamagedArchiveWithValidPrefixCannotResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("partial.bin")
        try Data([1, 2, 3]).write(to: file)
        XCTAssertNotNil(Downloads.resumeBlocker(destination: file,
            resumeData: Data("bplist00".utf8) + Data(repeating: 0, count: 64)))
    }

    func testAFailureReadsAsWholeSentences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(directory: root, sandboxed: true)
        let row = manager.add(.init(name: "file.bin", state: "running"))
        manager.finish(row, error: "The network connection was lost.", resumeData: nil)
        XCTAssertEqual(row.subtitle, "The network connection was lost. Retry starts from the beginning.")
        XCTAssertNil(Downloads.refusal(status: 200))
        XCTAssertNil(Downloads.refusal(status: 206))
        XCTAssertNotNil(Downloads.refusal(status: 404))
    }

    func testThePDFViewersSaveButtonKeepsTheDocument() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The name WebKit asks its delegate for: without it the button does nothing.
        XCTAssertTrue(Tab.instancesRespond(to: NSSelectorFromString("_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:")))
        let manager = Downloads(profileID: UUID(), directory: root, sandboxed: true)
        manager.destinationDirectory = root
        let pdf = Data("%PDF-1.7".utf8), web = WKWebView()
        for _ in 0..<2 { DownloadsHooks.savePDF(manager, pdf, "statement.pdf", URL(string: "https://example.com/pdf?id=1"), web) }
        XCTAssertEqual(manager.items.map(\.name), ["statement 2.pdf", "statement.pdf"])
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .done })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("statement.pdf")), pdf)
    }

    func testQuittingLeavesNoHalfFileOfAPrivateDownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (id, kept) in [(UUID(), true), (Profile.incognito.id, false)] {
            let file = root.appendingPathComponent("movie \(id).mp4")
            try Data("half".utf8).write(to: file)
            let manager = Downloads(profileID: id, directory: root, sandboxed: true)
            manager.add(.init(name: file.lastPathComponent, destination: file, total: 10, received: 4, state: "paused"))
            manager.pauseAll()
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), kept)
        }
    }

    func testRepeatedResumeDoesNotMutateCompletedOrRunningRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(directory: root, sandboxed: true)
        for state in ["running", "done"] {
            let row = manager.add(.init(name: "file.bin", state: state))
            let before = row.status
            XCTAssertFalse(manager.resume(row))
            XCTAssertEqual(row.status, before)
        }
    }

    func testCancelCannotDeleteCompletedFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("complete.bin")
        let bytes = Data([1, 3, 5, 7])
        try bytes.write(to: file)
        let manager = Downloads(directory: root, sandboxed: true)
        let row = manager.add(.init(name: file.lastPathComponent, destination: file, state: "done"))
        manager.cancel(row)
        XCTAssertEqual(row.status, .done)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testReloadDoesNotTreatDirectoryAsCompletedFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(directory: root, sandboxed: true)
        manager.add(.init(name: "folder", destination: root, state: "done"))
        let restored = Downloads(directory: root, sandboxed: true)
        XCTAssertNotEqual(restored.items.first?.status, .done)
    }

    func testMissingAndInvalidResumeBlobsExposeRetryAfterReload() throws {
        for blob in [Data(), Data("bplist00invalid".utf8)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("partial.bin")
            try Data([1, 2, 3]).write(to: file)
            var record = Downloads.Record(name: "partial.bin", destination: file,
                source: URL(string: "https://example.invalid/file"), total: 100, received: 3, state: "running", sourceMethod: "GET")
            record.resumeFile = "\(record.id).resume"
            let resume = Downloads.resumeDir(for: ProfileManager.defaultID, in: root)
            try FileManager.default.createDirectory(at: resume, withIntermediateDirectories: true)
            if !blob.isEmpty { try blob.write(to: resume.appendingPathComponent(record.resumeFile!)) }
            try JSONEncoder().encode([record]).write(to: Downloads.listURL(for: ProfileManager.defaultID, in: root))
            let manager = Downloads(directory: root, sandboxed: true)
            let row = try XCTUnwrap(manager.items.first)
            XCTAssertFalse(manager.canResume(row))
            XCTAssertTrue(manager.canRetry(row))
            XCTAssertEqual(row.status, .failed)
            XCTAssertFalse(row.subtitle.hasPrefix("Paused"))
        }
    }

    func testTheMacIsKeptAwakeOnlyWhileSomethingDownloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let others = Downloads.cache.values.contains { $0.items.contains { $0.status == .running } }
        let id = UUID(), manager = Downloads(profileID: id, directory: root, sandboxed: true)
        Downloads.cache[id] = manager
        defer { Downloads.cache[id] = nil }
        let row = manager.add(.init(name: "big.iso", state: "running"))
        manager.save()
        XCTAssertNotNil(Downloads.awake)
        manager.cancel(row)
        XCTAssertEqual(Downloads.awake != nil, others)
    }

    func testAfterACrashOnlyAFileCutShortIsRemoved() throws {
        for (total, owned, kept) in [(Int64(100), true, false), (100, false, true), (3, true, true), (0, true, true)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("report.pdf")
            try Data([1, 2, 3]).write(to: file)
            var record = Downloads.Record(name: "report.pdf", destination: file,
                source: URL(string: "https://example.invalid/file"), total: total, received: 3, state: "running", sourceMethod: "GET")
            record.partialIdentity = owned ? Downloads.FileIdentity.at(file) : nil
            try JSONEncoder().encode([record]).write(to: Downloads.listURL(for: ProfileManager.defaultID, in: root))
            let row = try XCTUnwrap(Downloads(directory: root, sandboxed: true).items.first)
            XCTAssertEqual(row.status, .failed)
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), kept, "total \(total), ours \(owned)")
        }
    }

    func testCancellingPausedRowPreservesReplacementFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("partial.bin")
        try Data([1, 2, 3]).write(to: file)
        let manager = Downloads(directory: root, sandboxed: true)
        let row = manager.add(.init(name: file.lastPathComponent, destination: file, received: 3, state: "paused"))
        let replacement = root.appendingPathComponent("replacement.bin")
        let keep = Data("replacement belongs to user".utf8)
        try keep.write(to: replacement)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        manager.cancel(row)
        XCTAssertEqual(try Data(contentsOf: file), keep)
    }

    func testEditedCompletedFileRemainsAvailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("finished.bin")
        try Data([1, 2, 3]).write(to: file)
        let manager = Downloads(directory: root, sandboxed: true)
        manager.add(.init(name: file.lastPathComponent, destination: file, total: 3, received: 3, state: "done"))
        try Data([1]).write(to: file)
        manager.refreshMissing()
        XCTAssertEqual(manager.items.first?.status, .done)
        XCTAssertEqual(Downloads(directory: root, sandboxed: true).items.first?.status, .done)
    }

    func testFreshRetryRejectsPostAndNonHTTPDownloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(directory: root, sandboxed: true)
        let post = manager.add(.init(name: "report", source: URL(string: "https://example.invalid/report"),
            state: "failed", sourceMethod: "POST"))
        let blob = manager.add(.init(name: "export", source: URL(string: "blob:https://example.invalid/id"), state: "failed"))
        let legacy = manager.add(.init(name: "legacy", source: URL(string: "https://example.invalid/export"), state: "failed"))
        XCTAssertFalse(manager.canRetry(legacy))
        XCTAssertFalse(manager.canRetry(post))
        XCTAssertFalse(manager.retry(post))
        XCTAssertFalse(manager.canRetry(blob))
        XCTAssertFalse(manager.retry(blob))
    }

}
