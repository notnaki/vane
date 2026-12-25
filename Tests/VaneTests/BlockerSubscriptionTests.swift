import XCTest
@testable import vane
@testable import VaneBlocker
@testable import VaneSync
import VaneCore

@MainActor final class BlockerSubscriptionTests: XCTestCase {
    func testDueScheduleUsesAttemptsForBackoffAndSuccessForDailyInterval() {
        let now = Date(timeIntervalSince1970: 100_000)
        var item = FilterSubscription(url: URL(string: "https://lists.example/filter.txt")!)
        XCTAssertTrue(item.isDue(at: now))
        item.lastAttempt = now
        item.lastError = "Offline"
        XCTAssertFalse(item.isDue(at: now.addingTimeInterval(3599)))
        XCTAssertTrue(item.isDue(at: now.addingTimeInterval(3600)))
        item.lastSuccess = now; item.lastError = nil
        XCTAssertFalse(item.isDue(at: now.addingTimeInterval(86399)))
        XCTAssertTrue(item.isDue(at: now.addingTimeInterval(86400)))
        // The clock was set back: due at once, not when it catches up.
        XCTAssertTrue(item.isDue(at: now.addingTimeInterval(-86_400)))
    }

    /// A list host streaming an endless body is cut off at the limit, not after the whole timeout.
    func testListDownloadStopsReadingPastTheSizeLimit() async throws {
        struct Endless: AsyncSequence, AsyncIteratorProtocol {
            var sent = 0
            mutating func next() async -> UInt8? { sent += 1; return sent > 10_000 ? nil : 0x61 }
            func makeAsyncIterator() -> Endless { self }
        }
        let small = try await FilterSubscriptions.collect(Endless(), limit: 10_000)
        XCTAssertEqual(small.count, 10_000)
        do {
            _ = try await FilterSubscriptions.collect(Endless(), limit: 9_999)
            XCTFail("A body one byte over the limit must fail")
        } catch {}
    }

