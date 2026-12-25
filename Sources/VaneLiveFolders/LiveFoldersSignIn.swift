import AppKit
import SwiftUI
import vane

// Moved out of Sources/Vane/LiveFolders.swift: the GitHub sign-in web flow and the network
// calls. `vane` reaches these through `LiveFoldersHooks`; see InstallLiveFolders.swift.

extension LiveFolders {
    /// Test a pasted token by asking GitHub who it belongs to. The login is the greeting in
    /// the sheet, and a token that cannot answer this is one no folder would ever fill.
    static func identify(token: String) async -> Result<String, GitHub.Trouble> {
        guard let url = URL(string: GitHub.api + "/user") else { return .failure(.offline) }
        let answer = await ask(url, token: token) { GitHub.login($0).map { [$0] } }
        return answer.flatMap { $0.first.map { .success($0) } ?? .failure(.unauthorised) }
    }

    // MARK: The web flow

    /// Open GitHub's consent page in a tab of this window. Nothing is stored yet; the tab is
    /// closed and the token saved when `finish` reads the redirect out of it.
    func connect(in store: TabStore, thenCreate: LiveKind?) {
        if case .show(let id) = LiveFolders.consent(pending: authTab,
                                                    open: TabStore.all.flatMap { $0.tabs.map(\.id) }) {
            if let owner = TabStore.all.first(where: { $0.tabs.contains { $0.id == id } }) {
                owner.current = id
                // Still signing in there: leave it. Anywhere else, the tab has wandered off
                // and showing it would answer the click with some other page.
                let page = owner.tabs.first { $0.id == id }?.currentURL
                if page?.host != "github.com" || !["/login", "/sessions"].contains(where: { page?.path.hasPrefix($0) == true }),
                   let url = restartedConsent(thenCreate) { owner.tabs.first { $0.id == id }?.go(url) }
                // Selecting it is not enough when the consent page is up in another window:
                // raise that window too, or the user is told nothing happened.
                owner.window?.makeKeyAndOrderFront(nil)
            }
            return
        }
        let state = GitHubOAuth.newState(), verifier = GitHubOAuth.newVerifier()
        guard let url = GitHubOAuth.authorize(state: state, verifier: verifier) else { return }
        // `newBlankTab` rather than `newTab`, for the tab itself: the redirect is only
        // honoured when it arrives in this one, so the flow has to know which it is.
        let tab = store.newBlankTab()
        tab.go(url)
        pending = (state: state, verifier: verifier, thenCreate: thenCreate, tab: tab.id)
    }

    /// A fresh consent page for the sign-in that is already in flight.
    private func restartedConsent(_ thenCreate: LiveKind?) -> URL? {
        guard let tab = pending?.tab else { return nil }
        let state = GitHubOAuth.newState(), verifier = GitHubOAuth.newVerifier()
        guard let url = GitHubOAuth.authorize(state: state, verifier: verifier) else { return nil }
        pending = (state: state, verifier: verifier, thenCreate: thenCreate, tab: tab)
        return url
    }

    /// The redirect, caught in `decidePolicyFor` before WebKit or macOS could see it. `tab`
    /// is the tab it arrived in — the one the consent page is on, which goes as soon as the
    /// answer is read, so the sign-in leaves nothing behind either way.
    ///
    /// Called for every `vane:` navigation in every tab, and answers only the one it is
    /// waiting for: the main frame of the tab `connect` opened. See `accepts` — an ad frame
    /// three tabs away redirecting to `vane://oauth/github?error=x` does nothing at all.
    func finish(redirect url: URL, in tab: Tab, isMainFrame: Bool) {
        guard LiveFolders.accepts(tabID: tab.id, pending: authTab,
                                  isMainFrame: isMainFrame) else { return }
        let answer = GitHubOAuth.read(url, expecting: pending?.state)
        guard answer != .notOurs else { return }
        let store = TabStore.all.first { $0.tabs.contains { $0 === tab } }
        let thenCreate = pending?.thenCreate
        let verifier = pending?.verifier
        pending = nil
        store?.close(tab.id)
        switch answer {
        case .code(let code):
            if let verifier { Task { await exchange(code, verifier: verifier, in: store, thenCreate: thenCreate) } }
        case .denied:
            say("Vane was not allowed to connect to GitHub.")
        // One toast, and deliberately the same shape as the denial: from here a state that
        // does not match and a sign-in nobody started are the same event.
        case .mismatched:
            say("That GitHub sign-in did not come back the way it left. Nothing was connected.")
        case .notOurs:
            break
        }
    }

