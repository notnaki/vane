import CryptoKit
import Foundation
import WebKit
import vane

// `ExtensionFilterBridge`'s background work: watching uBlock's filters, reading its snapshot
// and compiling it. `vane` keeps the bridge's state and reaches these through
// `ExtensionContentHooks`; they run when an extension loads or its filters change.
extension ExtensionFilterBridge {
    /// Long-polls the background page: the watch script resolves after uBlock's filter
    /// storage changes and settles (or after a few minutes), and a change refreshes.
    func watchFilters() {
        watchTask?.cancel()
        guard let web = background else { return }
        watchTask = Task { [weak self] in
            var since = -1, delay: Duration = .seconds(5), missed = false
            while !Task.isCancelled {
                do {
                    let next = try await Self.waitForChange(web, since: since) { [weak self] in
                        guard self?.invalidated == false else { throw CancellationError() }
                    }
                    guard let self, !Task.isCancelled else { return }
                    // A failed wait may have swallowed a notice: one refresh is cheap when the
                    // digest comes back unchanged.
                    if missed || (since >= 0 && next != since) { schedule() }
                    since = next; delay = .seconds(5); missed = false
                } catch {
                    guard !Task.isCancelled, self?.invalidated == false else { return }
                    // No notices yet (uBlock still starting, or the API differs): the safety
                    // poll covers it while this backs off and tries again.
                    if since >= 0 { missed = true }
                    since = -1
                    try? await Task.sleep(for: delay)
                    delay = min(delay * 2, .seconds(600))
                }
            }
        }
    }

    private static func waitForChange(_ web: WKWebView, since: Int, check: @escaping @MainActor () throws -> Void) async throws -> Int {
        var reply: Int?
        // The arming call returns at once; a short deadline covers a completion WebKit drops when
        // the background page navigates. The monitor only has to enforce the deadline.
        let timeout: Duration = since < 0 ? .seconds(15) : .seconds(600)
        try await ExtensionBackgroundStartup.wait(timeout: timeout, pollInterval: timeout, start: { completion in
            web.callAsyncJavaScript(ExtensionFilterSnapshot.watchScript, arguments: ["since": since], in: nil, in: .page) { result in
                switch result {
                case .success(let value): reply = (value as? NSNumber)?.intValue; completion(nil)
                case .failure(let error): completion(error)
                }
            }
        }, check: check)
        guard let reply, reply >= 0 else { throw ExtensionFilterRules.Failure("The extension returned an invalid change notice.") }
        return reply
    }

    private func readSnapshot(lastDigest: String? = nil) async throws -> ExtensionFilterSnapshot.Value {
        guard let background else { throw ExtensionFilterRules.Failure("This WebKit version did not expose the MV2 background page.") }
        var reply: String?
        try await ExtensionBackgroundStartup.wait(timeout: .seconds(15), start: { completion in
            background.callAsyncJavaScript(ExtensionFilterSnapshot.script, arguments: ["lastDigest": lastDigest ?? digest], in: nil, in: .page) { result in
                switch result {
                case .success(let value): reply = value as? String; completion(nil)
                case .failure(let error):
                    let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    if let message { completion(ExtensionFilterRules.Failure(message)) }
                    else { completion(error) }
                }
            }
        }, check: { [weak self] in
            guard self?.canApply == true, !Task.isCancelled else { throw CancellationError() }
        })
        guard let reply, reply.utf8.count <= 40 * 1024 * 1024 else { throw ExtensionFilterRules.Failure("The extension returned an oversized or unreadable filter snapshot.") }
        return try await Task.detached(priority: .utility) {
            try JSONDecoder().decode(ExtensionFilterSnapshot.Value.self, from: Data(reply.utf8))
        }.value
    }

    /// Saved lists are reused only by the build that compiled them, so a Vane update with a
    /// changed ExtensionFilterRules recompiles instead of keeping the old output.
    private static let compilerVersion = ["CFBundleShortVersionString", "CFBundleVersion"]
        .map { Bundle.main.infoDictionary?[$0] as? String ?? "" }.joined(separator: "-")