    func testFailedUpdatesRetainSourceValidatorsAndPersistFailureStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var calls = 0
        let manager = FilterSubscriptions(directory: directory, fetch: { item in
            calls += 1
            if calls == 1 { return .init(status: 200, text: "||working.example^", etag: "one") }
            XCTAssertEqual(item.etag, "one")
            return .init(status: 200, text: "||replacement.example^")
        }, validate: { text in
            if text.contains("replacement") { throw BlockerFiles.Failure("Compile failed") }
        })
        try await manager.add(URL(string: "https://lists.example/filter.txt")!)
        let id = try XCTUnwrap(manager.items.first?.id)
        await manager.update(id)
        XCTAssertEqual(manager.items[0].text, "||working.example^")
        XCTAssertEqual(manager.items[0].etag, "one")
        XCTAssertNotNil(manager.items[0].lastError)
        XCTAssertEqual(try FilterSubscriptions.read(directory: directory).first?.text, "||working.example^")
    }

    /// An update that never reports back must already be on disk as a failed attempt.
    func testAttemptIsSavedBeforeTheListIsParsed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var text = "||working.example^"
        var saved: [FilterSubscription] = []
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 200, text: text) }, validate: { _ in }, persist: { items in
            try FilterSubscriptions.write(items, directory: directory)
            saved += try FilterSubscriptions.read(directory: directory)
        })
        try await manager.add(URL(string: "https://lists.example/filter.txt")!)
        let accepted = manager.items[0]
        XCTAssertNil(accepted.lastError)
        XCTAssertEqual(saved.last, accepted)
        saved = []
        text = "<!doctype html><html>error</html>" // Fails in the parse step, before any commit.
        await manager.update(accepted.id)
        XCTAssertEqual(saved.count, 2)
        let started = try XCTUnwrap(saved.first)
        let attempt = try XCTUnwrap(started.lastAttempt)
        XCTAssertEqual(started.text, accepted.text)
        XCTAssertNotNil(started.lastError)
        XCTAssertNotEqual(started.lastError, saved.last?.lastError)
        XCTAssertFalse(started.isDue(at: attempt.addingTimeInterval(3599)))
        XCTAssertTrue(started.isDue(at: attempt.addingTimeInterval(3601)))
    }

    /// Every acceptance compiles all rules, so lists due together share one and an unchanged list has none.
    func testListsDueTogetherAreCompiledOnceAndUnchangedOnesNotAtAll() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var version = 1, compiled = 0, applied = 0
        let manager = FilterSubscriptions(directory: directory, fetch: { .init(status: 200, text: "||v\(version).\($0.url.host!)^") }, validate: { text in
            compiled += 1
            if text.contains("v3.two") { throw BlockerFiles.Failure("Compile failed") }
        }, changed: { applied += 1 })
        try await manager.add(URL(string: "https://one.example/filter.txt")!)
        try await manager.add(URL(string: "https://two.example/filter.txt")!)
        compiled = 0; applied = 0
        await manager.updateDue(force: true)
        XCTAssertEqual([compiled, applied], [0, 0])
        XCTAssertNil(manager.items[0].lastError)
        version = 2
        await manager.updateDue(force: true)
        XCTAssertEqual([compiled, applied], [1, 1])
        XCTAssertEqual(manager.items.map(\.text), ["||v2.one.example^", "||v2.two.example^"])
        // One of them at fault does not hold back the other.
        version = 3
        await manager.updateDue(force: true)
        XCTAssertEqual(manager.items.map(\.text), ["||v3.one.example^", "||v2.two.example^"])
        XCTAssertEqual(manager.items.map { $0.lastError == nil }, [true, false])
        XCTAssertEqual(try FilterSubscriptions.read(directory: directory), manager.items)
        XCTAssertTrue(manager.updating.isEmpty)
    }

    func testHideCookieBannersAddsItsListOnceAndTakesItAway() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 200, text: "##.cookie-notice") }, validate: { _ in })
        let other = URL(string: "https://lists.example/filter.txt")!
        try await manager.add(other)
        XCTAssertNil(manager.cookieBannerList)
        // Twice at once, as a second click while the first waits for another list's update.
        async let first: Void = manager.hideCookieBanners(true)
        async let second: Void = manager.hideCookieBanners(true)
        _ = try await (first, second)
        XCTAssertEqual(manager.items.map(\.url), [other, FilterSubscriptions.cookieBanners.url])
        XCTAssertEqual(manager.cookieBannerList?.id, FilterSubscriptions.cookieBanners.id)
        XCTAssertEqual(manager.cookieBannerList?.text, "##.cookie-notice")
        try await manager.hideCookieBanners(false)
        XCTAssertEqual(manager.items.map(\.url), [other])
        // The same list, subscribed by hand, turns the switch on, and the switch takes it away.
        try await manager.add(FilterSubscriptions.cookieBanners.url)
        XCTAssertNotNil(manager.cookieBannerList)
        try await manager.hideCookieBanners(false)
        XCTAssertNil(manager.cookieBannerList)
    }

    /// A backup carries the addresses of the lists, not the lists.
    func testARestoredBackupBringsItsListsBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let domains = (0..<2).map { _ in "vane.tests.filters.\(UUID().uuidString)" }
        let defaults = try domains.map { try XCTUnwrap(UserDefaults(suiteName: $0)) }
        defer {
            try? FileManager.default.removeItem(at: directory)
            for (domain, store) in zip(domains, defaults) { store.removePersistentDomain(forName: domain) }
        }
        func manager(_ index: Int) -> FilterSubscriptions {
            FilterSubscriptions(directory: directory.appendingPathComponent("\(index)"),
                                fetch: { .init(status: 200, text: "||\($0.url.host!)^") }, validate: { _ in }, defaults: defaults[index])
        }
        let old = manager(0), new = manager(1)
        try await old.add(URL(string: "https://one.example/filter.txt")!)
        try await old.add(URL(string: "https://two.example/filter.txt")!)
        try await new.add(URL(string: "https://two.example/filter.txt")!)
        try await new.add(URL(string: "https://mine.example/filter.txt")!)

        func library(_ index: Int) -> BackupLibrary {
            BackupLibrary(directory: directory, defaults: defaults[index], domain: domains[index])
        }
        try library(1).applyPreferences(library(0).currentPreferences())
        await new.adoptRestored()
        await new.updateDue()

        XCTAssertEqual(new.items.map { $0.url.host }, ["two.example", "mine.example", "one.example"])
        XCTAssertEqual(new.items.last?.id, old.items.first?.id)
        XCTAssertEqual(new.items.last?.text, "||one.example^")
        XCTAssertNil(defaults[1].object(forKey: FilterSubscriptions.restoredKey), "once")
        XCTAssertEqual((defaults[1].array(forKey: FilterSubscriptions.backupKey) as? [[String]])?.count, 3)
    }

    func testNotModifiedRequiresAcceptedSourceAndRetainsDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 304) }, validate: { _ in })
        try await manager.add(URL(string: "https://lists.example/filter.txt")!)
        XCTAssertTrue(manager.items[0].text.isEmpty)
        XCTAssertNotNil(manager.items[0].lastError)
        XCTAssertNil(manager.items[0].lastSuccess)
    }

    func testHTMLOrEmptyDownloadNeverReplacesAcceptedSource() async throws {
        for text in ["<!doctype html><html>error</html>", "! empty list", "/(regex|alternative)/"] {
            XCTAssertThrowsError(try FilterSubscriptions.usableText(.init(status: 200, text: text)))
        }
    }

    func testInvalidURLsAndDuplicateSubscriptionsAreRejected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 200, text: "||ads.example^") }, validate: { _ in })
        for value in ["file:///tmp/list.txt", "https://user:pass@lists.example/filter", "http://lists.example/filter"] {
            do { try await manager.add(URL(string: value)!); XCTFail(value) } catch { }
        }
        let url = URL(string: "https://lists.example/filter")!
        try await manager.add(url)
        do { try await manager.add(url); XCTFail("duplicate") } catch { }
        XCTAssertEqual(manager.items.count, 1)
    }

    func testPersistenceFailureLeavesAcceptedStateIntact() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var fail = false
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 200, text: "||ads.example^") }, validate: { _ in }, persist: { items in
            if fail { throw BlockerFiles.Failure("Disk full") }
            try FilterSubscriptions.write(items, directory: directory)
        })
        try await manager.add(URL(string: "https://lists.example/filter")!)
        let before = manager.items
        fail = true
        await manager.update(before[0].id)
        XCTAssertEqual(manager.items[0].text, before[0].text)
        XCTAssertEqual(manager.items[0].lastSuccess, before[0].lastSuccess)
        XCTAssertNotNil(manager.storageError)
        XCTAssertEqual(try FilterSubscriptions.read(directory: directory), before)
    }
}