    /// Code → token → login → keychain, and then the folder the click asked for.
    private func exchange(_ code: String, verifier: String, in store: TabStore?, thenCreate: LiveKind?) async {
        guard let secret = OAuthSecret.gitHub,
              let request = GitHubOAuth.exchange(code: code, secret: secret, verifier: verifier) else { return }
        let session = URLSession(configuration: .ephemeral, delegate: GitHub.Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // GitHub answers 200 with `{"error": …}` for a code that has been used or has
        // expired, so the body is what says whether this worked, not the status.
        guard let data = try? await session.data(for: request).0,
              let grant = GitHubOAuth.grant(data) else {
            say("GitHub would not finish the sign-in. Try New Live Folder again.")
            return
        }
        guard case .success(let who) = await LiveFolders.identify(token: grant.accessToken) else {
            say("GitHub signed Vane in, but would not say who to. Nothing was stored.")
            return
        }
        guard await saveAsync(login: who, token: grant.stored) else {
            say("The keychain would not store the GitHub token.")
            return
        }
        if let thenCreate, let store {
            store.newGitHubFolder(thenCreate)
        } else {
            say("Connected to GitHub as \(who).")
        }
    }

    // MARK: Fetching

    /// One request, one answer: the body decoded by `shape`, or why not. Ephemeral, like
    /// every other request Vane makes on the user's behalf that is not a page load — the
    /// token is the credential, and a cookie jar shared with github.com is not wanted.
    static func ask<T>(_ url: URL, token: String, body: Data? = nil,
                       shape: @Sendable (Data) -> [T]?) async -> Result<[T], GitHub.Trouble> {
        await send(url, token: token, body: body, shape: shape).answer
    }

    /// The search's pull requests, each wearing its check rollup. A failed lookup keeps
    /// the pull requests and loses only the dots: checks never fail a refresh.
    static func withChecks(_ prs: [GitHub.PR], token: String) async -> [GitHub.PR] {
        guard let body = GitHub.checksQuery(prs), let url = URL(string: GitHub.api + "/graphql"),
              case .success(let found) = await ask(url, token: token, body: body,
                                                   shape: { GitHub.checks($0, for: prs).map { [$0] } }),
              let rollups = found.first else { return prs }
        return prs.map { var pr = $0; pr.checks = rollups[pr.url]; return pr }
    }

    /// `ask`, plus the next page the reply links to.
    private static func send<T>(_ url: URL, token: String, body: Data? = nil,
                                shape: @Sendable (Data) -> [T]?) async -> (answer: Result<[T], GitHub.Trouble>, next: URL?) {
        // Until the time GitHub named, asking again only spends the next allowance.
        if rateLimited(token, at: .now) { return (.failure(.rateLimited), nil) }
        let session = URLSession(configuration: .ephemeral, delegate: GitHub.Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            var request = GitHub.request(url, token: token)
            if let body { request.httpMethod = "POST"; request.httpBody = body }
            let (data, reply) = try await session.data(for: request)
            let http = reply as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
            if status == 401 {
                // Metadata only: never log the Authorization header, token, URL or body.
                let requestID = http?.value(forHTTPHeaderField: "X-GitHub-Request-Id") ?? "unavailable"
                NSLog("[vane] GitHub authentication response: status %d; request ID %@",
                      status, String(requestID.prefix(100)))
            }
            let remaining = http?.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
            if let trouble = GitHub.trouble(status: status, remaining: remaining,
                                           retryAfter: retryAfter, message: message) {
                // GraphQL (the one request with a body) has its own allowance; running it
                // out must not hold up the search.
                if trouble == .rateLimited, body == nil {
                    let resume = GitHub.rateLimitResume(retryAfter: retryAfter,
                        reset: http?.value(forHTTPHeaderField: "X-RateLimit-Reset"),
                        remaining: remaining, now: .now)
                    rateLimitedUntil[token] = max(rateLimitedUntil[token] ?? resume, resume)
                }
                return (.failure(trouble), nil)
            }
            guard let out = shape(data) else { return (.failure(.refused(status)), nil) }
            return (.success(out), GitHub.nextPage(http?.value(forHTTPHeaderField: "Link")))
        } catch {
            return (.failure(.offline), nil)
        }
    }

    static func rateLimited(_ token: String, at now: Date) -> Bool { rateLimitedUntil[token].map { $0 > now } ?? false }

    static func fetch(_ source: LiveSource, token: String) async -> Result<[GitHub.PR], GitHub.Trouble> {
        let issues = source.isIssues
        guard let q = source.query, var url = GitHub.search(q, issues: issues) else { return .failure(.offline) }
        var prs: [GitHub.PR] = [], seen = Set<String>()
        for page in 1...GitHub.maximumPages {
            var reply = await send(url, token: token, shape: {
                GitHub.incomplete($0) ? nil : GitHub.decode($0, issues: issues)
            })
            // Cut short, or no search reply at all: ask once more. Rows missing from half an
            // answer would read as gone.
            if case .failure(.refused(200)) = reply.answer {
                reply = await send(url, token: token, shape: { GitHub.decode($0, issues: issues) })
            }
            // Any page failing fails the answer, rate limit included: half a folder would
            // read as the other half merged.
            guard case .success(let found) = reply.answer else { return reply.answer }
            // Results can shift between pages; a pull request is one row however often it comes.
            prs += found.filter { seen.insert($0.url).inserted }
            guard page < GitHub.maximumPages, let next = reply.next else { break }
            url = next
        }
        return .success(prs)
    }
}

extension GitHubTokenRenewal {
    static func request(_ request: URLRequest) async -> Result<GitHubCredential, GitHub.Trouble> {
        let session = URLSession(configuration: .ephemeral, delegate: GitHub.Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.offline) }
            let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
            if let error {
                // GitHub reports OAuth errors with HTTP 200. Only a revoked/expired refresh
                // token requires reconnecting; server and configuration errors retain it.
                return .failure(["bad_refresh_token", "expired_refresh_token", "invalid_grant"].contains(error)
                                ? .unauthorised : .offline)
            }
            guard (200..<300).contains(http.statusCode) else {
                return .failure(GitHub.trouble(status: http.statusCode,
                                               remaining: http.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
                                               retryAfter: http.value(forHTTPHeaderField: "Retry-After")) ?? .offline)
            }
            guard let grant = GitHubOAuth.refreshedGrant(data) else { return .failure(.offline) }
            return .success(grant)
        } catch { return .failure(.offline) }
    }
}
