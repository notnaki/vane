import XCTest
import WebKit
@testable import vane

@MainActor private final class FavouriteFixtureLoader: FavouritePreviewLoading {
    var calls = 0
    var cancellations = 0
    var replies = 0
    var wait: Duration = .milliseconds(50)
    var holdReplies = false
    private var pendingReplies: [CheckedContinuation<Void, Never>] = []
    var result: FavouritePreviewResult = .ready(.init(account: "fixture", items: []))
    func load(_ context: FavouritePreviewContext) async -> FavouritePreviewResult {
        calls += 1
        let reply = result
        // Deliberately ignores cancellation: a late WebKit callback must still be refused.
        if holdReplies { await withCheckedContinuation { pendingReplies.append($0) } }
        else { try? await Task.sleep(for: wait) }
        replies += 1
        return reply
    }
    func cancel() { cancellations += 1 }
    func releaseReplies() {
        holdReplies = false
        let replies = pendingReplies
        pendingReplies = []
        replies.forEach { $0.resume() }
    }
}

@MainActor final class FavouritePreviewLifecycleTests: XCTestCase {
    private func settle(_ condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        // A cap, not a speed check: WebKit cookie reads slow down late in a full run.
        let clock = ContinuousClock(), deadline = ContinuousClock.now + .seconds(20)
        while !condition(), clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Fixture did not reach its expected state", file: file, line: line)
    }
    private func context(_ profile: UUID = UUID()) -> FavouritePreviewContext {
        FavouritePreviewContext(profileID: profile, url: URL(string: "https://github.com/")!)!
    }