extension BlockerSubscriptionTests {
    func testRemovalIsValidatedBeforeChangingSavedSources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var reject = false
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in .init(status: 200, text: "||ads.example^") }, validate: { _ in
            if reject { throw BlockerFiles.Failure("Remaining sources fail compilation") }
        })
        try await manager.add(URL(string: "https://lists.example/filter")!)
        let before = manager.items
        reject = true
        await manager.remove(before[0].id)
        XCTAssertEqual(manager.items, before)
        XCTAssertEqual(try FilterSubscriptions.read(directory: directory), before)
        XCTAssertNotNil(manager.storageError)
    }

    func testNotModifiedPreservesAcceptedTextAndReport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var calls = 0
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in
            calls += 1
            return calls == 1 ? .init(status: 200, text: "||ads.example^\n/(regex|alternative)/", etag: "tag") : .init(status: 304)
        }, validate: { _ in })
        try await manager.add(URL(string: "https://lists.example/filter")!)
        let before = manager.items[0]
        await manager.update(before.id)
        XCTAssertEqual(manager.items[0].text, before.text)
        XCTAssertEqual(manager.items[0].report, before.report)
        XCTAssertEqual(manager.items[0].etag, before.etag)
        XCTAssertNil(manager.items[0].lastError)
    }

    func testCorruptStoreCannotBeOverwrittenByAddingOrRemoving() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("subscriptions.json")
        try Data("broken".utf8).write(to: file)
        let manager = FilterSubscriptions(directory: directory, fetch: { _ in XCTFail("must not fetch"); return .init(status: 200) }, validate: { _ in })
        do { try await manager.add(URL(string: "https://lists.example/filter")!); XCTFail("must fail") } catch { }
        await manager.remove(UUID())
        XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
    }
}

extension BlockerSubscriptionTests {
    func testRequestsOnlyUseValidatorsForAcceptedSource() {
        var item = FilterSubscription(url: URL(string: "https://lists.example/filter")!)
        item.etag = "tag"; item.lastModified = "yesterday"
        XCTAssertNil(FilterSubscriptions.request(for: item).value(forHTTPHeaderField: "If-None-Match"))
        item.text = "||accepted.example^"
        let request = FilterSubscriptions.request(for: item)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "tag")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Modified-Since"), "yesterday")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }
}

extension BlockerSubscriptionTests {
    func testUnbalancedConditionalsCannotReplaceAcceptedSource() {
        for text in ["||a.example^\n!#if env_chromium", "!#endif\n||a.example^", "!#else\n||a.example^"] {
            XCTAssertThrowsError(try FilterSubscriptions.usableText(.init(status: 200, text: text)))
        }
    }
}
