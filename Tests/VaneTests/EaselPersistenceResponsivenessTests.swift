import Combine
import XCTest
@testable import vane
@testable import VaneEasel

final class EaselWorkerGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var events: [String] = []
    private var mainThreadWork = false
    private let stage: String
    init(_ stage: String) { self.stage = stage }
    func inspect(_ event: String) {
        let shouldWait = lock.withLock {
            events.append(event); mainThreadWork = mainThreadWork || Thread.isMainThread
            guard event == stage, !entered else { return false }
            entered = true; continuation?.resume(); continuation = nil
            return true
        }
        if shouldWait { release.wait() }
    }
    func waitForEntry() async {
        await withCheckedContinuation { waiting in
            lock.withLock { if entered { waiting.resume() } else { continuation = waiting } }
        }
    }
    func resume() { release.signal() }
    var ranOnMain: Bool { lock.withLock { mainThreadWork } }
}

@MainActor final class EaselPersistenceResponsivenessTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testQueuedItemEditsKeepChangesToOtherFields() {
        let original = EaselItem(kind: .note, text: "Original", x: 100)
        var editor = original; editor.text = "Edited"
        var moved = original; moved.x = 250
        let merged = EaselItemLayout.merging(editor, from: original, into: moved)
        XCTAssertEqual(merged.text, "Edited"); XCTAssertEqual(merged.x, 250)
        XCTAssertEqual(merged.id, original.id)
    }
    func testPendingCancelledSaveStaysOrderedAndFlushIncludesDurableUndo() async throws {
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let board = EaselBoard(title: "Original")
        try JSONEncoder().encode(EaselStore.Archive(boards: [board])).write(to: EaselStore.file(profileID: profile, directory: directory))
        let store = EaselStore(profileID: profile, directory: directory, background: true, inspection: gate.inspect)
        await store.waitUntilReady()
        var changed = board; changed.title = "First"
        let firstBoard = changed
        let first = Task { try await store.saveAsync(firstBoard) }
        await gate.waitForEntry()
        XCTAssertEqual(store.board(board.id)?.title, "Original"); XCTAssertFalse(store.canUndo(board.id))
        first.cancel()
        changed.title = "Second"; let secondBoard = changed
        let second = Task { try await store.saveAsync(secondBoard) }
        gate.resume()
        try await first.value; try await second.value; try await store.flush()
        XCTAssertEqual(store.board(board.id)?.title, "Second"); XCTAssertTrue(store.canUndo(board.id))
        try await store.undoAsync(board.id)
        XCTAssertEqual(store.board(board.id)?.title, "First")
        let disk = EaselStore(profileID: profile, directory: directory)
        XCTAssertEqual(disk.boards, store.boards); XCTAssertFalse(gate.ranOnMain)
    }
    func testFailedBackgroundUndoRetainsContentAndBothUndoStacks() async throws {
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        let board = try await store.createAsync(title: "Original")
        var changed = board; changed.title = "Saved"
        try await store.saveAsync(changed)
        try FileManager.default.removeItem(at: store.directory)
        try Data().write(to: store.directory)
        do { try await store.undoAsync(board.id); XCTFail("Failed undo unexpectedly succeeded") } catch {}
        XCTAssertEqual(store.board(board.id)?.title, "Saved")
        XCTAssertTrue(store.canUndo(board.id)); XCTAssertFalse(store.canRedo(board.id)); XCTAssertNotNil(store.error)
        do { try await store.flush(); XCTFail("Flush hid the save failure") } catch {}
        try FileManager.default.removeItem(at: store.directory)
        try await store.undoAsync(board.id)
        XCTAssertEqual(store.board(board.id)?.title, "Original"); XCTAssertNil(store.error)
        XCTAssertFalse(store.canUndo(board.id)); XCTAssertTrue(store.canRedo(board.id))
    }
    func testAFailedSaveIsOverOnceTheDiskTakesOneAgain() async throws {
        TestEnvironment.prepare()
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        let board = try await store.createAsync(title: "Kept")
        try FileManager.default.removeItem(at: store.directory)
        try Data().write(to: store.directory)
        do { try await store.mutateAsync(board.id) { $0.title = "Refused" }; XCTFail("The save did not fail") } catch {}
        do { try await store.flush(); XCTFail("Flush hid the save failure") } catch {}
        try FileManager.default.removeItem(at: store.directory)
        // As on quitting, when no new edit is let in.
        XCTAssertTrue(AppLifecycle.shared.beginPersistenceExit())
        defer { AppLifecycle.shared.endPersistenceExit() }
        try await store.flush()
        XCTAssertNil(store.error)
        XCTAssertEqual(EaselStore(profileID: store.profileID, directory: store.directory).boards.map(\.title), ["Kept"])
    }
    func testRefusedEditLeavesNothingUnsaved() async throws {
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        var board = try await store.createAsync(title: "Full")
        board.items = (0..<257).map { _ in .init(kind: .note, text: "Note") }
        do { try await store.saveAsync(board); XCTFail("One item too many was saved") }
        catch { XCTAssertEqual(error.localizedDescription, EaselStore.Failure.full.localizedDescription) }
        XCTAssertNotNil(store.error)
        try await store.flush()
        let kept = try await store.snapshotAsync(board.id)
        XCTAssertTrue(kept.items.isEmpty)
    }
    func testTextThatCouldNotBeSavedIsHandedBack() async throws {
        TestEnvironment.prepare()
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        await store.waitUntilReady()
        let board = try await store.createAsync(title: "Full")
        let session = EaselSession(store)
        try FileManager.default.removeItem(at: store.directory)
        try Data().write(to: store.directory)
        var returned = false
        XCTAssertTrue(session.edit(failed: { returned = true }) { $0.title = "Typed" })
        await session.waitForEdits()
        XCTAssertTrue(returned)
        XCTAssertEqual(store.board(board.id)?.title, "Full"); XCTAssertNotNil(session.message)
    }
    func testTheEditorShowsAnEditWhileItIsBeingSaved() async throws {
        TestEnvironment.prepare()
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let board = EaselBoard(items: [EaselItem(kind: .note, text: "Dragged", x: 100)])
        try JSONEncoder().encode(EaselStore.Archive(boards: [board])).write(to: EaselStore.file(profileID: profile, directory: directory))
        let store = EaselStore(profileID: profile, directory: directory, background: true, inspection: gate.inspect)
        await store.waitUntilReady()
        let session = EaselSession(store); session.selected = board.id
        XCTAssertTrue(session.edit { $0.items[0].x = 400 })
        XCTAssertTrue(session.edit { $0.items[0].x += 1 })
        await gate.waitForEntry()
        XCTAssertEqual(session.shown?.items[0].x, 401)
        XCTAssertEqual(store.board(board.id)?.items[0].x, 100)
        gate.resume(); await session.waitForEdits()
        XCTAssertEqual(session.shown, store.board(board.id))
        XCTAssertEqual(store.board(board.id)?.items[0].x, 401)
    }
    func testTypingANameIsOneUndoStep() async throws {
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        let id = try await store.createAsync(title: "Before").id
        for text in ["P", "Pl", "Plan"] { try await store.mutateAsync(id, merging: "title") { $0.title = text } }
        try await store.mutateAsync(id) { $0.title = "Another" }
        try await store.undoAsync(id)
        XCTAssertEqual(store.board(id)?.title, "Plan")
        try await store.undoAsync(id)
        XCTAssertEqual(store.board(id)?.title, "Before")
    }
    func testUndoCannotTakeBackAnotherMacsEdit() async throws {
        let store = EaselStore(profileID: UUID(), directory: try root(), background: true)
        var board = try await store.createAsync(title: "Shared")
        board.items = [.init(kind: .note, text: "Here")]
        try await store.saveAsync(board)
        let saved = try XCTUnwrap(store.board(board.id))
        var remote = saved; remote.items.append(.init(kind: .note, text: "There"))
        try await store.mergeICloudBoard(remote, expected: saved)
        try await store.undoAsync(board.id)
        XCTAssertEqual(store.board(board.id)?.items.map(\.text), ["Here", "There"])
    }
    func testRetiredPendingWriteCannotResurrectOrDeleteReplacementRepository() async throws {
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let store = EaselStore.shared(profileID: profile, directory: directory, inspection: gate.inspect)
        await store.waitUntilReady()
        let pending = Task { try await store.createAsync(title: "Retired") }
        await gate.waitForEntry()
        EaselStore.forget(profile, directory: directory)
        let replacement = EaselStore.shared(profileID: profile, directory: directory)
        let created = Task { try await replacement.createAsync(title: "Replacement") }
        gate.resume()
        do { _ = try await pending.value; XCTFail("Retired store published its pending board") } catch {}
        let board = try await created.value
        try await replacement.flush()
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertEqual(replacement.boards.map(\.id), [board.id])
        XCTAssertEqual(EaselStore(profileID: profile, directory: directory).boards, replacement.boards)
        EaselStore.forget(profile, directory: directory)
        await EaselStore.waitForRetirement(profileID: profile, directory: directory)
    }
    func testExitBarrierRejectsNewIntentsAndDrainsPreviouslyAcceptedSessionEdits() async throws {
        TestEnvironment.prepare()
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let board = EaselBoard(title: "Original")
        try JSONEncoder().encode(EaselStore.Archive(boards: [board])).write(to: EaselStore.file(profileID: profile, directory: directory))
        let store = EaselStore.shared(profileID: profile, directory: directory, inspection: gate.inspect)
        await store.waitUntilReady()
        let session = EaselSession(store); session.selected = board.id
        XCTAssertTrue(session.edit { $0.title = "First accepted" })
        XCTAssertTrue(session.edit { $0.title = "Second accepted" })
        await gate.waitForEntry()
        XCTAssertTrue(AppLifecycle.shared.beginPersistenceExit())
        defer { AppLifecycle.shared.endPersistenceExit() }
        XCTAssertFalse(session.edit { $0.title = "Rejected" })
        do { _ = try await store.createAsync(); XCTFail("Exit barrier admitted a new write") } catch {}
        gate.resume()
        try await EaselStore.drainAllPendingWrites(directory: directory)
        XCTAssertEqual(store.board(board.id)?.title, "Second accepted")
        XCTAssertEqual(EaselStore(profileID: profile, directory: directory).boards, store.boards)
        EaselStore.forget(profile, directory: directory)
        await EaselStore.waitForRetirement(profileID: profile, directory: directory)
    }

    func testTwoSessionsMutateTheLatestBoardInsideTheRepositoryLane() async throws {
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let original = EaselBoard(items: [EaselItem(kind: .note, text: "Original")])
        try JSONEncoder().encode(EaselStore.Archive(boards: [original])).write(to: EaselStore.file(profileID: profile, directory: directory))
        let repository = EaselStore(profileID: profile, directory: directory, background: true, inspection: gate.inspect)
        await repository.waitUntilReady()
        let first = EaselSession(repository), second = EaselSession(repository)
        first.selected = original.id; second.selected = original.id
        XCTAssertTrue(first.edit { $0.items[0].text = "First session" })
        await gate.waitForEntry()
        XCTAssertTrue(second.edit { $0.items.append(EaselItem(kind: .note, text: "Second session")) })
        // Observe actual admission of both edits while the first writer is blocked.
        for await count in repository.$pendingWrites.values { if count >= 2 { break } }
        gate.resume()
        await first.waitForEdits(); await second.waitForEdits()
        let committed = try XCTUnwrap(repository.board(original.id))
        XCTAssertEqual(committed.items.map(\.text), ["First session", "Second session"])
        try await repository.undoAsync(original.id)
        XCTAssertEqual(repository.board(original.id)?.items.map(\.text), ["First session"])
    }
    func testSnapshotWaitsForEarlierOtherSessionEditsButNotLaterDependentIntents() async throws {
        let directory = try root(), profile = UUID(), gate = EaselWorkerGate("save")
        let original = EaselBoard(title: "Original")
        try JSONEncoder().encode(EaselStore.Archive(boards: [original])).write(to: EaselStore.file(profileID: profile, directory: directory))
        let repository = EaselStore(profileID: profile, directory: directory, background: true, inspection: gate.inspect)
        await repository.waitUntilReady()
        let editing = EaselSession(repository), exporting = EaselSession(repository)
        editing.selected = original.id; exporting.selected = original.id
        XCTAssertTrue(editing.edit { $0.title = "Before export" })
        await gate.waitForEntry()
        var snapshot: EaselBoard?
        exporting.performAsync(mutation: false) { snapshot = try await repository.snapshotAsync(original.id) }
        // A later same-session mutation waits behind this export, and must not become
        // a dependency of the snapshot (which would form a cycle).
        XCTAssertTrue(exporting.edit { $0.title = "After export" })
        gate.resume(); await exporting.waitForEdits(); await editing.waitForEdits()
        XCTAssertEqual(snapshot?.title, "Before export")
        XCTAssertEqual(repository.board(original.id)?.title, "After export")
    }

}
