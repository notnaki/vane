import Darwin
import Foundation
import Combine
import XCTest
@testable import vane


/// Deliberately block a utility worker until the test observes a UI heartbeat. The
/// deadline only prevents a broken implementation from hanging the entire test runner.
private final class Task7WorkerGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "IO worker entered")
    private let condition = NSCondition()
    private var released = false
    private var enteredOnce = false
    private var timedOut = false
    private var running = 0
    private var maximumRunning = 0
    private var count = 0
    var usedFallback: Bool { condition.withLock { timedOut } }
    var calls: Int { condition.withLock { count } }
    var maxConcurrent: Int { condition.withLock { maximumRunning } }

    func block() {
        condition.lock()
        count += 1; running += 1; maximumRunning = max(maximumRunning, running)
        if !enteredOnce { enteredOnce = true; entered.fulfill() }
        let deadline = Date.now.addingTimeInterval(10)
        while !released {
            if !condition.wait(until: deadline) { timedOut = true; break }
        }
        running -= 1
        condition.unlock()
    }
    func release() { condition.withLock { released = true; condition.broadcast() } }
}

@MainActor final class BlockerIconDownloadIOTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testPrivateCacheBusyLockFailsImmediatelyInsteadOfWaitingForOwner() async throws {
        let root = try scratch()
        let descriptor = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        let sweepFinished = XCTestExpectation(description: "busy sweep returned")
        let createFinished = XCTestExpectation(description: "busy create returned")
        let sweep = Task.detached {
            defer { sweepFinished.fulfill() }
            do { try BlockerPrivateCache.sweep(root: root); return false } catch { return true }
        }
        let creation = Task {
            defer { createFinished.fulfill() }
            do {
                let cache = try await BlockerPrivateCache.create(root: root)
                cache.close(removeFiles: false)
                return false
            } catch { return true }
        }
        // The owner remains locked until both operations have demonstrably returned.
        // On regression, fulfillment fails first, then cleanup releases their wait.
        await fulfillment(of: [sweepFinished, createFinished], timeout: 5)
        flock(descriptor, LOCK_UN); Darwin.close(descriptor)
        let sweepRejected = await sweep.value
        let creationRejected = await creation.value
        XCTAssertTrue(sweepRejected)
        XCTAssertTrue(creationRejected)
        let cache = try await BlockerPrivateCache.create(root: root)
        cache.close(removeFiles: false)
        try await Task.detached { try BlockerPrivateCache.sweep(root: root) }.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.directory.path))
    }

    func testFilterAdmissionRejectsOversizedAndInvalidUTF8WithoutPartialAcceptance() throws {
        let root = try scratch()
        let file = root.appendingPathComponent("filters.txt")
        try Data(repeating: 65, count: BlockerFiles.sourceByteLimit + 1).write(to: file)
        XCTAssertThrowsError(try BlockerFiles.readText(file))
        XCTAssertThrowsError(try BlockerFiles.sourceTexts(builtin: "||valid.example^", files: [file]))
        try Data([0xff]).write(to: file)
        XCTAssertThrowsError(try BlockerFiles.readText(file))
        try Data("||valid.example^\n@@||allowed.example^".utf8).write(to: file)
        XCTAssertEqual(try Blocker.convertBoundedSources([BlockerFiles.readText(file)]).rules, 2)
        XCTAssertThrowsError(try Blocker.convertBoundedSources([String(repeating: "x", count: 65 * 1024)]))
    }

    func testDownloadRefreshReturnsImmediatelyAndRejectsChangedOrForgottenRows() async throws {
        let root = try scratch()
        let gate = Task7WorkerGate()
        let manager = Downloads(directory: root, sandboxed: true, destinationProbe: { request in
            gate.block()
            return .init(request: request, url: request.record.destination, readable: false)
        })
        let row = manager.add(.init(name: "file.bin", destination: root.appendingPathComponent("before"), state: "done"))
        manager.refreshMissing()
        await fulfillment(of: [gate.entered], timeout: 5)
        var pulse = false
        await Task { @MainActor in pulse = true }.value
        XCTAssertTrue(pulse)
        row.url = root.appendingPathComponent("new-destination")
        gate.release()
        await manager.waitForDestinationRefresh()
        XCTAssertEqual(row.status, .done, "Late failure cannot overwrite an edited destination")
        manager.refreshMissing()
        manager.forget(row)
        await manager.waitForDestinationRefresh()
        XCTAssertTrue(manager.items.isEmpty, "Late result cannot resurrect a forgotten row")
        let current = manager.add(.init(name: "current.bin", destination: root.appendingPathComponent("gone"), state: "done"))
        manager.refreshMissing()
        await manager.waitForDestinationRefresh()
        XCTAssertEqual(current.status, .missing)
        XCTAssertFalse(gate.usedFallback)
    }

    private func pausedFixture(in root: URL, state: String = "paused") throws -> (Downloads.Record, URL, URL) {
        let file = root.appendingPathComponent("partial-\(UUID()).bin")
        try Data([1, 2, 3]).write(to: file)
        var record = Downloads.Record(name: file.lastPathComponent, destination: file,
            source: URL(string: "https://example.invalid/file"), received: 3,
            state: state, reason: "Paused", sourceMethod: "GET")
        record.resumeFile = "\(record.id).resume"
        let blobs = Downloads.resumeDir(for: ProfileManager.defaultID, in: root)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent(record.resumeFile!)
        let data = try PropertyListSerialization.data(fromPropertyList: ["fixture": "resume"], format: .binary, options: 0)
        try data.write(to: blob)
        return (record, file, blob)
    }

    func testProductionInitialInspectionCannotAuthorizeDestructiveRetry() async throws {
        let root = try scratch()
        let (record, partial, blob) = try pausedFixture(in: root)
        try JSONEncoder().encode([record]).write(to: Downloads.listURL(for: ProfileManager.defaultID, in: root))
        let suite = "vane.task7.download-eligibility.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.dropScratchSuite(suite) }
        let gate = Task7WorkerGate()
        defer { gate.release() }
        let manager = Downloads(directory: root, locationDefaults: defaults, destinationProbe: { request in
            gate.block()
            return Downloads.inspectDestination(request)
        })
        let row = try XCTUnwrap(manager.items.first)
        await fulfillment(of: [gate.entered], timeout: 5)
        XCTAssertFalse(manager.canResume(row), "Pending IO has not established resumability yet")
        XCTAssertFalse(manager.canRetry(row), "Pending IO is not a confirmed failure")
        XCTAssertFalse(manager.retry(row), "Retry must not delete a potentially valid partial/blob")
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        let eligibilityPublished = XCTestExpectation(description: "inspection eligibility published")
        let observation = row.$inspectedDestination.dropFirst().sink { snapshot in
            if snapshot != nil { eligibilityPublished.fulfill() }
        }
        gate.release()
        await manager.waitForDestinationRefresh()
        await fulfillment(of: [eligibilityPublished], timeout: 5)
        XCTAssertEqual(row.status, .paused)
        XCTAssertTrue(manager.canResume(row))
        XCTAssertFalse(manager.canRetry(row))
        XCTAssertFalse(gate.usedFallback)
        withExtendedLifetime(observation) {}
    }

    func testCancelledResumeRejectsLateDestinationResultAndAllowsRetry() async throws {
        let root = try scratch()
        let gate = Task7WorkerGate()
        let workerReturned = XCTestExpectation(description: "cancelled resume worker returned")
        defer { gate.release() }
        let manager = Downloads(directory: root, sandboxed: true, destinationProbe: { request in
            gate.block()
            workerReturned.fulfill()
            return .init(request: request, bookmark: request.record.destinationBookmark, unavailable: true)
        })
        let row = manager.add(.init(name: "partial.bin", destination: root.appendingPathComponent("partial.bin"),
            source: URL(string: "https://example.invalid/file"), state: "paused", sourceMethod: "GET"))
        XCTAssertTrue(manager.resume(row))
        await fulfillment(of: [gate.entered], timeout: 5)
        manager.cancel(row)
        gate.release()
        await fulfillment(of: [workerReturned], timeout: 5)
        await Task.yield()
        XCTAssertEqual(row.status, .failed)
        XCTAssertEqual(row.state, .failed(Downloads.cancelledText))
        XCTAssertTrue(manager.canRetry(row), "Cancelled worker must release pending resume state")
        XCTAssertFalse(gate.usedFallback)
    }

    func testUnavailableDownloadKeepsGrantAndResumeDataForReconnection() async throws {
        let root = try scratch()
        let file = root.appendingPathComponent("partial.bin")
        try Data([1, 2, 3]).write(to: file)
        var record = Downloads.Record(name: "partial.bin", destination: file, received: 3, state: "paused")
        record.destinationBookmark = try root.bookmarkData()
        record.resumeFile = "\(record.id).resume"
        let blobs = Downloads.resumeDir(for: ProfileManager.defaultID, in: root)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent(record.resumeFile!)
        try Data("bplist00-synthetic".utf8).write(to: blob)
        let manager = Downloads(directory: root, sandboxed: true, destinationProbe: { request in
            .init(request: request, bookmark: request.record.destinationBookmark, unavailable: true)
        })
        let row = manager.add(record)
        manager.refreshMissing()
        await manager.waitForDestinationRefresh()
        XCTAssertEqual(row.status, .paused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        let saved = try JSONDecoder().decode([Downloads.Record].self,
            from: Data(contentsOf: Downloads.listURL(for: ProfileManager.defaultID, in: root)))
        XCTAssertEqual(saved.first?.destinationBookmark, record.destinationBookmark)
        XCTAssertEqual(saved.first?.resumeFile, record.resumeFile)
    }
}
