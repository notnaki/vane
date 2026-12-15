import AppKit
import WebKit

/// `chrome.omnibox` for system WebKit, which has none: an extension's `omnibox.keyword`
/// in Vane's command bar. Typing the keyword and a space turns the bar to the extension, as a
/// site search's bang does; what follows is the extension's input, its suggestions are the
/// rows, Return hands the text to it, and Escape (or Backspace in an empty field) leaves.
/// Events reach the worker by a call it holds open while it listens, as `downloads`' do;
/// one that comes while no call waits loads the worker, whose listeners then ask again.
// ponytail: a listening worker stays awake, as for downloads. Description styling
// (`<match>`, `<dim>`, `<url>`) is dropped to plain text.
@MainActor package enum ExtensionOmniboxAPI {
    /// The keyword a manifest asks for, if any.
    nonisolated static func keyword(_ manifest: [String: Any]) -> String? {
        guard manifest["manifest_version"] as? Int == 3,
              let keyword = (manifest["omnibox"] as? [String: Any])?["keyword"] as? String,
              !keyword.isEmpty, !keyword.contains(where: \.isWhitespace) else { return nil }
        return keyword
    }

    /// A suggestion's description, its XML styling dropped.
    nonisolated static func plain(_ description: String) -> String {
        description.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// `keyword rest`, case aside, with the rest after the space; nil while it is not that yet.
    nonisolated static func split(_ query: String, keyword: String) -> String? {
        guard query.count > keyword.count, query.lowercased().hasPrefix(keyword.lowercased() + " ") else { return nil }
        return String(query.dropFirst(keyword.count + 1))
    }

    /// Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `define` and `manifest`.
    package nonisolated static let script = #"""
        if (typeof manifest.omnibox?.keyword === 'string') {
          const call = (op, args = {}) => ask('omnibox.' + op, args);
          const listeners = {inputStarted: new Set(), inputChanged: new Set(), inputEntered: new Set(), inputCancelled: new Set(), deleteSuggestion: new Set()};
          const worker = typeof ServiceWorkerGlobalScope === 'function' && globalThis instanceof ServiceWorkerGlobalScope;
          const me = String(Math.random()).slice(2);
          const plain = value => JSON.parse(JSON.stringify(value ?? []));
          const dispatch = ({type, text = '', id, disposition}) => {
            for (const listener of [...(listeners[type] ?? [])]) try {
              if (type === 'inputChanged') listener(text, suggestions => { call('suggest', {id, suggestions: plain(suggestions)}).catch(error => console.error(error)); });
              else if (type === 'inputEntered') listener(text, disposition);
              else if (type === 'deleteSuggestion') listener(text);
              else listener();
            } catch (error) { console.error(error); }
          };
          let polling = false;
          const poll = async () => {
            if (polling || !worker) return;
            polling = true;
            while (Object.values(listeners).some(set => set.size > 0)) {
              try {
                const {events = []} = await call('next', {worker: me});
                events.forEach(dispatch);
              } catch (error) {
                console.error(error);
                await new Promise(resolve => setTimeout(resolve, 2000));
              }
            }
            polling = false;
          };
          const channel = set => Object.freeze({
            addListener(listener) { if (typeof listener !== 'function') throw new TypeError('Listener must be a function'); set.add(listener); poll(); },
            removeListener(listener) { set.delete(listener); },
            hasListener: listener => set.has(listener),
            hasListeners: () => set.size > 0
          });
          define(api, 'omnibox', {
            setDefaultSuggestion(suggestion, callback) {
              return answer(call('setDefault', {description: String(suggestion?.description ?? '')}).then(() => {}), callback);
            },
            ...Object.fromEntries(Object.entries(listeners).map(([type, set]) => ['on' + type[0].toUpperCase() + type.slice(1), channel(set)]))
          });
        }
        """#
}

/// One profile's omnibox keywords, the bar's one session with an extension, and the events
/// each extension's worker is owed.
@MainActor package final class ExtensionOmnibox: ObservableObject {
    struct Keyword: Identifiable, Equatable {
        let context: WKWebExtensionContext
        let keyword: String
        let name: String
        var id: ObjectIdentifier { ObjectIdentifier(context) }
        @MainActor var icon: NSImage? { context.webExtension.icon(for: CGSize(width: 16, height: 16)) }
        static func == (a: Keyword, b: Keyword) -> Bool { a.context === b.context && a.keyword == b.keyword }
    }

    package struct Suggestion: Equatable {
        let content: String
        let description: String
        let deletable: Bool
    }

    private struct Queue {
        var events: [[String: Any]] = []
        /// Handed to `poller`'s last call; handed out again if another worker asks first.
        var pending: [[String: Any]] = []
        var poller = ""
        /// Resumed with `true` when a newer call takes over.
        var waiter: CheckedContinuation<Bool, Never>?
    }

    private let profileID: UUID
    private var queues: [ObjectIdentifier: Queue] = [:]
    private var defaults: [ObjectIdentifier: String] = [:]
    private var session: Keyword?
    private var request = 0
    /// The extension's answer to the bar's latest text.
    @Published private(set) var suggestions: [Suggestion] = []
    /// Bumped when the default suggestion changes, so the bar redraws its first row.
    @Published private(set) var revision = 0

    init(profileID: UUID) { self.profileID = profileID }

    /// The keyword `query` starts with, and the extension's input after it.
    func match(_ query: String, isPrivate: Bool) -> (keyword: Keyword, text: String)? {
        for (_, context) in ExtensionHost.host(for: profileID).loaded where !isPrivate || context.hasAccessToPrivateData {
            guard let keyword = ExtensionOmniboxAPI.keyword(context.webExtension.manifest),
                  let text = ExtensionOmniboxAPI.split(query, keyword: keyword) else { continue }
            return (Keyword(context: context, keyword: keyword, name: context.webExtension.displayName ?? keyword), text)
        }
        return nil
    }

    /// The first row's words: the extension's default suggestion for `text`, if it set one.
    func defaultDescription(_ keyword: Keyword, text: String) -> String? {
        defaults[keyword.id].map { ExtensionOmniboxAPI.plain($0.replacingOccurrences(of: "%s", with: text)) }
    }

    func start(_ keyword: Keyword) {
        cancel()
        session = keyword
        suggestions = []
        send(["type": "inputStarted"], to: keyword.context)
    }

    func change(_ text: String) {
        guard let session else { return }
        request += 1
        send(["type": "inputChanged", "text": text, "id": request], to: session.context)
    }

    /// Return: Chrome's `currentTab` or, for a bar that opens a new tab, `newForegroundTab`.
    func enter(_ text: String, newTab: Bool) {
        guard let session else { return }
        self.session = nil
        suggestions = []
        send(["type": "inputEntered", "text": text, "disposition": newTab ? "newForegroundTab" : "currentTab"], to: session.context)
    }

    func cancel() {
        guard let session else { return }
        self.session = nil
        suggestions = []
        send(["type": "inputCancelled"], to: session.context)
    }

    func delete(_ suggestion: Suggestion) {
        guard let session, suggestion.deletable else { return }
        suggestions.removeAll { $0 == suggestion }
        send(["type": "deleteSuggestion", "text": suggestion.description], to: session.context)
    }

    private func send(_ event: [String: Any], to context: WKWebExtensionContext) {
        let id = ObjectIdentifier(context)
        queues[id, default: Queue()].events.append(event)
        queues[id]?.waiter?.resume(returning: false)
        queues[id]?.waiter = nil
        // The waiting call may be a worker WebKit has since unloaded: this loads a fresh one,
        // whose first call gets the event again, and does nothing to a running one.
        context.loadBackgroundContent { _ in }
    }

    package func answer(_ operation: String, _ arguments: [String: Any], for context: WKWebExtensionContext) async throws -> Any {
        guard ExtensionOmniboxAPI.keyword(context.webExtension.manifest) != nil else {
            throw ExtensionHost.Failure("This extension has no omnibox keyword.")
        }
        let id = ObjectIdentifier(context)
        switch operation {
        case "setDefault":
            defaults[id] = arguments["description"] as? String ?? ""
            revision += 1
        case "suggest":
            guard session?.id == id, (arguments["id"] as? NSNumber)?.intValue == request else { return NSNull() }
            suggestions = (arguments["suggestions"] as? [[String: Any]] ?? []).compactMap { item in
                guard let content = item["content"] as? String, let description = item["description"] as? String else { return nil }
                return Suggestion(content: content, description: ExtensionOmniboxAPI.plain(description), deletable: item["deletable"] as? Bool == true)
            }
        case "next":
            let worker = arguments["worker"] as? String ?? ""
            // One caller: a newer one (a restarted worker) releases the older, which stops.
            var queue = queues[id] ?? Queue()
            queue.waiter?.resume(returning: true)
            queue.waiter = nil
            if queue.poller != worker { queue.events = queue.pending + queue.events }
            queue.pending = []
            queues[id] = queue
            if queue.events.isEmpty {
                let superseded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    queues[id]?.waiter = continuation
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(25))
                        self?.queues[id]?.waiter?.resume(returning: false)
                        self?.queues[id]?.waiter = nil
                    }
                }
                if superseded { return ["events": []] }
            }
            let events = queues[id]?.events ?? []
            queues[id]?.events = []
            queues[id]?.pending = events
            queues[id]?.poller = worker
            return ["events": events]
        default:
            throw ExtensionHost.Failure("Vane does not answer omnibox.\(operation).")
        }
        return NSNull()
    }

    /// An unloaded extension's session and queue go with it.
    func forget(_ context: WKWebExtensionContext) {
        let id = ObjectIdentifier(context)
        queues.removeValue(forKey: id)?.waiter?.resume(returning: true)
        defaults[id] = nil
        if session?.id == id { session = nil; suggestions = [] }
    }
}
