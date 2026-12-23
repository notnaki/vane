import WebKit
import vane

/// Chrome's APIs over Vane's own browsing data, for system WebKit, which has none of them:
/// `bookmarks`, `history`, `topSites`, `sessions`, `browsingData`, `search` and `pageCapture`.
/// Each needs its permission in the manifest's `permissions`, as Chrome asks. Private
/// windows record no history and no closed tabs, so nothing of theirs reaches an extension.
/// `readingList` stays undefined: Vane's Reading Queue keeps articles captured from open
/// tabs, not addresses, so `addEntry` has nothing to save. Vendor resources remain unchanged.
@MainActor enum ExtensionBrowsingAPIs {
    nonisolated static let permissions: Set<String> = ["bookmarks", "history", "topSites", "sessions", "browsingData", "search", "pageCapture"]

    /// Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `define`,
    /// `event` and `declared`. Each namespace is added only when WebKit has none of its own.
    // Events: while a namespace has listeners, one call stays open and the host answers it
    // when its log grows (`ExtensionEventLog`). The context stays awake while it listens,
    // as for downloads. The first answer is the baseline.
    nonisolated static let script = #"""
        const feed = op => {
          const sets = {};
          let polling = false, baseline = Promise.resolve();
          const listening = () => Object.values(sets).some(set => set.size > 0);
          const poll = async () => {
            if (polling) return;
            polling = true;
            let cursor;
            while (listening()) {
              try {
                const asking = ask(op, cursor === undefined ? {} : {after: cursor});
                if (cursor === undefined) baseline = asking.catch(() => {});
                const reply = await asking;
                if (cursor !== undefined) for (const [type, ...args] of reply.events)
                  for (const listener of [...(sets[type] ?? [])]) try { listener(...args); } catch (error) { console.error(error); }
                cursor = reply.cursor;
              } catch (error) {
                console.error(error);
                await new Promise(resolve => setTimeout(resolve, 2000));
              }
            }
            polling = false;
          };
          // Calls wait for the baseline: WebKit may deliver a later call first, and a change
          // the baseline already counts never reaches the listener added before it.
          const on = type => Object.freeze({
            addListener(listener) {
              if (typeof listener !== 'function') throw new TypeError('Listener must be a function');
              (sets[type] ??= new Set()).add(listener);
              poll();
            },
            removeListener(listener) { sets[type]?.delete(listener); },
            hasListener: listener => sets[type]?.has(listener) === true,
            hasListeners: () => (sets[type]?.size ?? 0) > 0
          });
          on.settled = () => baseline;
          return on;
        };
        // An optional leading argument: `(callback)` means `(undefined, callback)`.
        const optional = (value, callback) => typeof value === 'function' ? [undefined, value] : [value, callback];
        const done = promise => promise.then(() => {});
        \#(ExtensionBookmarksAPI.script)
        \#(ExtensionHistoryAPI.script)
        \#(ExtensionSessionsAPI.script)
        \#(ExtensionBrowsingDataAPI.script)
        \#(ExtensionPageCaptureAPI.script)
        if (declared.has('search') && typeof api.search?.query !== 'function') define(api, 'search', {
          Disposition: Object.freeze({CURRENT_TAB: 'CURRENT_TAB', NEW_TAB: 'NEW_TAB', NEW_WINDOW: 'NEW_WINDOW'}),
          query(info, callback) {
            return answer((async () => {
              // Capture the destination before the asynchronous host round trip.
              const {text, disposition, tabId} = info ?? {};
              if (typeof text !== 'string' || !text.trim()) throw new Error('Empty text parameter.');
              if (disposition !== undefined && tabId !== undefined) throw new Error("Cannot set both 'disposition' and 'tabId'.");
              if (disposition !== undefined && !['CURRENT_TAB', 'NEW_TAB', 'NEW_WINDOW'].includes(disposition))
                throw new Error('Invalid search disposition.');
              if (tabId !== undefined && (!Number.isSafeInteger(tabId) || tabId < 0))
                throw new Error('Invalid search tab ID.');
              let target = tabId;
              if (target === undefined && (disposition === undefined || disposition === 'CURRENT_TAB')) {
                const [active] = await api.tabs.query({currentWindow: true, active: true});
                if (!Number.isInteger(active?.id)) throw new Error('No active tab to search.');
                target = active.id;
              }
              const url = await ask('search.url', {text});
              if (disposition === 'NEW_TAB') await api.tabs.create({url});
              else if (disposition === 'NEW_WINDOW') await api.windows.create({url});
              else await api.tabs.update(target, {url});
            })(), callback);
          }
        });
        """#
}

/// The events one namespace owes its listeners, numbered so each context asks for those
/// after the last it heard. A call with nothing new waits for the next, up to 25 s.
@MainActor final class ExtensionEventLog {
    private var next = 0
    private var items: [(sequence: Int, event: [Any])] = []
    private var waiters: [UUID: (waiter: CheckedContinuation<Void, Never>, timer: Task<Void, Never>)] = [:]
    /// Its owner stops noting events once no call has asked for a minute: a listening
    /// extension always has one waiting or about to ask again.
    private let quiet: () -> Void
    private var asked = 0

    init(quiet: @escaping () -> Void = {}) { self.quiet = quiet }

    func append(_ event: [Any]) {
        items.append((next, event))
        next += 1
        if items.count > 4096 { items.removeFirst(items.count - 4096) }
        let woken = waiters.values
        waiters = [:]
        for waiter in woken { waiter.timer.cancel(); waiter.waiter.resume() }
    }

    /// `{cursor, events}`: the events from `after` on; without `after`, only the cursor.
    func answer(_ arguments: [String: Any]) async -> [String: Any] {
        let after = (arguments["after"] as? NSNumber)?.intValue
        if let after, after >= next {
            // Sixteen calls are held open per namespace; another waits a while, then answers empty.
            if waiters.count >= 16 { try? await Task.sleep(for: .seconds(5)) } else {
                let id = UUID()
                await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                    let timer = Task { [weak self] in
                        guard (try? await Task.sleep(for: .seconds(25))) != nil else { return }
                        self?.waiters.removeValue(forKey: id)?.waiter.resume()
                    }
                    waiters[id] = (waiter, timer)
                }
            }
        }
        asked += 1
        let mark = asked
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, asked == mark, waiters.isEmpty else { return }
            quiet()
        }
        return ["cursor": next, "events": items.filter { $0.sequence >= after ?? .max }.map(\.event)]
    }
}

/// The host's side, for one profile. `tab`: the tab WebKit resolved for the call, if any.
@MainActor final class ExtensionBrowsing {
    let profileID: UUID
    private lazy var bookmarks = ExtensionBookmarks(store: Store.store(for: profileID), profileID: profileID)
    private lazy var history = ExtensionHistory(store: Store.store(for: profileID))
    private lazy var sessions = ExtensionSessions(profileID: profileID)

    init(profileID: UUID) { self.profileID = profileID }

    nonisolated static func handles(_ operation: String) -> Bool {
        permissions.contains(String(operation.prefix { $0 != "." }))
    }
    private nonisolated static var permissions: Set<String> { ExtensionBrowsingAPIs.permissions }

    func answer(_ operation: String, _ arguments: [String: Any], tab: ExtTab?, for context: WKWebExtensionContext,
                window: () -> TabStore) async throws -> Any {
        let namespace = String(operation.prefix { $0 != "." }), name = String(operation.dropFirst(namespace.count + 1))
        guard ExtensionDownloadsAPI.declared(context.webExtension.manifest, namespace) else {
            throw ExtensionHost.Failure("This extension has not requested the \(namespace) permission.")
        }
        switch namespace {
        case "bookmarks": return name == "watch" ? await bookmarks.watch(arguments) : try await bookmarks.answer(name, arguments)
        case "history": return name == "watch" ? await history.watch(arguments) : try await history.answer(name, arguments)
        case "topSites": return await Store.store(for: profileID).mostVisited(limit: 20).map { ["url": $0.url, "title": $0.title] }
        case "sessions":
            return name == "watch" ? await sessions.watch(arguments) : try sessions.answer(name, arguments, for: context, window: window)
        case "browsingData": return try await ExtensionBrowsingDataAPI.answer(name, arguments, profileID: profileID)
        case "search":
            guard let url = Search.search(arguments["text"] as? String ?? "") else { throw ExtensionHost.Failure("Empty text parameter.") }
            return url.absoluteString
        default: return try await ExtensionPageCaptureAPI.save(tab, for: context)
        }
    }
}

extension Date {
    /// Chrome's time: milliseconds since 1970.
    var chromeTime: Double { (timeIntervalSince1970 * 1000).rounded() }
    init(chromeTime: Double) { self.init(timeIntervalSince1970: chromeTime / 1000) }
}
