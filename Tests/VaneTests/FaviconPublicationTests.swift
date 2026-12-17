import AppKit
import Combine
import Darwin
import WebKit
import XCTest
@testable import vane

@MainActor final class FaviconPublicationTests: XCTestCase {
    private static let artwork = Data("<svg xmlns='http://www.w3.org/2000/svg' width='32' height='32'><rect width='32' height='32' fill='red'/></svg>".utf8)

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Favicon publication timed out")
                throw NSError(domain: "FaviconPublicationTimeout", code: 1)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testPrivateOnlyFetchInPublicCacheDoesNotAuthorizePersistence() async throws {
        TestEnvironment.prepare()
        let profile = UUID(), data = Self.artwork
        let url = URL(string: "https://private-public-cache-\(UUID().uuidString.lowercased()).invalid/")!
        let directory = ProfileManager.faviconDir(for: profile, in: Store.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var cache: Favicons? = Favicons(profileID: profile, fetch: { _ in data })
        let tab = Tab(isPrivate: true, profileID: profile)
        defer { tab.tearDown() }
        tab.park(url: url, Parked(title: "Private fixture"))
        cache?.load(for: tab)
        try await waitUntil { cache?.generation == 1 && tab.favicon != nil }
        // The warm task retains the cache through any authorized disk write and
        // pruning. Check privacy only once even an erroneous write would be finished.
        #if compiler(>=6.3)
        weak let completing = cache
        #else
        weak var completing = cache
        #endif
        cache = nil
        try await waitUntil { completing == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(url.host!).path),
                       "A fetched private-only URL must not gain persistence authorization")
    }

    func testIncognitoCacheNeverWritesFetchedArtwork() async throws {
        TestEnvironment.prepare()
        let data = Self.artwork
        let url = URL(string: "https://incognito-publication-\(UUID().uuidString.lowercased()).invalid/")!
        let file = ProfileManager.faviconDir(for: Profile.incognito.id, in: Store.directory)
            .appendingPathComponent(url.host!)
        defer { try? FileManager.default.removeItem(at: file) }
        var cache: Favicons? = Favicons(profileID: Profile.incognito.id, fetch: { _ in data })
        // Even an accidentally persist-eligible caller cannot make this cache write.
        let tab = Tab(profileID: Profile.incognito.id)
        defer { tab.tearDown() }
        tab.park(url: url, Parked(title: "Incognito fixture"))
        cache?.load(for: tab)
        try await waitUntil { cache?.generation == 1 && tab.favicon != nil }
        #if compiler(>=6.3)
        weak let completing = cache
        #else
        weak var completing = cache
        #endif
        cache = nil
        try await waitUntil { completing == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
