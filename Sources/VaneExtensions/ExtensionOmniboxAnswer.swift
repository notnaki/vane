import AppKit
import WebKit
import vane

extension ExtensionOmniboxAPI {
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

extension ExtensionOmnibox {
    /// The worker's calls: its default suggestion, its suggestions for the bar's text, and
    /// the long-held `next` that hands it the bar's events.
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
                    // Left running, the timer of a call an event answered would cut the next
                    // call short, and every one after it: one more call each 25 s per event.
                    queues[id]?.timeout?.cancel()
                    queues[id]?.timeout = Task { @MainActor [weak self] in
                        guard (try? await Task.sleep(for: .seconds(25))) != nil else { return }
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
}
