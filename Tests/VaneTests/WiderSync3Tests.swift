import XCTest
@testable import vane
@testable import VaneCore

/// More in iCloud than one exchange may bring in: the fetch stops at its budget, applies what
/// came in with the token for it, sends nothing and goes on next pass (scaled-down limits).
@MainActor
final class WiderSync3Tests: XCTestCase {
    func testFetchPastItsBudgetGoesOnFromTheLastWholePage() async throws {
        let backend = PagedCloudBackend(pages: (0..<6).map { page in (0..<4).map { Self.record("\(page)-\($0)") } })
        let pageBytes = try backend.pages[0].reduce(0) { try $0 + JSONEncoder().encode($1).count }
        backend.budget = pageBytes * 2 + 1
        let transport = ICloudKitTransport(backend: backend)
        transport.fetchBudget = backend.budget
        var state: Data?, keys = Set<String>(), passes = 0
        while true {
            passes += 1
            let result = try await transport.exchange(pending: [Self.record("local")], enabled: [.bookmarks], state: state,
                                                      epochs: [:], persistState: { _ in })
            keys.formUnion(result.received.map(\.key)); state = result.state
            if result.complete { break }
            XCTAssertTrue(backend.sent.isEmpty, "a part of iCloud sends nothing")
            XCTAssertEqual(backend.fetchedThrough, 2 * passes, "the kept token is the last whole page's")
            XCTAssertLessThan(passes, 10)
        }
        XCTAssertEqual(passes, 3)
        XCTAssertEqual(keys, Set(backend.pages.joined().map(\.key)))
        XCTAssertEqual(backend.sent.map(\.key), [Self.record("local").key])
    }
    func testOnePageLargerThanTheBudgetStillMovesOn() async throws {
        let backend = PagedCloudBackend(pages: [[Self.record("a"), Self.record("b")], [Self.record("c")]])
        backend.budget = 1
        let transport = ICloudKitTransport(backend: backend)
        transport.fetchBudget = 1
        var state: Data?, passes = 0
        repeat {
            passes += 1
            let result = try await transport.exchange(pending: [], enabled: [.bookmarks], state: state, epochs: [:], persistState: { _ in })
            state = result.state
            if result.complete { break }
        } while passes < 10
        XCTAssertEqual(passes, 3, "one page per pass, then a pass that finds nothing left")
    }
    func testPartialApplyDoesNotJoin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try ICloudJournal(directory: directory, deviceID: "a")
        try await journal.markApplied([], enabled: [.bookmarks], joined: false)
        let still = await journal.joining([.bookmarks])
        XCTAssertEqual(still, [.bookmarks])
        try await journal.markApplied([], enabled: [.bookmarks])
        let joined = await journal.joining([.bookmarks])
        XCTAssertEqual(joined, [])
    }
    /// A restored backup wins over what every pass of one download brings in, not only the first.
    func testRestoredBackupWinsInEveryPass() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try ICloudJournal(directory: directory, deviceID: "a")
        let restored = ICloudItem(category: .bookmarks, id: "x", profileID: nil, parentID: nil, fields: ["title": Data("restored".utf8)])
        try await journal.capture([restored], enabled: [.bookmarks])
        try await journal.noteRestore([.bookmarks], restored: [.bookmarks: [restored.key]], inventory: nil)
        try await journal.reassertRestored([restored], enabled: [.bookmarks], complete: false)
        var newer = Self.record("x")
        newer.fields["title"] = ICloudField(value: Data("newer".utf8), version: ICloudVersion(vector: ["a": 1, "b": 9], writer: "b", counter: 9))
        try await journal.merge([newer])
        let merged = await journal.items(enabled: [.bookmarks])
        XCTAssertEqual(merged.first?.fields["title"], Data("newer".utf8))
        try await journal.reassertRestored([restored], enabled: [.bookmarks])
        let items = await journal.items(enabled: [.bookmarks]), left = await journal.restored
        XCTAssertEqual(items.first?.fields["title"], Data("restored".utf8))
        XCTAssertNil(left)
    }
    static func record(_ id: String) -> ICloudRecord {
        ICloudRecord(category: .bookmarks, id: id, profileID: nil, parentID: nil,
                     fields: ["title": ICloudField(value: Data(String(repeating: "x", count: 200).utf8),
                                                   version: ICloudVersion(vector: ["b": 1], writer: "b", counter: 1))], deletion: nil)
    }
}

/// Pages in order, the state is the number of pages already handed out, as CKSyncEngine's
/// token covers only the pages before it; the same budget rule as the CloudKit backend.
@MainActor
private final class PagedCloudBackend: ICloudTransportBackend {
    let pages: [[ICloudRecord]]
    var budget = Int.max
    var sent: [ICloudRecord] = []
    var fetchedThrough = 0
    init(pages: [[ICloudRecord]]) { self.pages = pages }
    func discardAccount() async {}
    func exchangeFences(_ outgoing: [ICloudDeletionFence]) async throws -> [ICloudDeletionFence] { [] }
    func account() async throws -> String { "paged" }
    func controls(_ categories: Set<ICloudCategory>) async throws -> [ICloudCategory: String] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0, "epoch") })
    }
    func fetch(enabled: Set<ICloudCategory>, epochs: [ICloudCategory: String], state: Data?,
               persist: @escaping @Sendable (Data) async throws -> Void) async throws -> ICloudBackendExchange {
        var next = state.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        var gate = ICloudFetchBudget(budget: budget), received: [ICloudRecord] = []
        while next < pages.count {
            let bytes = try pages[next].reduce(0) { try $0 + JSONEncoder().encode($1).count }
            guard gate.admit(bytes) else { break }
            received += pages[next]; next += 1
        }
        fetchedThrough = next
        var result = ICloudBackendExchange(received: received, acknowledged: [], state: Data(String(next).utf8))
        result.complete = !gate.truncated
        return result
    }
    func send(_ records: [ICloudRecord], enabled: Set<ICloudCategory>, epochs: [ICloudCategory: String]) async throws -> ICloudBackendExchange {
        sent += records
        return ICloudBackendExchange(received: [], acknowledged: records)
    }
}