    private func openRuleStore() throws -> WKContentRuleListStore {
        if let ruleStore { return ruleStore }
        let directory = Store.directory.appendingPathComponent("ExtensionFilterRules", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let opened = WKContentRuleListStore(url: directory) else {
            throw ExtensionFilterRules.Failure("The compiled filter store is unavailable.")
        }
        ruleStore = opened
        return opened
    }

    /// The saved policy's compiled lists, when the store still holds every one of them.
    private func restoreSaved(digest current: String, off: [String]) async throws -> Bool {
        guard let saved = UserDefaults.vane.dictionary(forKey: savedKey), saved["digest"] as? String == current,
              saved["off"] as? [String] ?? [] == off,
              saved["compiler"] as? String == Self.compilerVersion,
              let identifiers = saved["lists"] as? [String], !identifiers.isEmpty,
              let message = saved["status"] as? String else { return false }
        let ruleStore = try openRuleStore()
        var restored: [WKContentRuleList] = []
        for identifier in identifiers {
            guard identifier.hasPrefix(cachePrefix),
                  let list = try? await ruleStore.contentRuleList(forIdentifier: identifier) else { return false }
            restored.append(list)
        }
        guard offSites == off, canApply, !Task.isCancelled else { throw CancellationError() }
        lists = restored; digest = current
        Self.refreshControllers(profileID: profileID)
        setStatus(message)
        return true
    }

    func refreshFilters() async {
        guard canApply, let off = offSites else {
            clear(); setStatus("Static filter compatibility is paused until all website access is allowed."); return
        }
        // Made again, or taken from the store, without or with the site just changed.
        if off != madeFor { madeFor = off; digest = ""; failedDigest = "" }
        var created: [WKContentRuleList] = []
        // Set only around compilation, whose failures repeat for the same input. Other
        // failures (a timeout, uBlock reloading after wake) are retried shortly.
        var attempted: String?
        var transient = false
        defer { if transient { scheduleRetry() } else { retryDelay = 5 } }
        do {
            let savedDigest = digest.isEmpty && failedDigest.isEmpty
                ? UserDefaults.vane.dictionary(forKey: savedKey)?["digest"] as? String : nil
            var snapshot = try await readSnapshot(lastDigest: savedDigest ?? (digest.isEmpty ? failedDigest : digest))
            guard canApply, !Task.isCancelled else { throw CancellationError() }
            if snapshot.unchanged {
                if savedDigest == nil { return }
                if try await restoreSaved(digest: snapshot.digest, off: off) { return }
                snapshot = try await readSnapshot(lastDigest: "")
                guard canApply, !Task.isCancelled else { throw CancellationError() }
            }
            attempted = snapshot.digest
            let compilation = try await Task.detached(priority: .utility) {
                try ExtensionFilterRules.compile(texts: snapshot.texts, trustedSites: snapshot.trustedSites, offHosts: off)
            }.value
            attempted = nil
            guard canApply, !Task.isCancelled else { throw CancellationError() }
            let ruleStore = try openRuleStore()
            for chunk in compilation.chunks {
                guard canApply, !Task.isCancelled else { throw CancellationError() }
                let identifier = cachePrefix + SHA256.hash(data: Data(chunk.utf8)).map { String(format: "%02x", $0) }.joined()
                let cached = try? await ruleStore.contentRuleList(forIdentifier: identifier)
                let compiled: WKContentRuleList?
                if let cached { compiled = cached }
                else {
                    attempted = snapshot.digest
                    compiled = try await ruleStore.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: chunk)
                }
                guard let list = compiled else {
                    throw ExtensionFilterRules.Failure("WebKit could not compile the static filter rules.")
                }
                attempted = nil
                created.append(list)
            }
            // Compilation can take long enough for the popup power button, list
            // selection or user filters to change. Never publish that stale policy.
            let current = try await readSnapshot(lastDigest: snapshot.digest)
            guard current.unchanged else { throw ExtensionFilterRules.Failure("Filter settings changed during compilation; checking them again.") }
            guard offSites == off, canApply, !Task.isCancelled else { throw CancellationError() }
            lists = created; created = []; digest = snapshot.digest; failedDigest = ""
            Self.refreshControllers(profileID: profileID)
            let reasons = compilation.report.reasonCounts.keys.sorted().map { "\($0): \(compilation.report.reasonCounts[$0]!)" }.joined(separator: "; ")
            setStatus("Static filters active · " + compilation.report.summary + (reasons.isEmpty ? "" : ". " + reasons)
                + ". Settings refresh after compilation; reload changed pages. Document blocking, cosmetics, dynamic request decisions, redirects and header changes remain with uBlock or unavailable.")
            UserDefaults.vane.set(["digest": digest, "off": off, "lists": lists.map(\.identifier), "status": status,
                                   "compiler": Self.compilerVersion], forKey: savedKey)
            let currentIDs = Set(lists.map(\.identifier))
            for stale in await ruleStore.availableIdentifiers() ?? [] where stale.hasPrefix(cachePrefix) && !currentIDs.contains(stale) {
                guard !invalidated, !Task.isCancelled else { break }
                try? await ruleStore.removeContentRuleList(forIdentifier: stale)
            }
        } catch {
            let used = Set(lists.map(\.identifier))
            if let ruleStore { for list in created where !used.contains(list.identifier) { try? await ruleStore.removeContentRuleList(forIdentifier: list.identifier) } }
            // Called off for a newer refresh, which replaces the lists still in use.
            guard !invalidated, !(Task.isCancelled && canApply) else { return }
            // Never keep an old policy after the user's selection or trust changed.
            clear()
            // Cancellation follows access or page changes, which reschedule. A compile
            // failure repeats until the filters change; anything else is retried.
            if !(error is CancellationError) {
                if let attempted { failedDigest = attempted } else { transient = true }
            }
            setStatus("Static filter compatibility is unavailable. " + error.localizedDescription)
        }
    }
}
