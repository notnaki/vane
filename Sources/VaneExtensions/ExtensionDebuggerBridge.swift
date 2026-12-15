import AppKit
import WebKit
import vane

// `chrome.debugger`'s page script and bridge entry. The sessions, the events they are owed
// and the pill that names a driven tab stay in `vane` (ExtensionDebugger.swift).

extension ExtensionDebuggerAPI {
    // A request is a `tabs.create` for a reserved URL in the extension's own origin, as
    // for the side panel. The answer comes back as the "tab" that call resolves to, whose
    // title is JSON; a failure is the call's own error, so `runtime.lastError` is set by
    // WebKit for Chrome's callback style. Events are fetched with a call the host holds
    // open until there is something to deliver.
    // ponytail: a context fetches events only while it has listeners and has seen the
    // host report an attached tab since. A context that never attached itself hears
    // nothing of another context's session until it sends a command or adds a listener.
    package nonisolated static let script = #"""
        ;(() => {
          // Chrome's API: Safari app extensions get Safari's (`ExtensionChromiumGaps.safariFlag`).
          if (globalThis[Symbol.for('vane.safari.extension')] === true) return;
          const listeners = {event: new Set(), detach: new Set()};
          let port = null, polling = false, cursor;
          const event = set => Object.freeze({
            addListener(listener) { if (typeof listener === 'function') { set.add(listener); poll(); } },
            removeListener(listener) { set.delete(listener); },
            hasListener: listener => set.has(listener),
            hasListeners: () => set.size > 0
          });
          const request = (op, tabId, values) => {
            const properties = {url: port.runtime.getURL('/__vane_bridge__?' + new URLSearchParams({op, ...values})), active: false};
            if (Number.isInteger(tabId)) properties.openerTabId = tabId;
            return properties;
          };
          const answer = tab => JSON.parse(tab.title).result;
          const call = (op, tabId, values, callback, shape = result => result) => {
            if (typeof callback === 'function') {
              // On failure WebKit calls back with `runtime.lastError` set; the caller's
              // callback runs inside, where it can still read it.
              port.tabs.create(request(op, tabId, values), tab => tab === undefined ? callback() : callback(shape(answer(tab))));
              return;
            }
            return port.tabs.create(request(op, tabId, values)).then(tab => shape(answer(tab)), error => {
              // WebKit wraps the host's message in its own sentence.
              throw new Error(String(error?.message ?? error).replace(/^Invalid call to tabs\.create\(\)\. /, '').replace(/\}\.$/, '}'));
            });
          };
          const poll = async () => {
            if (polling || !port || !(listeners.event.size + listeners.detach.size)) return;
            polling = true;
            try {
              for (;;) {
                const reply = await call('events', undefined, cursor === undefined ? {} : {after: String(cursor)});
                cursor = reply.cursor;
                for (const item of reply.events) {
                  const source = {tabId: item.tabId};
                  for (const listener of [...(item.reason ? listeners.detach : listeners.event)]) {
                    try { item.reason ? listener(source, item.reason) : listener(source, item.method, item.params); }
                    catch (error) { console.error(error); }
                  }
                }
                if (reply.idle || !(listeners.event.size + listeners.detach.size)) break;
              }
            } catch (error) {} finally { polling = false; }
          };
          const tabOf = target => Number.isInteger(target?.tabId) ? target.tabId
            : /^vane-tab-\d+$/.test(target?.targetId ?? '') ? Number(target.targetId.slice(9)) : NaN;
          const api = Object.freeze({
            DetachReason: Object.freeze({CANCELED_BY_USER: 'canceled_by_user', TARGET_CLOSED: 'target_closed'}),
            TargetInfoType: Object.freeze({BACKGROUND_PAGE: 'background_page', OTHER: 'other', PAGE: 'page', WORKER: 'worker'}),
            attach(target, version, callback) {
              const tabId = tabOf(target);
              return call('attach', tabId, {tabId: String(tabId)}, callback, result => { cursor ??= result.cursor; poll(); });
            },
            detach(target, callback) {
              const tabId = tabOf(target);
              return call('detach', tabId, {tabId: String(tabId)}, callback, () => {});
            },
            sendCommand(target, method, params, callback) {
              if (typeof params === 'function') [params, callback] = [undefined, params];
              const tabId = tabOf(target);
              poll();
              return call('sendCommand', tabId, {tabId: String(tabId), method: String(method), params: JSON.stringify(params ?? {})}, callback);
            },
            getTargets(callback) {
              const targets = Promise.all([port.tabs.query({}), call('targets')]).then(([tabs, attached]) => tabs.map(tab => ({
                id: 'vane-tab-' + tab.id, type: 'page', tabId: tab.id, title: tab.title ?? '', url: tab.url ?? '',
                attached: attached.includes(tab.id), ...(tab.favIconUrl ? {faviconUrl: tab.favIconUrl} : {})
              })));
              if (typeof callback !== 'function') return targets;
              targets.then(callback, error => { console.error(error); callback([]); });
            },
            onEvent: event(listeners.event),
            onDetach: event(listeners.detach)
          });
          const plural = {contextTypes: 'contextType', contextIds: 'contextId', documentIds: 'documentId', documentOrigins: 'documentOrigin',
                          documentUrls: 'documentUrl', frameIds: 'frameId', tabIds: 'tabId', windowIds: 'windowId'};
          const getContexts = (filter, callback) => call('contexts', undefined, {}, callback, contexts => contexts.filter(context =>
            Object.entries(filter ?? {}).every(([key, wanted]) => key === 'incognito' ? context.incognito === wanted
              : !plural[key] || !Array.isArray(wanted) || wanted.includes(context[plural[key]]))));
          for (const candidate of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              if (!candidate?.tabs?.create || !candidate.runtime?.getManifest) continue;
              port ??= candidate;
              const runtime = candidate.runtime, manifest = runtime.getManifest();
              // WebKit weakly caches nested API wrappers; keep this one and its addition.
              Object.defineProperty(candidate, Symbol('Vane bridge owners'), {value: runtime});
              if (manifest.manifest_version === 3 && runtime.getContexts === undefined)
                Object.defineProperty(runtime, 'getContexts', {configurable: true, value: getContexts});
              if (candidate.debugger === undefined && manifest.permissions?.includes('debugger'))
                Object.defineProperty(candidate, 'debugger', {configurable: true, value: api});
            } catch (error) { console.error(error); }
          }
        })();
        """#

    static func configure(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
            forMainFrameOnly: true, in: .page))
    }
}

extension ExtensionDebugger {
    /// A bridge call. `runtime.getContexts` is answered here; the rest, `chrome.debugger`
    /// itself, by `answer` (ExtensionDebuggerCommands).
    func handle(_ request: ExtensionDebuggerAPI.Request, tab shim: ExtTab?, panels: [ExtensionSidePanel],
                for context: WKWebExtensionContext) async throws -> ExtensionBridgeReply {
        if request.operation == "contexts" { return reply(contexts(of: context, panels: panels), for: context) }
        return try await answer(request, tab: shim, for: context)
    }

    /// What `runtime.getContexts` lists: the background, and each open side panel.
    // ponytail: no popup or options-page contexts, and no window ids (WebKit keeps those
    // to itself). Add them when an extension asks for more than its side panels.
    private func contexts(of context: WKWebExtensionContext, panels: [ExtensionSidePanel]) -> [[String: Any]] {
        let origin = context.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        func entry(_ type: String, id: String, url: String?, frame: Int, incognito: Bool) -> [String: Any] {
            var entry: [String: Any] = ["contextType": type, "contextId": id, "documentOrigin": origin, "frameId": frame,
                                        "tabId": -1, "windowId": -1, "incognito": incognito]
            if let url { entry["documentUrl"] = url; entry["documentId"] = id }
            return entry
        }
        return [entry("BACKGROUND", id: "background", url: nil, frame: -1, incognito: false)]
            + panels.filter { $0.context === context }.map {
                entry("SIDE_PANEL", id: String(UInt(bitPattern: ObjectIdentifier($0).hashValue)),
                      url: ($0.web.url ?? $0.page).absoluteString, frame: 0, incognito: $0.store?.isPrivate ?? false)
            }
    }
}
