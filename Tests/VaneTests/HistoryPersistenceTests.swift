import AppKit
import XCTest
import SQLite3
@testable import vane
@testable import VaneImport
import VaneCore

@MainActor final class HistoryPersistenceTests: XCTestCase {
    private final class Notifications: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func receive() { lock.lock(); count += 1; lock.unlock() }
        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private func fixture(profileID: UUID? = nil) throws -> (Store, OpaquePointer) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.db").path
        let store = Store(path: path, profileID: profileID)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        addTeardownBlock { sqlite3_close(db); try? FileManager.default.removeItem(at: directory) }
        return (store, db)
    }

    private func execute(_ sql: String, on db: OpaquePointer) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func observe(_ store: Store, name: Notification.Name = Store.historyChanged) -> Notifications {
        let notifications = Notifications()
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            if note.object as? Store === store { notifications.receive() }
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(token) }
        return notifications
    }

    func testAVisitIsKeptWithoutTheSignInInItsAddress() throws {
        let (store, _) = try fixture()
        let url = URL(string: "https://ada:secret@example.com/inbox")!
        XCTAssertTrue(store.recordNavigation(url, title: ""))
        XCTAssertTrue(store.retitleNavigation(url, title: "Inbox"))
        let visit = try XCTUnwrap(store.recent().first)
        XCTAssertEqual([visit.url, visit.title], ["https://example.com/inbox", "Inbox"])
    }

    func testIdenticalRetitlesDoNotWriteOrRefreshHistory() throws {
        let (store, db) = try fixture()
        let url = URL(string: "https://example.com/title")!
        XCTAssertTrue(store.record([(url, "Old", Date(timeIntervalSince1970: 1)),
                                    (url, "Current", Date(timeIntervalSince1970: 2))]) == 2)
        execute("CREATE TABLE updates (n INTEGER); CREATE TRIGGER count_titles AFTER UPDATE ON visits BEGIN INSERT INTO updates VALUES (1); END", on: db)
        let notifications = observe(store)
        for _ in 0..<100 { XCTAssertTrue(store.retitle(url, title: "Current")) }
        XCTAssertEqual(notifications.total, 0)
        var updates = -1
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM updates", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        updates = Int(sqlite3_column_int(statement, 0))
        XCTAssertEqual(updates, 0)
        XCTAssertTrue(store.retitle(url, title: "Changed"))
        XCTAssertEqual(notifications.total, 1)
        XCTAssertEqual(store.history().map(\.title), ["Changed", "Old"])
    }

    func testFailedNavigationVisitAndItsSuffixRemainAvailableForRetry() async throws {
        let (store, db) = try fixture()
        let first = URL(string: "https://example.com/first-pending")!
        let later = URL(string: "https://example.com/later-pending")!
        execute("CREATE TRIGGER reject_navigation BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'temporary navigation failure'); END", on: db)
        let before = Date.now
        XCTAssertFalse(store.recordNavigation(first, title: "First"))
        let after = Date.now
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertNotNil(store.lastHistoryError)
        XCTAssertTrue(store.recordNavigation(later, title: "Later"))
        XCTAssertTrue(store.history().isEmpty)
        let failedRetry = await store.flushPendingWrites()
        XCTAssertFalse(failedRetry)
        XCTAssertTrue(store.hasPendingWrites)
        execute("DROP TRIGGER reject_navigation", on: db)
        let saved = await store.flushPendingWrites()
        XCTAssertTrue(saved)
        XCTAssertFalse(store.hasPendingWrites)
        XCTAssertNil(store.lastHistoryError)
        XCTAssertEqual(store.history().map(\.title), ["Later", "First"])
        let visit = try XCTUnwrap(store.history().first { $0.url == first.absoluteString })
        XCTAssertGreaterThanOrEqual(visit.at, before)
        XCTAssertLessThanOrEqual(visit.at, after, "Retry preserves the original navigation time")
        _ = await store.flushPendingWrites()
        XCTAssertEqual(store.history().count, 2, "Repeated drains cannot duplicate a saved visit")
    }

    func testAFailedNavigationIsSavedWithoutAnyoneAskingForARetry() async throws {
        let every = Store.retryEvery
        Store.retryEvery = .milliseconds(10)
        defer { Store.retryEvery = every }
        let (store, db) = try fixture()
        sqlite3_busy_timeout(db, 5_000)   // the retries write meanwhile
        execute("CREATE TRIGGER disk_full BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END", on: db)
        XCTAssertFalse(store.recordNavigation(URL(string: "https://example.com/full")!, title: "Full"))
        XCTAssertTrue(store.recordNavigation(URL(string: "https://example.com/after")!, title: "After"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(store.hasPendingWrites)
        execute("DROP TRIGGER disk_full", on: db)
        let deadline = ContinuousClock.now + .seconds(15)
        while store.hasPendingWrites, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.history().map(\.title), ["After", "Full"])
    }

    func testFailedNavigationTitleRetainsItsOrderBeforeLaterVisitAndClear() async throws {
        let (store, db) = try fixture()
        let url = URL(string: "https://example.com/title-pending")!
        XCTAssertTrue(store.recordNavigation(url, title: "Original"))
        execute("CREATE TRIGGER reject_title BEFORE UPDATE ON visits BEGIN SELECT RAISE(ABORT, 'temporary title failure'); END", on: db)
        XCTAssertFalse(store.retitleNavigation(url, title: "Updated"))
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertTrue(store.recordNavigation(url, title: "Later visit"))
        XCTAssertEqual(store.history().map(\.title), ["Original"])
        execute("DROP TRIGGER reject_title", on: db)
        let saved = await store.flushPendingWrites()
        XCTAssertTrue(saved)
        XCTAssertEqual(store.history().map(\.title), ["Later visit", "Updated"])
        XCTAssertFalse(store.hasPendingWrites)
        execute("CREATE TRIGGER reject_insert BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'temporary failure'); END", on: db)
        XCTAssertFalse(store.recordNavigation(url, title: "Discarded by later clear"))
        XCTAssertTrue(store.clearHistory())
        execute("DROP TRIGGER reject_insert", on: db)
        _ = await store.flushPendingWrites()
        XCTAssertTrue(store.history().isEmpty, "Clear follows and removes earlier pending history")
    }

    func testAnAddressTooLongForALinkIsNotKept() throws {
        let (store, _) = try fixture()
        XCTAssertTrue(store.recordNavigation(URL(string: "https://example.com/?" + String(repeating: "a", count: 100_000))!, title: "Long"))
        XCTAssertTrue(store.recordNavigation(URL(string: "https://example.com/?" + String(repeating: "a", count: 10_000))!, title: "Sign-in"))
        XCTAssertEqual(store.history().map(\.title), ["Sign-in"])
    }

    /// One already in history stays here and out of iCloud.
    func testAnAddressTooLongForALinkIsNeitherSentNorDeleted() async throws {
        let (store, _) = try fixture(), profile = UUID()
        XCTAssertTrue(store.record(URL(string: "https://example.com/?" + String(repeating: "a", count: 100_000))!, title: "Long"))
        XCTAssertTrue(store.record(URL(string: "https://example.com/")!, title: "Short"))
        XCTAssertEqual(store.history().count, 2)
        let captured = try await store.captureICloud([.history], profile: profile), long = captured.filter(\.isUnsyncable)
        XCTAssertEqual(long.count, 1)
        XCTAssertEqual(try captured.filter { !$0.isUnsyncable }.map { try JSONDecoder().decode(String.self, from: XCTUnwrap($0.fields["title"])) }, ["Short"])

        // One already in iCloud stays there.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try ICloudJournal(directory: directory, deviceID: "a")
        let sent = ICloudItem(category: .history, id: try XCTUnwrap(long.first).id, profileID: profile, parentID: nil, fields: ["title": Data("Long".utf8)])
        try await journal.capture([sent], enabled: [.history])
        try await journal.acknowledge(await journal.pending(enabled: [.history]))
        try await journal.capture(long, enabled: [.history])
        let pending = await journal.pending(enabled: [.history])
        XCTAssertEqual(pending.count, 0)
    }

    func testFailedRetryDoesNotPublishUncommittedHistory() async throws {
        let (store, db) = try fixture()
        let durable = observe(store)
        let saveState = observe(store, name: Store.historySaveStateChanged)
        execute("CREATE TRIGGER reject_visit BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'retry failure'); END", on: db)
        XCTAssertFalse(store.recordNavigation(URL(string: "https://example.com/retry")!, title: "Pending"))
        XCTAssertEqual(durable.total, 0)
        XCTAssertEqual(saveState.total, 1)
        let failed = await store.flushPendingWrites()
        XCTAssertFalse(failed)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertEqual(durable.total, 0, "A failed retry must not reload committed history")
        XCTAssertEqual(saveState.total, 2, "Retry feedback uses the save-state signal")
        execute("DROP TRIGGER reject_visit", on: db)
        let saved = await store.flushPendingWrites()
        XCTAssertTrue(saved)
        XCTAssertEqual(store.history().map(\.title), ["Pending"])
        XCTAssertEqual(durable.total, 1)
        XCTAssertEqual(saveState.total, 3)
    }

    func testPartialRetryPublishesOnlyItsCommittedPrefix() async throws {
        let (store, db) = try fixture()
        let durable = observe(store)
        execute("CREATE TRIGGER reject_visit BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'queue both'); END", on: db)
        XCTAssertFalse(store.recordNavigation(URL(string: "https://example.com/prefix")!, title: "Prefix"))
        XCTAssertTrue(store.recordNavigation(URL(string: "https://example.com/suffix")!, title: "Suffix"))
        execute("DROP TRIGGER reject_visit; CREATE TRIGGER reject_suffix BEFORE INSERT ON visits WHEN NEW.title = 'Suffix' BEGIN SELECT RAISE(ABORT, 'retain suffix'); END", on: db)
        let partial = await store.flushPendingWrites()
        XCTAssertFalse(partial)
        XCTAssertEqual(store.history().map(\.title), ["Prefix"])
        XCTAssertEqual(durable.total, 1, "A committed prefix still publishes despite a later failure")
        let unchanged = await store.flushPendingWrites()
        XCTAssertFalse(unchanged)
        XCTAssertEqual(durable.total, 1, "An unchanged suffix failure must not republish the prefix")
        execute("DROP TRIGGER reject_suffix", on: db)
        let saved = await store.flushPendingWrites()
        XCTAssertTrue(saved)
        XCTAssertEqual(store.history().map(\.title), ["Suffix", "Prefix"])
        XCTAssertEqual(durable.total, 2)
    }

    func testFailedRetryNoticeStaysInItsRegularProfile() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let previousStores = TabStore.all
        TabStore.all = []
        defer { TabStore.all = previousStores }
        let profileID = UUID()
        let (store, db) = try fixture(profileID: profileID)
        execute("CREATE TRIGGER reject_visit BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'profile retry failure'); END", on: db)
        XCTAssertFalse(store.recordNavigation(URL(string: "https://example.com/owned")!, title: "Pending"))
        let cases = [(UUID(), false, false), (profileID, true, false), (profileID, false, true)]
        for (ownerProfile, isPrivate, shouldNotify) in cases {
            let owner = TabStore(isPrivate: isPrivate, profileID: ownerProfile, session: [])
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            owner.window = window
            defer {
                if let toast = Toasts.shared.current, toast.owner == ObjectIdentifier(owner) {
                    Toasts.shared.dismiss(toast)
                }
                owner.window = nil; window.close(); owner.dropStashes()
                TabStore.all.removeAll { $0 === owner }
                Store.forget(owner.profileID)
            }
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertTrue(Windows.current === owner, "Exercise the real unshown fallback owner")
            let previousToast = Toasts.shared.current?.id
            let saved = await store.flushPendingWrites()
            XCTAssertFalse(saved)
            if shouldNotify {
                let toast = try XCTUnwrap(Toasts.shared.current)
                XCTAssertNotEqual(toast.id, previousToast)
                XCTAssertEqual(toast.owner, ObjectIdentifier(owner))
                XCTAssertEqual(toast.action?.title, "Retry")
            } else {
                // Its owner, not `previousToast`: one left by an earlier test can time out meanwhile.
                XCTAssertNotEqual(Toasts.shared.current?.owner, ObjectIdentifier(owner),
                                  "A retry must not publish into another profile or private window")
            }
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
        }
    }

    func testRejectedSingleWritesDoNotPublishHistoryChanges() throws {
        let (store, db) = try fixture()
        let url = URL(string: "https://example.com/keep")!
        store.record(url, title: "Original")
        let visit = try XCTUnwrap(store.history().first)
        execute("""
            CREATE TRIGGER reject_insert BEFORE INSERT ON visits BEGIN SELECT RAISE(ABORT, 'blocked insert'); END;
            CREATE TRIGGER reject_update BEFORE UPDATE ON visits BEGIN SELECT RAISE(ABORT, 'blocked update'); END;
            CREATE TRIGGER reject_delete BEFORE DELETE ON visits BEGIN SELECT RAISE(ABORT, 'blocked delete'); END;
            """, on: db)
        let notifications = observe(store)
        XCTAssertFalse(store.record(url, title: "Rejected"))
        XCTAssertFalse(store.retitle(url, title: "Rejected"))
        XCTAssertFalse(store.deleteVisit(visit.id))
        XCTAssertFalse(store.forget(url: url.absoluteString))
        XCTAssertFalse(store.clearHistory(since: .distantPast))
        XCTAssertFalse(store.clearHistory())
        XCTAssertTrue(store.lastHistoryError?.contains("blocked delete") == true)
        XCTAssertEqual(store.history(), [visit])
        XCTAssertEqual(notifications.total, 0)
    }

    func testPartialDeletionFailureRollsBackAllDeletedRows() throws {
        let (store, db) = try fixture()
        let url = URL(string: "https://example.com/delete")!
        XCTAssertTrue(store.record(url, title: "First"))
        XCTAssertTrue(store.record(url, title: "Reject"))
        let saved = store.history()
        execute("CREATE TRIGGER reject_delete BEFORE DELETE ON visits WHEN OLD.title = 'Reject' BEGIN SELECT RAISE(FAIL, 'partial delete'); END", on: db)
        let notifications = observe(store)
        XCTAssertFalse(store.clearHistory())
        XCTAssertEqual(store.history(), saved)
        XCTAssertFalse(store.forget(url: url.absoluteString))
        XCTAssertEqual(store.history(), saved)
        XCTAssertEqual(notifications.total, 0)
    }

    func testRejectedImportRollsBackEarlierRowsAndAllowsRetry() throws {
        let (store, db) = try fixture()
        execute("CREATE TRIGGER reject_import BEFORE INSERT ON visits WHEN NEW.title = 'Reject' BEGIN SELECT RAISE(ABORT, 'blocked row'); END", on: db)
        let notifications = observe(store)
        let rows = [(URL(string: "https://example.com/first")!, "First", Date(timeIntervalSince1970: 100)),
                    (URL(string: "https://example.com/reject")!, "Reject", Date(timeIntervalSince1970: 200))]
        XCTAssertNil(store.record(rows))
        XCTAssertTrue(store.lastHistoryError?.contains("blocked row") == true)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertEqual(notifications.total, 0)
        execute("DROP TRIGGER reject_import", on: db)
        XCTAssertEqual(store.record(rows), 2)
        XCTAssertNil(store.lastHistoryError)
        XCTAssertEqual(store.history().map(\.title), ["Reject", "First"])
        XCTAssertEqual(store.history().map { $0.at.timeIntervalSince1970 }, [200, 100])
        XCTAssertEqual(notifications.total, 1)
    }

    func testFailedBeginDoesNotWriteOutsideTransaction() throws {
        let (store, db) = try fixture()
        execute("BEGIN IMMEDIATE", on: db)
        let notifications = observe(store)
        XCTAssertNil(store.record([(URL(string: "https://example.com/locked")!, "Locked", Date.now)]))
        XCTAssertTrue(store.lastHistoryError?.contains("locked") == true)
        execute("ROLLBACK", on: db)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertEqual(notifications.total, 0)
        store.record(URL(string: "https://example.com/retry")!, title: "Retry")
        XCTAssertEqual(store.history().map(\.title), ["Retry"])
    }

    func testFailedCommitRollsBackAndAllowsRetry() throws {
        let (store, db) = try fixture()
        // Change the writer's journal mode before the second connection takes a read lock.
        let writer = try StoreSQLiteFixture.writer(store)
        execute("PRAGMA journal_mode=DELETE", on: writer)
        execute("BEGIN; SELECT * FROM visits", on: db)
        let notifications = observe(store)
        let rows = [(URL(string: "https://example.com/commit")!, "Commit", Date.now)]
        XCTAssertNil(store.record(rows))
        XCTAssertTrue(store.lastHistoryError?.contains("locked") == true)
        execute("ROLLBACK", on: db)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertEqual(notifications.total, 0)
        XCTAssertEqual(store.record(rows), 1)
        XCTAssertEqual(store.history().map(\.title), ["Commit"])
        XCTAssertEqual(notifications.total, 1)
    }

    func testEmptyAndNonWebImportsDoNotPublishHistoryChanges() throws {
        let (store, _) = try fixture()
        let notifications = observe(store)
        XCTAssertEqual(store.record([]), 0)
        XCTAssertEqual(store.record([(URL(string: "about:blank")!, "Blank", Date.now)]), 0)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertEqual(notifications.total, 0)
    }

    func testImportCountExcludesRowsIgnoredBySQLite() throws {
        let (store, db) = try fixture()
        execute("CREATE TRIGGER skip_import BEFORE INSERT ON visits WHEN NEW.title = 'Skip' BEGIN SELECT RAISE(IGNORE); END", on: db)
        XCTAssertEqual(store.record([(URL(string: "https://example.com/save")!, "Save", Date.now),
                                     (URL(string: "https://example.com/skip")!, "Skip", Date.now)]), 1)
        XCTAssertEqual(store.history().map(\.title), ["Save"])
    }

    func testAutomaticRollbackPreservesTheOriginalFailureAndAllowsRetry() throws {
        let (store, db) = try fixture()
        execute("CREATE TRIGGER reject_import BEFORE INSERT ON visits WHEN NEW.title = 'Reject' BEGIN SELECT RAISE(ROLLBACK, 'automatic rollback'); END", on: db)
        XCTAssertNil(store.record([(URL(string: "https://example.com/first")!, "First", Date.now),
                                  (URL(string: "https://example.com/reject")!, "Reject", Date.now)]))
        XCTAssertTrue(store.lastHistoryError?.contains("automatic rollback") == true)
        XCTAssertTrue(store.history().isEmpty)
        XCTAssertTrue(store.record(URL(string: "https://example.com/retry")!, title: "Retry"))
    }

    func testFailedRollbackClosesTheConnectionBeforeLaterWrites() throws {
        let (store, db) = try fixture()
        let writer = try StoreSQLiteFixture.writer(store)
        execute("CREATE TRIGGER reject_import BEFORE INSERT ON visits WHEN NEW.title = 'Reject' BEGIN SELECT RAISE(ABORT, 'blocked row'); END", on: db)
        sqlite3_set_authorizer(writer, { _, action, name, _, _, _ in
            if action == SQLITE_TRANSACTION, let name, String(cString: name) == "ROLLBACK" { return SQLITE_DENY }
            return SQLITE_OK
        }, nil)
        let notifications = observe(store)
        XCTAssertNil(store.record([(URL(string: "https://example.com/first")!, "First", Date.now),
                                  (URL(string: "https://example.com/reject")!, "Reject", Date.now)]))
        XCTAssertTrue(store.lastHistoryError?.contains("Rollback failed") == true)
        XCTAssertFalse(store.record(URL(string: "https://example.com/later")!, title: "Later"))
        XCTAssertTrue(store.lastHistoryError?.contains("Restart Vane") == true)
        XCTAssertEqual(notifications.total, 0)
        var count: Int32 = -1
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM visits", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        count = sqlite3_column_int(statement, 0)
        XCTAssertEqual(count, 0)
    }

    func testBrowserImportReportsDestinationFailureInsteadOfSourceCount() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var source: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("History").path, &source), SQLITE_OK)
        let sourceDB = try XCTUnwrap(source)
        execute("CREATE TABLE urls (url TEXT, title TEXT, last_visit_time INTEGER); INSERT INTO urls VALUES ('https://example.com/import', 'Imported', 13300000000000000)", on: sourceDB)
        sqlite3_close(sourceDB)
        let profileID = UUID()
        let destination = Store.store(for: profileID)
        defer { Store.forget(profileID) }
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(ProfileManager.dbURL(for: profileID, in: Store.directory).path, &blocker), SQLITE_OK)
        let db = try XCTUnwrap(blocker)
        defer { sqlite3_close(db) }
        execute("BEGIN IMMEDIATE", on: db)
        let profile = BrowserProfile(browser: "Chrome", profile: "Test", path: directory,
                                     hasHistory: true, hasBookmarks: false)
        XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: profileID)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Could not save imported history"))
        }
        XCTAssertTrue(destination.history().isEmpty)
        execute("ROLLBACK", on: db)
        let result = try BrowserImport.importAll(from: profile, profileID: profileID)
        XCTAssertEqual(result.history, 1)
        XCTAssertEqual(destination.history().map(\.title), ["Imported"])
    }
}