    func testFinalSessionProofRejectsChangedAccountEvenWithoutCookieNotification() async throws {
        TestEnvironment.prepare()
        let loader = FavouriteFixtureLoader(), owner = UUID()
        loader.holdReplies = true
        defer { loader.releaseReplies() }
        let a = context(ProfileManager.shared.active.id)
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let store = dataStore.httpCookieStore
        defer { withExtendedLifetime(dataStore) {} }
        func cookie(_ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.domain: ".github.com", .path: "/", .name: "user_session", .value: value, .secure: "TRUE"])!
        }
        func fingerprint() async -> FavouriteSessionFingerprint {
            let cookies = await withCheckedContinuation { continuation in
                store.getAllCookies { continuation.resume(returning: $0) }
            }
            return FavouriteSessionFingerprint(cookies)
        }
        await store.setCookie(cookie("original-session"))
        let original = await fingerprint()
        XCTAssertTrue(original.hasAuthentication(for: .github))
        let previews = FavouritePreviews(loader: loader, observeSessions: true,
            sessionObserverFactory: { id, coordinator in
                let observer = FavouriteSessionObserver(profileID: id, previews: coordinator, store: store)
                // Isolate final cookie proof from automatic notification invalidation.
                // The post-load comparison must protect data independently of callbacks.
                observer.previews = nil
                return observer
            })
        previews.request(a, owner: owner)
        try await settle { loader.calls == 1 }
        await store.setCookie(cookie("replacement-session"))
        let replacement = await fingerprint()
        XCTAssertNotEqual(original, replacement)
        loader.releaseReplies()
        try await settle { loader.replies == 1 && previews.state != .loading }
        XCTAssertEqual(previews.state, .unavailable, "An extracted account must not publish after its session changes")
        previews.dismiss(owner: owner)
        previews.request(a, owner: owner, account: "fixture")
        try await settle { previews.state != .loading }
        XCTAssertEqual(previews.state, .unavailable, "The rejected account must not have entered the cache")
        previews.dismiss(owner: owner)
    }

    func testInvalidationRetiresContentAndInflightReplyOnlyForOwningProfile() async throws {
        let loader = FavouriteFixtureLoader()
        let previews = FavouritePreviews(loader: loader)
        let a = context(), b = context(), owner = UUID()
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.calls == 1 }
        previews.invalidate(profileID: b.profileID)
        XCTAssertEqual(previews.owner, owner)
        previews.invalidate(profileID: a.profileID)
        try await settle { loader.replies == 1 }
        XCTAssertNil(previews.owner)
        XCTAssertEqual(previews.state, .loading)
    }
    func testReplacementAndAccountIsolation() async throws {
        let loader = FavouriteFixtureLoader()
        let coordinator = FavouritePreviews(loader: loader)
        let a = context(), b = context(), first = UUID(), second = UUID()
        coordinator.request(a, owner: first, account: "fixture")
        try await settle { loader.calls == 1 }
        coordinator.request(b, owner: second, account: "other")
        try await settle { loader.replies == 2 && coordinator.state == .unavailable }
        XCTAssertEqual(coordinator.owner, second)
        // The page came back as a different account than the live favourite: fail closed.
        XCTAssertEqual(coordinator.state, .unavailable)
        coordinator.dismiss(owner: second)
    }
    func testStaleRefreshFailureAndSignedOutAreDistinct() async throws {
        let loader = FavouriteFixtureLoader()
        var clock = Date(timeIntervalSince1970: 1000)
        let previews = FavouritePreviews(loader: loader, now: { clock })
        let a = context(), owner = UUID()
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.replies == 1 && previews.state == .ready(.init(account: "fixture", items: [])) }
        previews.dismiss(owner: owner)
        clock = clock.addingTimeInterval(121)
        loader.result = .unavailable
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.replies == 2 && previews.state == .stale(.init(account: "fixture", items: [])) }
        XCTAssertEqual(previews.state, .stale(.init(account: "fixture", items: [])))
        previews.dismiss(owner: owner)
        clock = clock.addingTimeInterval(31)
        loader.result = .signedOut
        previews.request(a, owner: owner, account: "fixture")
        try await settle { previews.state == .signedOut }
        XCTAssertEqual(previews.state, .signedOut)
        previews.dismiss(owner: owner)
        clock = clock.addingTimeInterval(31)
        loader.result = .unavailable
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.replies == 4 && previews.state == .unavailable }
        XCTAssertEqual(previews.state, .unavailable, "Signing out must purge the old account cache")
        previews.dismiss(owner: owner)
    }

    func testClearingBlocksReloadsUntilCompletionAndDisablePurgesCache() async throws {
        let loader = FavouriteFixtureLoader()
        let coordinator = FavouritePreviews(loader: loader), a = context(), owner = UUID()
        coordinator.beginClearing(profileID: a.profileID)
        coordinator.request(a, owner: owner, account: "fixture")
        XCTAssertEqual(loader.calls, 0)
        XCTAssertEqual(coordinator.state, .unavailable)
        coordinator.endClearing(profileID: a.profileID)
        coordinator.request(a, owner: owner, account: "fixture")
        try await settle { coordinator.state == .ready(.init(account: "fixture", items: [])) }
        XCTAssertEqual(loader.calls, 1)
        coordinator.preferencesChanged()
        XCTAssertNil(coordinator.owner)
        coordinator.request(a, owner: owner, account: "fixture")
        try await settle { loader.replies == 2 && coordinator.state == .ready(.init(account: "fixture", items: [])) }
        XCTAssertEqual(loader.calls, 2)
        coordinator.dismiss(owner: owner)
    }

    func testCookieChangesClearContentAndOnlyRestartInflightWorkOnce() async throws {
        let loader = FavouriteFixtureLoader()
        // Session changes must happen while both replies are still in flight,
        // even when a busy runner delays this test beyond the usual 50 ms reply.
        loader.holdReplies = true
        defer { loader.releaseReplies() }
        let coordinator = FavouritePreviews(loader: loader), a = context(), owner = UUID()
        coordinator.request(a, owner: owner, account: "fixture")
        try await settle { loader.calls == 1 }
        coordinator.sessionChanged(profileID: a.profileID)
        try await settle { loader.calls == 2 }
        XCTAssertEqual(coordinator.owner, owner)
        coordinator.sessionChanged(profileID: a.profileID)
        loader.releaseReplies()
        try await settle { loader.replies == 2 }
        XCTAssertEqual(coordinator.state, .unavailable)
        XCTAssertLessThanOrEqual(loader.calls, 2)
        coordinator.dismiss(owner: owner)
    }

    func testRoutineCookieUpdatesDoNotCancelPreviewButSessionChangesDo() async throws {
        _ = NSApplication.shared
        let loader = FavouriteFixtureLoader()
        loader.holdReplies = true
        defer { loader.releaseReplies() }
        let previews = FavouritePreviews(loader: loader), a = context(), owner = UUID()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let store = dataStore.httpCookieStore
        func cookie(_ name: String, _ value: String, domain: String = ".github.com") -> HTTPCookie {
            HTTPCookie(properties: [.domain: domain, .path: "/", .name: name, .value: value, .secure: "TRUE"])!
        }
        await store.setCookie(cookie("user_session", "fixture-session"))
        let observer = FavouriteSessionObserver(profileID: a.profileID, previews: previews, store: store)
        defer { observer.detach(); withExtendedLifetime(dataStore) {} }
        await observer.ready()
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.calls == 1 }
        let cancellations = loader.cancellations
        await store.setCookie(cookie("_gh_sess", "ordinary-page-update"))
        await store.setCookie(cookie("unrelated", "other-site", domain: ".example.test"))
        // Exercise the same snapshot comparison as cookie-store notifications.
        observer.refresh()
        await observer.ready()
        XCTAssertEqual(loader.calls, 1)
        XCTAssertEqual(loader.cancellations, cancellations)
        XCTAssertEqual(previews.owner, owner)
        await store.setCookie(cookie("user_session", "changed-session"))
        observer.refresh()
        await observer.ready()
        try await settle { loader.calls == 2 }
        loader.releaseReplies()
        previews.dismiss(owner: owner)
    }

    func testRepeatHoverWithoutLivePageReusesVerifiedSessionAndRetiresItOnChange() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let store = dataStore.httpCookieStore
        func cookie(_ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.domain: ".github.com", .path: "/", .name: "user_session", .value: value, .secure: "TRUE"])!
        }
        await store.setCookie(cookie("fixture-session"))
        var clock = Date(timeIntervalSince1970: 1000)
        let loader = FavouriteFixtureLoader()
        var observer: FavouriteSessionObserver?
        let previews = FavouritePreviews(loader: loader, observeSessions: true, now: { clock }, sessionObserverFactory: { profile, previews in
            let value = FavouriteSessionObserver(profileID: profile, previews: previews, store: store)
            observer = value
            return value
        })
        let a = context(ProfileManager.shared.active.id), owner = UUID()
        defer { previews.dismiss(owner: owner); observer?.detach(); withExtendedLifetime(dataStore) {} }
        previews.request(a, owner: owner)
        try await settle { loader.replies == 1 && previews.state == .ready(.init(account: "fixture", items: [])) }
        previews.dismiss(owner: owner)
        clock = clock.addingTimeInterval(31)
        previews.request(a, owner: owner)
        try await settle { previews.state == .ready(.init(account: "fixture", items: [])) }
        XCTAssertEqual(loader.calls, 1, "Repeat hover should not reload the service website")
        previews.dismiss(owner: owner)
        await store.setCookie(cookie("replacement-session"))
        observer?.refresh()
        await observer?.ready()
        clock = clock.addingTimeInterval(31)
        previews.request(a, owner: owner)
        try await settle { previews.state == .ready(.init(account: "fixture", items: [])) }
        XCTAssertEqual(loader.calls, 2, "A changed session must load and verify again")
    }

    func testInvalidationRetiresClosedWarmCompletionBeforeItCanCache() async throws {
        let loader = FavouriteFixtureLoader()
        loader.holdReplies = true
        defer { loader.releaseReplies() }
        let previews = FavouritePreviews(loader: loader), a = context(), owner = UUID()
        previews.request(a, owner: owner, account: "fixture")
        try await settle { loader.calls == 1 }
        previews.dismiss(owner: owner)
        previews.invalidate(profileID: a.profileID)
        loader.releaseReplies()
        try await settle { loader.replies == 1 }
        previews.request(a, owner: owner, account: "fixture")
        try await settle { previews.state == .ready(.init(account: "fixture", items: [])) }
        XCTAssertEqual(loader.calls, 2, "Invalidated in-flight data must never repopulate the cache")
        previews.dismiss(owner: owner)
    }

}
