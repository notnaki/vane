import WebKit
import vane

/// `chrome.sessions` over ⌘⇧T's list (`ClosedTabs`): the profile's tabs closed in this run
/// of Vane, newest first. Vane does not reopen closed windows, so every session is a tab.
/// A tab's address and title show only to an extension with `tabs` or access to that site,
/// as in Chrome. Private tabs are never listed. `getDevices` answers no devices.
@MainActor enum ExtensionSessionsAPI {
    nonisolated static let script = #"""
        if (declared.has('sessions') && typeof api.sessions?.getRecentlyClosed !== 'function') {
          const on = feed('sessions.watch');
          Object.defineProperty(api, 'sessions', {configurable: true, value: {
            MAX_SESSION_RESULTS: 25,
            getRecentlyClosed(filter, callback) {
              [filter, callback] = optional(filter, callback);
              return answer(ask('sessions.closed', {maxResults: filter?.maxResults}), callback);
            },
            getDevices(filter, callback) { [filter, callback] = optional(filter, callback); return answer(Promise.resolve([]), callback); },
            restore(sessionId, callback) {
              [sessionId, callback] = optional(sessionId, callback);
              return answer(ask('sessions.restore', sessionId === undefined ? {} : {id: String(sessionId)}).then(async session => {
                // The reopened tab is the front window's current one: hand back WebKit's tab.
                const [tab] = await api.tabs.query({active: true, lastFocusedWindow: true}).catch(() => []);
                if (tab && (tab.url ?? tab.pendingUrl ?? session.tab.url) === session.tab.url) session.tab = {...tab, sessionId: session.tab.sessionId};
                return session;
              }), callback);
            },
            onChanged: on('onChanged')
          }});
        }
        """#

    nonisolated static func session(id: Int, url: URL, title: String, closed: Date, showsPage: Bool) -> [String: Any] {
        var tab: [String: Any] = ["sessionId": String(id), "index": 0, "windowId": -1, "groupId": -1, "highlighted": false, "active": false,
                                  "pinned": false, "audible": false, "discarded": false, "autoDiscardable": true, "frozen": false,
                                  "mutedInfo": ["muted": false], "incognito": false, "selected": false]
        if showsPage { tab["url"] = url.absoluteString; tab["title"] = title }
        return ["lastModified": Int(closed.timeIntervalSince1970), "tab": tab]
    }
}

@MainActor final class ExtensionSessions {
    let profileID: UUID
    private lazy var log = ExtensionEventLog { [weak self] in
        guard let self, let observer else { return }
        NotificationCenter.default.removeObserver(observer)
        self.observer = nil
    }
    private var known: [Int] = []
    private var observer: NSObjectProtocol?

    init(profileID: UUID) { self.profileID = profileID }

    private var entries: [ClosedTabs.Entry] { ClosedTabs.stack.filter { $0.profileID == profileID }.reversed() }

    private func session(_ entry: ClosedTabs.Entry, for context: WKWebExtensionContext) -> [String: Any] {
        let shows = ExtensionDownloadsAPI.declared(context.webExtension.manifest, "tabs")
            || [.grantedExplicitly, .grantedImplicitly].contains(context.permissionStatus(for: entry.url))
        return ExtensionSessionsAPI.session(id: entry.id, url: entry.url, title: entry.snapshot.title, closed: entry.closed, showsPage: shows)
    }

    func answer(_ operation: String, _ arguments: [String: Any], for context: WKWebExtensionContext,
                window: () -> TabStore) throws -> Any {
        switch operation {
        case "closed":
            let limit = (arguments["maxResults"] as? NSNumber)?.intValue ?? 25
            guard (0...25).contains(limit) else { throw ExtensionHost.Failure("maxResults must be between 0 and 25.") }
            return entries.prefix(limit).map { session($0, for: context) }
        case "restore":
            let wanted = arguments["id"] as? String
            guard let id = wanted.map({ Int($0) }) ?? entries.first?.id,
                  entries.contains(where: { $0.id == id }), let entry = ClosedTabs.take(id) else {
                throw ExtensionHost.Failure(wanted.map { "Invalid session id: \"\($0)\"." } ?? "There are no recently closed sessions.")
            }
            entry.reopen(in: window())
            return session(entry, for: context)
        default:
            throw ExtensionHost.Failure("Vane does not answer sessions.\(operation).")
        }
    }

    /// `onChanged` once the profile's list changes.
    func watch(_ arguments: [String: Any]) async -> Any {
        if observer == nil {
            known = entries.map(\.id)
            observer = NotificationCenter.default.addObserver(forName: ClosedTabs.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            }
        }
        return await log.answer(arguments)
    }

    private func changed() {
        guard entries.map(\.id) != known else { return }
        known = entries.map(\.id)
        log.append(["onChanged"])
    }
}
