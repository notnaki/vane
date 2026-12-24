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
    package nonisolated static func keyword(_ manifest: [String: Any]) -> String? {
        guard manifest["manifest_version"] as? Int == 3,
              let keyword = (manifest["omnibox"] as? [String: Any])?["keyword"] as? String,
              !keyword.isEmpty, !keyword.contains(where: \.isWhitespace) else { return nil }
        return keyword
    }

    /// A suggestion's description, its XML styling dropped.
    package nonisolated static func plain(_ description: String) -> String {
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
}

/// One profile's omnibox keywords, the bar's one session with an extension, and the events
/// each extension's worker is owed.
@MainActor package final class ExtensionOmnibox: ObservableObject {
    package struct Keyword: Identifiable, Equatable {
        let context: WKWebExtensionContext
        let keyword: String
        let name: String
        package var id: ObjectIdentifier { ObjectIdentifier(context) }
        @MainActor var icon: NSImage? { context.webExtension.icon(for: CGSize(width: 16, height: 16)) }
        package static func == (a: Keyword, b: Keyword) -> Bool { a.context === b.context && a.keyword == b.keyword }
    }

    package struct Suggestion: Equatable {
        let content: String
        let description: String
        let deletable: Bool
        package init(content: String, description: String, deletable: Bool) {
            self.content = content; self.description = description; self.deletable = deletable
        }
    }

    package struct Queue {
        package var events: [[String: Any]] = []
        /// Handed to `poller`'s last call; handed out again if another worker asks first.
        package var pending: [[String: Any]] = []
        package var poller = ""
        /// Resumed with `true` when a newer call takes over.
        package var waiter: CheckedContinuation<Bool, Never>?
        /// The one timer behind `waiter`: a new call replaces it.
        package var timeout: Task<Void, Never>?
        package init() {}
    }

    private let profileID: UUID
    package var queues: [ObjectIdentifier: Queue] = [:]
    package var defaults: [ObjectIdentifier: String] = [:]
    package var session: Keyword?
    package var request = 0
    /// The extension's answer to the bar's latest text.
    @Published package var suggestions: [Suggestion] = []
    /// Bumped when the default suggestion changes, so the bar redraws its first row.
    @Published package var revision = 0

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

    /// An unloaded extension's session and queue go with it.
    func forget(_ context: WKWebExtensionContext) {
        let id = ObjectIdentifier(context)
        queues.removeValue(forKey: id)?.waiter?.resume(returning: true)
        defaults[id] = nil
        if session?.id == id { session = nil; suggestions = [] }
    }
}
