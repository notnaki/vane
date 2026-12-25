// Compile the real BrowserAI dispatcher with deterministic substitutes only at framework,
// network and credential boundaries. No Keychain, UI, Neural Engine or real HTTP is used.
import Foundation
import SwiftUI
import Security

@MainActor final class Gate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
@MainActor enum Boundary {
    static var gate: Gate?
    static var requests = 0
    static var cancelledCredentials = 0
    static var failure: ChatGPTFailure?
    static var reasons: [String] = []
}
enum Store {
    static let overrideDirectory: String? = FileManager.default.temporaryDirectory.appendingPathComponent("vane-ai-routing-" + UUID().uuidString).path
    static var directory: URL { URL(fileURLWithPath: overrideDirectory!) }
}
extension UserDefaults {
    static let fixtureSuite = "routing-" + UUID().uuidString
    @MainActor static let vane = UserDefaults(suiteName: fixtureSuite)!
    static func suiteName(forDataDir: String) -> String { "offline-routing-fixture" }
}
@MainActor enum TidyTitles { static func invalidateGeneratedNames() {} }
@MainActor enum AIKeys {
    static var values: [String: String] = [:]
    static func read(account: String, namespace: String?) -> String? { values[account] }
    static func save(_ key: String, account: String, namespace: String?) -> OSStatus { values[account] = key; return errSecSuccess }
    static func remove(account: String, namespace: String?) -> OSStatus { values[account] = nil; return errSecSuccess }
}
@MainActor final class ChatGPTSession {
    let registration: ChatGPTRegistration
    var signedOut = false
    let read: () -> ChatGPTOAuth.Credentials?
    init(registration: ChatGPTRegistration, lockURL: URL, read: @escaping () -> ChatGPTOAuth.Credentials?, write: @escaping (ChatGPTOAuth.Credentials?) -> Bool) { self.registration = registration; self.read = read }
    func credentials() async throws -> ChatGPTOAuth.Credentials {
        await Boundary.gate?.wait()
        if Task.isCancelled { Boundary.cancelledCredentials += 1 }
        return read()!
    }
    func invalidate() {}
    func signOut() async throws -> Bool { signedOut = true; return true }
}
@MainActor enum ChatGPTResponses {
    struct Model { let slug: String }
    static func catalog(token: String) async throws -> [Model] { [] }
    static func complete(_ config: CloudAI.Configuration, token: String, prompt: String, isPrivate: Bool) async throws -> String { Boundary.requests += 1; if let failure = Boundary.failure { throw failure }; return #"{"stem":"returned-file","text":"Returned title","groups":[{"name":"Group","tabs":[1,2]}]}"# }
}
@MainActor enum AppleAI {
    static var ready: Bool { true }
    static var unavailableReason: String? { nil }
    static func shortTitle(for: String, url: URL, vary: Bool = false) async -> String? { await Boundary.gate?.wait(); return "Local title" }
    static func filename(for: String, pageTitle: String?, sourceURL: URL, content: String? = nil) async -> String? { await Boundary.gate?.wait(); return "local-file.txt" }
    static func group(_ tabs: [(id: String, title: String, host: String)]) async -> [(name: String, ids: [String])]? { await Boundary.gate?.wait(); return [("Local group", tabs.map(\.id))] }
    static func prompt(_ text: String, ask: String, limit: Int = 1000) -> String { text + ask }
    static func titleContext(_ url: URL) -> String { "Host: \(url.host() ?? "")\n" }
    static func safeFilename(_ stem: String, extension: String) -> String? { stem }
    static func worthGrouping(_ count: Int) -> Bool { count >= 2 }
    static func listing(_ tabs: [(id: String, title: String, host: String)]) -> String { "fixture" }
    static func tidyGroups(_ groups: [(String, [Int])], ids: [String]) -> [(name: String, ids: [String])]? { [("Group", ids)] }
    static func summarizeStream(_ text: String, sentences: Int) -> AsyncStream<String> { AsyncStream { $0.yield("Local summary"); $0.finish() } }
    static func payload(_ text: String) -> String? { text }
    static func plausibleSummary(_ s: String, sentences: Int, of: String) -> Bool { true }
    static func askPrompt(page: String, question: String, history: [(question: String, answer: String)]) -> String { page + question }
    static func askStream(page: String, question: String, history: [(question: String, answer: String)]) -> AsyncStream<String> { AsyncStream { $0.yield("Local"); $0.yield("Local answer"); $0.finish() } }
}

@main struct BrowserAIRoutingHarness {
    @MainActor static func main() async {
        defer { UserDefaults.vane.removePersistentDomain(forName: UserDefaults.fixtureSuite) }
        var checks: [(String, Bool)] = []
        UserDefaults.vane.removeObject(forKey: "appleAI")
        checks.append(("absent master preference keeps every AI route off", !BrowserAI.enabled && AIFeature.allCases.allSatisfy { !BrowserAI.ready(for: $0) }))
        UserDefaults.vane.set(true, forKey: "appleAI")
        checks.append(("explicit saved AI opt-in survives", BrowserAI.enabled))
        UserDefaults.vane.set(false, forKey: "appleAI")
        checks.append(("explicit saved AI opt-out survives", !BrowserAI.enabled))
        func setup(_ feature: AIFeature, cloud: Bool) -> AIConnection {
            var connection = AIConnection(provider: .chatGPT); connection.model = "fixture"
            connection.registration = .init(clientID: "oaiapp_fixture", subject: "fixture", email: nil)
            var state = AIConnections(); state.connections = [connection]
            if cloud { state.route(feature, to: connection.id) }
            UserDefaults.vane.set(true, forKey: "appleAI"); BrowserAI.save(state)
            let grant = ChatGPTOAuth.Credentials(accessToken: "fixture", refreshToken: "fixture", idToken: "fixture", scopes: ["chatgpt.tokens.use.direct"], expiresAt: .distantFuture)
            AIKeys.values[connection.credentialAccount] = grant.stored
            Boundary.requests = 0; Boundary.cancelledCredentials = 0; Boundary.gate = nil
            return connection
        }
        func waitForGate(_ gate: Gate) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !gate.entered, ContinuousClock.now < deadline { await Task.yield() }
            return gate.entered
        }
        let url = URL(string: "https://fixture.example/article")!
        _ = setup(.summaries, cloud: true)
        let queuedMasterStream = BrowserAI.summarizeStream("Page text queued before master off/on", sentences: 2)
        let queuedMasterRevision = BrowserAI.revision
        let beforeQueuedMasterUploads = Boundary.requests
        BrowserAI.enabledBinding.wrappedValue = false
        BrowserAI.enabledBinding.wrappedValue = true
        var queuedMasterResults: [String] = []
        for await value in queuedMasterStream { queuedMasterResults.append(value) }
        print("EVIDENCE queued master: beforeUploads=\(beforeQueuedMasterUploads) revision=\(queuedMasterRevision)->\(BrowserAI.revision) uploads=\(Boundary.requests) results=\(queuedMasterResults.count)")
        checks.append(("master off/on before producer starts prevents queued page-text upload", beforeQueuedMasterUploads == 0 && Boundary.requests == 0 && queuedMasterResults.isEmpty))
        let queuedFirst = setup(.summaries, cloud: true)
        var queuedSecond = queuedFirst
        queuedSecond.id = UUID(); queuedSecond.name = "Second account"
        AIKeys.values[queuedSecond.credentialAccount] = AIKeys.values[queuedFirst.credentialAccount]
        var queuedState = BrowserAI.state; queuedState.connections.append(queuedSecond); BrowserAI.save(queuedState)
        let queuedRouteStream = BrowserAI.summarizeStream("Page text authorized for the earlier account", sentences: 2)
        let queuedRouteRevision = BrowserAI.revision
        let beforeQueuedRouteUploads = Boundary.requests
        queuedState.route(.summaries, to: queuedSecond.id); BrowserAI.save(queuedState)
        var queuedRouteResults: [String] = []
        for await value in queuedRouteStream { queuedRouteResults.append(value) }
        print("EVIDENCE queued route: beforeUploads=\(beforeQueuedRouteUploads) revision=\(queuedRouteRevision)->\(BrowserAI.revision) uploads=\(Boundary.requests) results=\(queuedRouteResults.count)")
        checks.append(("route switch before producer starts cannot upload old text to new account", beforeQueuedRouteUploads == 0 && Boundary.requests == 0 && queuedRouteResults.isEmpty))
        _ = setup(.summaries, cloud: true)
        let queuedFreshStream = BrowserAI.summarizeStream("Fresh queued text without a settings edge", sentences: 2)
        let queuedFreshRevision = BrowserAI.revision
        BrowserAI.enabledBinding.wrappedValue = true
        var queuedFreshResults: [String] = []
        for await value in queuedFreshStream { queuedFreshResults.append(value) }
        checks.append(("same-value master write preserves fresh queued summary", BrowserAI.revision == queuedFreshRevision && Boundary.requests == 1 && queuedFreshResults.count == 1))
        _ = setup(.summaries, cloud: true)
        let refresh = Gate(); Boundary.gate = refresh
        let summary = Task { @MainActor in
            var values: [String] = []
            for await value in BrowserAI.summarizeStream("Private article content", sentences: 2) { values.append(value) }
            return values
        }
        let entered = await waitForGate(refresh)
        var state = BrowserAI.state; state.route(.summaries, to: nil); BrowserAI.save(state)
        refresh.release()
        let result = await summary.value
        checks.append(("route changes during refresh prevent page-text upload", entered && Boundary.requests == 0 && result.isEmpty))
        _ = setup(.summaries, cloud: true)
        let masterRefresh = Gate(); Boundary.gate = masterRefresh
        let masterSummary = Task { @MainActor in
            var values: [String] = []
            for await value in BrowserAI.summarizeStream("Page text from before disabling AI", sentences: 2) { values.append(value) }
            return values
        }
        let masterEntered = await waitForGate(masterRefresh)
        let beforeMaster = BrowserAI.revision
        // Exercise the same production Binding used by Settings → Max.
        let masterEnabled = BrowserAI.enabledBinding
        masterEnabled.wrappedValue = false
        let disabledRevision = BrowserAI.revision
        let offPersisted = !BrowserAI.enabled && !UserDefaults.vane.bool(forKey: "appleAI")
        masterEnabled.wrappedValue = true
        let afterMaster = BrowserAI.revision
        masterRefresh.release()
        let masterResult = await masterSummary.value
        print("EVIDENCE master off/on: entered=\(masterEntered) enabled=\(BrowserAI.enabled) revision=\(beforeMaster)->\(afterMaster) uploads=\(Boundary.requests) results=\(masterResult.count)")
        checks.append(("master off/on during refresh prevents stale page-text upload", masterEntered && Boundary.requests == 0 && masterResult.isEmpty))
        checks.append(("master transition synchronously persists and invalidates each edge", offPersisted && BrowserAI.enabled && disabledRevision == beforeMaster + 1 && afterMaster == disabledRevision + 1))
        checks.append(("master switch cancels the suspended request before refresh resumes", Boundary.cancelledCredentials == 1))
        // New work after re-enabling must remain admissible. A no-op UI write must
        // neither invalidate it nor advance the generation.
        let freshRefresh = Gate(); Boundary.gate = freshRefresh
        let freshSummary = Task { @MainActor in
            var values: [String] = []
            for await value in BrowserAI.summarizeStream("New page text after re-enabling AI", sentences: 2) { values.append(value) }
            return values
        }
        let freshEntered = await waitForGate(freshRefresh)
        let freshRevision = BrowserAI.revision
        masterEnabled.wrappedValue = true
        let noOpRevision = BrowserAI.revision
        freshRefresh.release()
        let freshResult = await freshSummary.value
        checks.append(("re-enabled AI admits only fresh work and ignores same-value writes", freshEntered && freshRevision == noOpRevision && Boundary.requests == 1 && freshResult.count == 1))
        _ = setup(.tabTitles, cloud: true)
        let privateResult = await BrowserAI.shortTitle(for: "private", url: url, isPrivate: true)
        checks.append(("private browser calls never reach cloud dispatcher", privateResult == nil && Boundary.requests == 0))
        let cloud = setup(.downloads, cloud: false)
        let local = Gate(); Boundary.gate = local
        let filename = Task { @MainActor in await BrowserAI.filename(for: "opaque.txt", pageTitle: "Page", sourceURL: url) }
        let localEntered = await waitForGate(local)
        state = BrowserAI.state; state.route(.downloads, to: cloud.id); BrowserAI.save(state)
        local.release()
        let staleFilename = await filename.value
        checks.append(("route changes discard old Apple filenames", localEntered && staleFilename == nil))
        _ = setup(.tabGroups, cloud: false)
        let grouping = Gate(); Boundary.gate = grouping
        let groups = Task { @MainActor in await BrowserAI.group([(id: "1", title: "One", host: "fixture"), (id: "2", title: "Two", host: "fixture")]) }
        let groupingEntered = await waitForGate(grouping)
        BrowserAI.enabledBinding.wrappedValue = false
        BrowserAI.enabledBinding.wrappedValue = true
        grouping.release()
        let staleGroups = await groups.value
        checks.append(("master off/on discards old Apple groups", groupingEntered && BrowserAI.enabled && staleGroups == nil))
        func asked(isPrivate: Bool) async -> [String] {
            var values: [String] = []
            for await value in BrowserAI.askStream(page: "Page text", question: "What?", history: [], isPrivate: isPrivate) { values.append(value) }
            return values
        }
        _ = setup(.askOnPage, cloud: true)
        let privateAsk = await asked(isPrivate: true)
        checks.append(("ask on page never sends a private page to a cloud connection", privateAsk.isEmpty && Boundary.requests == 0))
        let cloudAsk = await asked(isPrivate: false)
        checks.append(("ask on page uses its own cloud route and yields one answer", cloudAsk == ["Returned title"] && Boundary.requests == 1))
        Boundary.failure = .signInRequired
        for await _ in BrowserAI.askStream(page: "Page text", question: "What?", history: [], failed: { Boundary.reasons.append($0) }) {}
        Boundary.failure = nil
        checks.append(("a failed question says what the provider said", Boundary.reasons == ["Sign in to this ChatGPT account again."]))
        _ = setup(.summaries, cloud: true)
        let localAsk = await asked(isPrivate: true)
        checks.append(("ask on page stays on device unless routed, even when summaries are cloud", localAsk == ["Local", "Local answer"] && Boundary.requests == 0))
        UserDefaults.vane.set(false, forKey: "askOnPage")
        let switchedOffAsk = await asked(isPrivate: false)
        UserDefaults.vane.removeObject(forKey: "askOnPage")
        checks.append(("ask on page stays off with its own switch off", switchedOffAsk.isEmpty && Boundary.requests == 0))
        UserDefaults.vane.set(false, forKey: "appleAI")
        let offAsk = await asked(isPrivate: false)
        checks.append(("ask on page stays off with the master switch off", offAsk.isEmpty && Boundary.requests == 0))
        for (name, passed) in checks { print("\(passed ? "ok" : "FAIL") \(name)") }
        exit(checks.allSatisfy(\.1) ? 0 : 1)
    }
}
