import os
import WebKit
import vane

/// Chromium namespaces an MV3 extension has requested and system WebKit does not have.
/// Without them the extension's first `chrome.notifications.onClicked.addListener(…)`
/// throws and its whole background fails to load. Each stands in with its events, which
/// never fire, and its constants. Its methods stay undefined, so an absent method still tells
/// the extension the feature is missing. `notifications` works, through Notification Center
/// (`ExtensionNotifications`), and `downloads` replaces its stand-in with Vane's list
/// (ExtensionDownloads.swift). Bookmarks, history and the rest of the profile's browsing
/// data come from ExtensionBrowsingAPIs.swift. Settings, system and speech namespaces
/// (`contentSettings`, `privacy`, `proxy`, `fontSettings`, `system.*`, `power`, `idle`, `tts`,
/// `ttsEngine`) are Vane's: ExtensionContentSettings, ExtensionChromeSettings, ExtensionSystem
/// and ExtensionSpeech. The exceptions answer truthfully enough to be cheap:
/// `management.getSelf` (from the manifest) and `action.getUserSettings`; and, from the host
/// over `bridgePath`, `runtime.getContexts` and `offscreen` (a hidden extension page the host keeps).
/// A worker's `WebSocket` is Vane's too (`ExtensionWebSockets`): WebKit's own never connects there.
/// So is a credentialed request to a site the extension may access (`ExtensionHost.credentialedFetch`).
/// Vendor resources remain unchanged.
@MainActor enum ExtensionChromiumGaps {
    /// Permission names whose namespace WebKit omits entirely.
    nonisolated static let namespaces = ["debugger", "downloads", "notifications", "tabGroups"]
    /// Never a resource: the host consumes this URL before anything can load it.
    nonisolated static let bridgePath = "/__vane_gaps__"
    /// The answer travels back as `tabs.create`'s rejection, as for `identity`; the
    /// marker tells it from WebKit's own errors. JSON: `{value}` or `{error}`.
    nonisolated static let marker = "[vane-gaps] "

    private nonisolated static let runtimeConstants = """
        {OnInstalledReason: {INSTALL: 'install', UPDATE: 'update', CHROME_UPDATE: 'chrome_update', SHARED_MODULE_UPDATE: 'shared_module_update'}, \
        ContextType: {TAB: 'TAB', POPUP: 'POPUP', BACKGROUND: 'BACKGROUND', OFFSCREEN_DOCUMENT: 'OFFSCREEN_DOCUMENT', SIDE_PANEL: 'SIDE_PANEL', DEVELOPER_TOOLS: 'DEVELOPER_TOOLS'}}
        """

    /// Chrome 134+ has explicit resource management; JavaScriptCore on macOS 27.0 does not.
    /// TypeScript's `using` helper throws "Symbol.dispose is not defined." without these
    /// symbols (Bitwarden's popup stops after sign-in); it needs nothing else from them.
    // ponytail: the symbols only. Add `DisposableStack` if an extension calls it directly.
    nonisolated static let disposeSymbols = """
        for (const key of ['dispose', 'asyncDispose'])
          if (typeof Symbol[key] !== 'symbol') Object.defineProperty(Symbol, key, {value: Symbol('Symbol.' + key)});
        """

    /// Set ahead of the Chromium scripts in a Safari app extension's worker and pages, whose
    /// code expects Safari's APIs. Those scripts then add nothing; the WebKit repairs in
    /// `script` (worker sockets, credentialed requests) still apply.
    nonisolated static let safariFlag = "globalThis[Symbol.for('vane.safari.extension')] = true;"

    // Chrome's getURL works as a standalone function, which extension loaders rely on.
    private nonisolated static let bindResourceURL = """
        exposeMethods(runtime, ['sendMessage', 'connect', 'getManifest']);
        if (typeof runtime.getURL === 'function')
          Object.defineProperty(runtime, 'getURL', {configurable: true, enumerable: true, value: runtime.getURL.bind(runtime)});
        """

    // Vane has no enterprise policies. Expose the same empty, read-only store wherever
    // WebKit exposes storage to the extension, including isolated content scripts.
    private nonisolated static let managedStorage = """
        // Chrome callback adapters walk own enumerable methods. WebKit puts
        // some on the prototype. Mirror only available methods, never new APIs.
        const exposeMethods = (owner, names) => {
          if (!owner || !Object.isExtensible(owner)) return;
          for (const name of names) {
            if (Object.hasOwn(owner, name) || typeof owner[name] !== 'function') continue;
            Object.defineProperty(owner, name, {configurable: true, enumerable: true, writable: true,
                                                value: owner[name].bind(owner)});
          }
        };
        const provideStorage = storage => {
          // Keep the native area wrappers alive. Only enumerate areas WebKit already exposes.
          if (!storage?.local) return;
          const areas = [storage.local, storage.sync, storage.session].filter(Boolean);
          for (const area of areas) {
            exposeMethods(area, ['get', 'set', 'remove', 'clear', 'getBytesInUse', 'getKeys']);
            // Asked to remove no keys, WebKit removes none but tells every listener that all of them went.
            const {remove, set} = area;
            if (typeof remove === 'function' && typeof set === 'function' && Object.isExtensible(area))
              Object.defineProperty(area, 'remove', {configurable: true, enumerable: true, writable: true, value: (keys, ...rest) =>
                Array.isArray(keys) && !keys.length ? set.call(area, {}, ...rest) : remove.call(area, keys, ...rest)});
            if (area.getKeys !== undefined || typeof area.get !== 'function' || !Object.isExtensible(area)) continue;
            Object.defineProperty(area, 'getKeys', {configurable: true, enumerable: true, value: callback => {
              if (callback !== undefined && typeof callback !== 'function') throw new TypeError('Expected a callback');
              const keys = Promise.resolve(area.get(null)).then(Object.keys);
              if (callback === undefined) return keys;
              keys.then(callback, error => withLastError(error, callback));
            }});
          }
          return areas;
        };
        const provideManagedStorage = storage => {
          if (!storage?.local || storage.managed !== undefined) return;
          const last = args => typeof args.at(-1) === 'function' ? args.at(-1) : undefined;
          const read = value => (...args) => {
            const callback = last(args);
            if (!callback) return Promise.resolve(value());
            queueMicrotask(() => callback(value()));
          };
          const readOnly = (...args) => {
            const error = new Error('This is a read-only store.'), callback = last(args);
            if (!callback) return Promise.reject(error);
            queueMicrotask(() => withLastError(error, callback));
          };
          Object.defineProperty(storage, 'managed', {configurable: true, value: Object.freeze({
            // Nothing is managed, so a query with defaults gets its own defaults back.
            get: (...args) => {
              const query = args[0];
              return read(() => query && typeof query === 'object' && !Array.isArray(query) ? {...query} : {})(...args);
            }, getKeys: read(() => []), getBytesInUse: read(() => 0),
            set: readOnly, remove: readOnly, clear: readOnly, setAccessLevel: readOnly,
            onChanged: Object.freeze({addListener() {}, removeListener() {}, hasListener: () => false, hasListeners: () => false})
          })});
        };
        """

    /// Pages share one user content controller, so the flag goes by the page's extension host.
    nonisolated static func safariPageFlag(hosts: Set<String>) -> String {
        let list = (try? JSONSerialization.data(withJSONObject: hosts.sorted())).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return "if (\(list).includes(location.host)) " + safariFlag
    }

    /// JS function, run before an extension's code in every page, frame and content script.
    ///
    /// WebKit never lets go of an extension event's listeners when their page goes away, and
    /// a listener holds its whole page: every page a tab ever showed, and every popup ever
    /// opened, stays in memory. Claude's indicator, on every site, grew one GitHub tab past
    /// 4 GB. Chrome drops them with the page; so does this, and puts them back if the page
    /// returns from the back-forward cache.
    ///
    /// Patched on the events' prototypes (WebKit has a class each for windows, webNavigation
    /// and webRequest), as WebKit can drop and remake an event's wrapper. An event not found
    /// under `chrome` is a port's: those go with their port, so they pass straight through.
    /// Trusted events only: a page could otherwise cut an extension off with a fake pagehide.
    ///
    /// Ports need the same (in the worker too): WebKit disconnects one as soon as the extension
    /// has no variable for it, and never one that a page leaves behind. Held here until they
    /// disconnect, and closed with their page, as in Chrome.
    ///
    /// Run again, it looks for an API that replaced the one it knew (`ExtensionHost.releasePages`).
    /// Its source also travels inside `executeScript` functions, so it uses nothing outside itself.
    // ponytail: a call the worker never answers (`sendMessage`) still holds its page until the
    // worker's garbage collector drops the reply; only WebKit can let go of it sooner.
    nonisolated static let releaseWithPage = #"""
        function () {
          const key = Symbol.for('vane.releaseWithPage'), current = () => [...new Set([globalThis.chrome, globalThis.browser])]
            .filter(api => api?.runtime?.getManifest); // Never a page's own `chrome`.
          let apis = current();
          if (typeof globalThis.addEventListener !== 'function' || !apis.length) return;
          if (globalThis[key]) return globalThis[key]();
          // WebKit holds a prototype no object uses, and an API's wrappers, only weakly: kept
          // here, or a collection before the first listener would remake them without the patch.
          const patched = [];
          const live = new Map(), ports = new Map(), portEvents = new WeakSet();
          let shown = true, closed = false, added = [];
          const each = body => { try { body(); } catch (error) { console.error(error); } };
          const hold = port => {
            const gone = port?.onDisconnect, message = port?.onMessage;
            if (!gone?.addListener || !message || ports.has(port)) return port;
            // Its events' wrappers too, or a later look would find others.
            const entry = {gone, message, listeners: []};
            portEvents.add(gone).add(message);
            ports.set(port, entry);
            gone.addListener(() => ports.delete(port));
            const add = gone.addListener;
            Object.defineProperty(gone, 'addListener', {configurable: true, writable: true, value: (listener, ...rest) => {
              entry.listeners.push(listener);
              return add.call(gone, listener, ...rest);
            }});
            if (closed) close();
            return port;
          };
          const close = () => {
            closed = true;
            const open = [...ports];
            ports.clear();
            // WebKit tells the side that closes a port too; Chrome only the other.
            for (const [port, {gone, listeners}] of open) {
              for (const listener of listeners) each(() => gone.removeListener(listener));
              each(() => port.disconnect());
            }
          };
          const holdPorts = api => {
            for (const owner of [api.runtime, api.tabs]) {
              const connect = owner?.connect;
              if (typeof connect !== 'function' || !Object.isExtensible(owner)) continue;
              patched.push(owner);
              Object.defineProperty(owner, 'connect', {configurable: true, enumerable: true, writable: true,
                                                       value: (...args) => hold(connect.apply(owner, args))});
            }
            for (const event of [api.runtime.onConnect, api.runtime.onConnectExternal]) {
              if (typeof event?.addListener !== 'function' || !Object.isExtensible(event)) continue;
              patched.push(event);
              const holding = new WeakMap();
              for (const name of ['addListener', 'removeListener', 'hasListener']) {
                const call = event[name];
                if (typeof call !== 'function') continue;
                Object.defineProperty(event, name, {configurable: true, writable: true, value: (listener, ...rest) => {
                  if (name === 'addListener' && typeof listener === 'function' && !holding.has(listener))
                    holding.set(listener, port => listener(hold(port)));
                  return call.call(event, holding.get(listener) ?? listener, ...rest);
                }});
              }
            }
          };
          const holds = (owner, event, depth) => {
            for (const name in owner) {
              if (name === 'lastError') continue;
              let value;
              try { value = owner[name]; } catch { continue; }
              if (value === event) return true;
              if (depth && value && typeof value === 'object' && !/^on[A-Z]/.test(name) && holds(value, event, depth - 1)) return true;
            }
            return false;
          };
          const track = (event, entry, listener, rest) => {
            live.set(event, entry);
            if (!entry.listeners.has(listener)) entry.listeners.set(listener, rest);
          };
          // Whether an event is a port's takes a search of the whole API, some milliseconds.
          // It waits until the caller is done: WebKit drops a port's message or disconnect
          // that comes before its listener, and `connect` has already set both going.
          const sort = () => {
            const waiting = added;
            added = [];
            const known = new Map();
            for (const [event, entry, listener, rest] of waiting) {
              if (!known.has(event)) known.set(event, live.has(event) || apis.some(api => holds(api, event, 2)));
              if (known.get(event)) track(event, live.get(event) ?? entry, listener, rest);
            }
          };
          // `tabs.sendMessage` asks whether anyone here listens (`script`, below): answered for the
          // listener, which never sees the question.
          const receivers = new WeakMap();
          const receiver = (event, listener) => {
            if (receivers.has(listener)) return receivers.get(listener);
            if (!apis.some(api => api.runtime?.onMessage === event)) return listener;
            const own = (message, sender, reply) => message?.\#(receiverProbe) === true ? void reply(true) : listener(message, sender, reply);
            receivers.set(listener, own);
            return own;
          };
          const patch = event => {
            const proto = event && Object.getPrototypeOf(event);
            if (!proto || Object.hasOwn(proto, key) || !Object.isExtensible(proto)
                || typeof proto.addListener !== 'function' || typeof proto.removeListener !== 'function') return;
            const add = proto.addListener, remove = proto.removeListener;
            Object.defineProperty(proto, key, {value: true});
            patched.push(proto);
            Object.defineProperty(proto, 'addListener', {configurable: true, writable: true, value: function (listener, ...rest) {
              if (typeof listener !== 'function' || portEvents.has(this)) return add.call(this, listener, ...rest);
              listener = receiver(this, listener);
              const entry = live.get(this) ?? {add, remove, listeners: new Map()};
              if (!shown && (live.has(this) || apis.some(api => holds(api, this, 2)))) return track(this, entry, listener, rest);
              const result = add.call(this, listener, ...rest);
              if (live.has(this)) track(this, entry, listener, rest);
              else if (shown && added.push([this, entry, listener, rest]) === 1) Promise.resolve().then(sort);
              return result;
            }});
            const has = proto.hasListener;
            if (typeof has === 'function') Object.defineProperty(proto, 'hasListener', {configurable: true, writable: true, value: function (listener, ...rest) {
              return has.call(this, receivers.get(listener) ?? listener, ...rest);
            }});
            Object.defineProperty(proto, 'removeListener', {configurable: true, writable: true, value: function (listener, ...rest) {
              listener = receivers.get(listener) ?? listener;
              added = added.filter(([event,, waiting]) => event !== this || waiting !== listener);
              live.get(this)?.listeners.delete(listener);
              return remove.call(this, listener, ...rest);
            }});
          };
          const worker = typeof ServiceWorkerGlobalScope === 'function', known = new WeakSet();
          const adopt = () => {
            apis = current();
            for (const api of apis) {
              if (known.has(api)) continue;
              known.add(api);
              if (!worker) for (const event of [() => api.runtime?.onMessage, () => api.windows?.onCreated,
                                                () => api.webNavigation?.onCommitted, () => api.webRequest?.onCompleted]) each(() => patch(event()));
              each(() => holdPorts(api));
            }
          };
          Object.defineProperty(globalThis, key, {value: adopt});
          adopt();
          if (worker) return;
          globalThis.addEventListener('pagehide', event => {
            if (!event.isTrusted) return;
            sort();
            shown = false;
            for (const [owner, {remove, listeners}] of live)
              for (const listener of listeners.keys()) each(() => remove.call(owner, listener));
            // Always the next event, and the last a page gets: what the extension says goodbye
            // with, on either, still goes through its port.
            globalThis.addEventListener('visibilitychange', close, {once: true});
          });
          globalThis.addEventListener('pageshow', event => {
            if (!event.isTrusted || shown) return;
            shown = true;
            closed = false;
            for (const [owner, {add, listeners}] of live)
              for (const [listener, rest] of listeners) each(() => add.call(owner, listener, ...rest));
          });
        }
        """#

    /// The one key of the message `tabs.sendMessage` finds out with whether a page listens.
    nonisolated static let receiverProbe = "__vane_receiver__"
    /// The permissions Vane provides, whose names WebKit refuses.
    nonisolated static let ownPermissions = "[" + ExtensionAccess.vaneProvided.union(["sidePanel"]).subtracting(["notifications"]).sorted()
        .map { "'\($0)'" }.joined(separator: ", ") + "]"

    /// `i18n.getMessage` leaves out a substitution that is a number; Chrome writes it out.
    nonisolated static let messageValues = #"""
        for (const api of new Set([globalThis.chrome, globalThis.browser])) try {
          const i18n = api?.runtime?.getManifest && api.i18n, native = i18n?.getMessage;
          if (typeof native !== 'function' || native.vane) continue;
          // WebKit weakly caches nested API wrappers; keep this one.
          Object.defineProperty(api, Symbol('Vane messages'), {value: i18n});
          const getMessage = (name, values, ...rest) => native.call(i18n, name, Array.isArray(values) ? values.map(String) : values, ...rest);
          Object.defineProperty(i18n, 'getMessage', {configurable: true, writable: true, value: Object.assign(getMessage, {vane: true})});
        } catch (error) { console.error(error); }
        """#

    /// `releaseWithPage` as an extension resource, for the scripts an extension declares or
    /// adds at runtime. Never rename or drop it: WebKit saves runtime registrations with
    /// it, and one missing file makes it discard every script the extension registered.
    // ponytail: going back to a Vane without this file loses those registrations until
    // Vane is updated again, and ones saved before it leak until the extension makes them
    // again. The content world route (`ExtensionUserScripts.needsRelease`) has neither problem,
    // but costs about 0.2 ms and a few hundred KB per frame for each extension.
    nonisolated static let releasePath = "__vane_release_with_page.js"
    nonisolated static let releaseFile = ";(\(releaseWithPage))();\n'\(releasePath)';\n"

    /// What a content script sees of the above: `chrome.runtime`'s constants, which
    /// Chrome exposes there too and scripts read at their top level. Run ahead of the
    /// extension's own content scripts by `ExtensionWorkerIdentity.prepare`.
    // ponytail: manifest content scripts of MV3 worker extensions only. Scripts registered
    // through `scripting.registerContentScripts` or `executeScript` get `releaseWithPage` only;
    // send this there too if an extension needs the constants.
    nonisolated static let contentScript = #"""
        ;(() => {
          (\#(releaseWithPage))();
          \#(messageValues)
          \#(disposeSymbols)
          \#(ExtensionIdentityAPI.withLastError)
          \#(managedStorage)
          for (const api of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              const runtime = api?.runtime;
              if (!runtime) continue;
              // WebKit weakly caches nested API wrappers; keep this one and its additions.
              Object.defineProperty(api, Symbol('Vane Chromium API owners'), {value: [runtime, api.storage, provideStorage(api.storage)]});
              \#(bindResourceURL)
              provideManagedStorage(api.storage);
              for (const [key, value] of Object.entries(\#(runtimeConstants)))
                if (runtime[key] === undefined) Object.defineProperty(runtime, key, {configurable: true, value: Object.freeze(value)});
            } catch (error) { console.error(error); }
          }
        })();
        """#

    nonisolated static let script = #"""
        ;(() => {
          // First: the stand-ins below bind the native `addListener`s.
          const releaseWithPage = \#(releaseWithPage);
          releaseWithPage();
          \#(messageValues)
          \#(ExtensionIdentityAPI.withLastError)
          \#(hideFrameRelay)
          \#(managedStorage)
          // A Safari app extension gets Safari's APIs: only the WebKit repairs below apply.
          const safari = globalThis[Symbol.for('vane.safari.extension')] === true;
          if (!safari) {
            \#(disposeSymbols)
          }
          const event = () => Object.freeze({addListener() {}, removeListener() {}, hasListener: () => false, hasListeners: () => false});
          const namespace = () => new Proxy({}, {get(target, key) {
            if (typeof key !== 'string') return undefined;
            if (Object.hasOwn(target, key)) return target[key];
            if (key === 'TAB_GROUP_ID_NONE') return -1;
            // Enumerations such as tabGroups.Color: present, with no members.
            if (/^[A-Z]/.test(key)) return target[key] ??= Object.freeze({});
            if (/^on[A-Z]/.test(key)) return target[key] ??= event();
          }});
          const reply = (callback, value) => {
            if (typeof callback !== 'function') return Promise.resolve(value);
            queueMicrotask(() => callback(value));
          };
          const answer = (promise, callback) => {
            if (typeof callback !== 'function') return promise;
            promise.then(callback, error => withLastError(error, callback));
          };
          const constants = (owner, key, value) => {
            // Not `define`: the stand-in answers every capitalised key with an empty enum.
            if (owner && !Object.keys(owner[key] ?? {}).length) Object.defineProperty(owner, key, {configurable: true, value: Object.freeze(value)});
          };
          const localized = text => typeof text === 'string'
            ? text.replace(/^__MSG_(\w+)__$/, (match, key) => globalThis.chrome?.i18n?.getMessage(key) || match) : text;
          const targets = tabs => {
            const listeners = new Set();
            let subscribed = false;
            return Object.freeze({
              addListener(listener) {
                if (typeof listener !== 'function') throw new TypeError('Listener must be a function');
                if (!subscribed) tabs.onCreated.addListener(tab => {
                  if (!Number.isInteger(tab.openerTabId)) return;
                  const details = {sourceTabId: tab.openerTabId, sourceProcessId: -1, sourceFrameId: 0, tabId: tab.id, url: tab.pendingUrl || tab.url || 'about:blank', timeStamp: Date.now()};
                  for (const callback of [...listeners]) try { callback(details); } catch (error) { console.error(error); }
                });
                subscribed = true;
                listeners.add(listener);
              },
              removeListener(listener) { listeners.delete(listener); },
              hasListener: listener => listeners.has(listener),
              hasListeners: () => listeners.size > 0
            });
          };
          const define = (owner, key, value) => {
            if (owner && owner[key] === undefined) Object.defineProperty(owner, key, {configurable: true, value});
          };
          const seenCookieEvents = new WeakSet();
          \#(ExtensionStartup.shared)
          for (const api of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              if (!api?.runtime?.getManifest) continue;
              const manifest = api.runtime.getManifest();
              if (manifest.manifest_version !== 3) continue;
              const declared = new Set(manifest.permissions ?? []);
              const runtime = api.runtime;
              if (!safari) {
                \#(bindResourceURL)
                exposeMethods(api.tabs, ['get', 'getCurrent', 'getZoom', 'query', 'sendMessage', 'captureVisibleTab']);
                // Unsupported permissions should read as ungranted, so Chrome extensions
                // can choose their fallback. WebKit rejects download permissions by
                // name; Vane's download APIs require an explicit install-time grant.
                const bridged = name => name === 'downloads' || name === 'downloads.open';
                const unavailable = name => name === 'webRequestBlocking' || name === 'privacy' && !declared.has('privacy');
                const nativeContains = api.permissions?.contains?.bind(api.permissions);
                if (nativeContains) Object.defineProperty(api.permissions, 'contains', {configurable: true, value: (...args) => {
                  const [details, callback] = args;
                  if (args.length > 2 || (callback !== undefined && typeof callback !== 'function') ||
                      !Array.isArray(details?.permissions) || !details.permissions.some(name => unavailable(name) || bridged(name))) return nativeContains(...args);
                  const permissions = details.permissions.filter(name => !unavailable(name) && !bridged(name));
                  const granted = !details.permissions.some(name => unavailable(name) || bridged(name) &&
                    (!declared.has('downloads') || !declared.has(name)));
                  return answer(nativeContains({...details, permissions}).then(valid => valid && granted), callback);
                }});
              }
              if (declared.has('storage')) provideManagedStorage(api.storage);
              if (!safari) for (const name of \#(namespaces)) if (declared.has(name)) define(api, name, namespace());
              // WebKit weakly caches nested API wrappers. Keep the real ones alive so
              // the members added below survive garbage collection.
              const owners = ['runtime', 'storage', 'permissions', 'tabs', 'declarativeNetRequest', 'webRequest', 'scripting', 'webNavigation', 'alarms', 'action']
                .map(key => api[key]).filter(Boolean);
              if (!safari && declared.has('storage')) owners.push(provideStorage(api.storage));
              // WebKit can signal a cookie-store invalidation without a change record.
              // Preserve that notification without inventing cookie data or a cause.
              const changed = !safari && declared.has('cookies') && api.cookies?.onChanged;
              if (changed && !seenCookieEvents.has(changed) && Object.isExtensible(changed) &&
                  ['addListener', 'removeListener', 'hasListener'].every(key => typeof changed[key] === 'function')) {
                seenCookieEvents.add(changed);
                owners.push(api.cookies, changed);
                const listeners = new WeakMap();
                for (const key of ['addListener', 'removeListener', 'hasListener']) {
                  const call = changed[key].bind(changed);
                  Object.defineProperty(changed, key, {configurable: true, value: (listener, ...args) => {
                    if (typeof listener !== 'function') return call(listener, ...args);
                    if (key === 'addListener' && !listeners.has(listener))
                      listeners.set(listener, info => listener(info ?? {}));
                    return call(listeners.get(listener) ?? listener, ...args);
                  }});
                }
              }
              // A WebKit extension worker can be active without serving generated
              // package scripts. After a failed same-origin script load, let startup
              // code fall back to ready.active messaging until parsing completes.
              if (!safari && globalThis.document && manifest.background?.service_worker &&
                  globalThis.navigator?.serviceWorker?.controller && location.origin === new URL(runtime.getURL('')).origin) {
                const sw = navigator.serviceWorker;
                let masked = false;
                const failed = event => {
                  if (!event.isTrusted) return;
                  const script = event.target;
                  if (!(script instanceof HTMLScriptElement) || !script.src || document.readyState !== 'loading') return;
                  const url = new URL(script.src);
                  if (url.origin !== location.origin || !url.search || Object.hasOwn(sw, 'controller')) return;
                  Object.defineProperty(sw, 'controller', {configurable: true, value: null});
                  masked = true;
                };
                addEventListener('error', failed, true);
                addEventListener('DOMContentLoaded', () => {
                  removeEventListener('error', failed, true);
                  if (masked && Object.getOwnPropertyDescriptor(sw, 'controller')?.value === null) delete sw.controller;
                }, {once: true});
              }
              const marker = '\#(marker)';
              // `tabId`: a tab WebKit resolves for the host, which it refuses if the extension may not see it.
              const ask = (op, args = {}, tabId) => api.tabs.create({url: api.runtime.getURL('\#(bridgePath)?' + new URLSearchParams({op, args: JSON.stringify(args)})), active: false,
                                                                      ...(Number.isInteger(tabId) ? {openerTabId: tabId} : {})}).then(
                () => { throw new Error('Vane could not answer ' + op + '.'); },
                error => {
                  const message = String(error?.message ?? error), at = message.indexOf(marker);
                  // WebKit's own refusal, such as a tab id it does not know.
                  if (at < 0) throw new Error(message.replace(/^Invalid call to tabs\.create\(\)\. /, ''));
                  const reply = JSON.parse(message.slice(at + marker.length, message.lastIndexOf('}') + 1));
                  if ('error' in reply) throw new Error(reply.error);
                  return reply.value;
                });
              // Claude's side panel frames claude.ai, whose frame-ancestors admits only Chrome's
              // extension origin, so WebKit blanks the frame and the panel waits on it for
              // ever. Tell the panel what the frame would have: its framed chat is unavailable.
              // Claude then shows its own built-in chat.
              if (!safari && globalThis.document && !globalThis.document.vaneClaudeFrame) {
                globalThis.document.vaneClaudeFrame = true;
                const origin = 'https://claude.ai';
                const watch = frame => {
                  if (!(frame instanceof HTMLIFrameElement) || !frame.src.startsWith(origin + '/cic/') || frame.vaneWatched) return;
                  frame.vaneWatched = true;
                  // A framed claude.ai says it is there by message; a blocked frame never speaks.
                  // Its blank stand-in is sandboxed and cross-origin either way, so silence is
                  // the only sign.
                  let heard = false;
                  globalThis.addEventListener('message', event => { if (event.origin === origin && event.isTrusted) heard = true; });
                  frame.addEventListener('load', () => setTimeout(() => {
                    if (!heard && frame.isConnected)
                      globalThis.dispatchEvent(new MessageEvent('message', {data: {type: 'cic_sidepanel_cowork_unavailable'}, origin}));
                  }, 3000), {once: true});
                };
                new MutationObserver(records => { for (const record of records) for (const node of record.addedNodes) {
                  watch(node); node.querySelectorAll?.('iframe').forEach(watch);
                } }).observe(globalThis.document, {childList: true, subtree: true});
              }
              // Chrome sends a site's cookies, SameSite ones included, with an extension's own
              // credentialed requests to a site it may access; WebKit treats them as
              // cross-site and sends none, so a signed-in user looks signed out. Vane makes
              // those requests with the profile's cookies; everything else stays WebKit's.
              const nativeFetch = typeof globalThis.fetch === 'function' && !globalThis.fetch.vane ? globalThis.fetch.bind(globalThis) : null;
              if (nativeFetch) {
                const encode = buffer => { const bytes = new Uint8Array(buffer); let text = ''; for (let at = 0; at < bytes.length; at += 0x8000) text += String.fromCharCode(...bytes.subarray(at, at + 0x8000)); return btoa(text); };
                const decode = text => Uint8Array.from(atob(text), character => character.charCodeAt(0));
                const fetch = async (input, init) => {
                  // Constructing a Request transfers a Request input's body. Forward the
                  // resulting request, not the now-consumed input, on both native paths.
                  const request = new Request(input, init), target = new URL(request.url);
                  if (request.credentials !== 'include' || !/^https?:$/.test(target.protocol) || target.origin === globalThis.location?.origin) return nativeFetch(request);
                  request.signal.throwIfAborted();
                  const body = ['GET', 'HEAD'].includes(request.method) ? null : encode(await request.clone().arrayBuffer());
                  const aborted = new Promise((resolve, reject) => request.signal.addEventListener('abort', () => reject(request.signal.reason), {once: true}));
                  const reply = await Promise.race([ask('fetch', {url: request.url, method: request.method, headers: [...request.headers], body, redirect: request.redirect, ua: navigator.userAgent}), aborted]);
                  // Not a site the extension may access: WebKit's answer, as before.
                  if (reply === null) return nativeFetch(request);
                  // As `redirect: 'manual'` gives a page: that it was redirected, not where to.
                  if (reply.redirected === 'manual') {
                    const response = Response.error();
                    Object.defineProperties(response, {type: {value: 'opaqueredirect'}, url: {value: reply.url}});
                    return response;
                  }
                  if (reply.redirected) throw new TypeError('Failed to fetch');
                  const response = new Response([101, 103, 204, 205, 304].includes(reply.status) || request.method === 'HEAD' ? null : decode(reply.body),
                                                {status: reply.status, statusText: reply.statusText, headers: reply.headers});
                  Object.defineProperties(response, {url: {value: reply.url}, redirected: {value: reply.url !== request.url}});
                  return response;
                };
                fetch.vane = true;
                globalThis.fetch = fetch;
              }
              // WebKit runs an extension's service worker on its process's main thread, and
              // its worker WebSocket waits on that same thread to connect: `new WebSocket`
              // never returns and the worker stops for good. Vane holds the socket instead.
              if (typeof ServiceWorkerGlobalScope === 'function' && globalThis instanceof ServiceWorkerGlobalScope
                  && !globalThis.WebSocket?.vane) {
                const states = {CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3};
                // Binary frames cross the bridge as base64.
                const toBase64 = bytes => { let text = ''; for (let at = 0; at < bytes.length; at += 0x8000) text += String.fromCharCode(...bytes.subarray(at, at + 0x8000)); return btoa(text); };
                const fromBase64 = text => Uint8Array.from(atob(text), character => character.charCodeAt(0));
                class WebSocket extends EventTarget {
                  static vane = true;
                  #socket; #sending = Promise.resolve();
                  constructor(url, protocols = []) {
                    super();
                    const target = new URL(url, globalThis.location?.href);
                    if (target.protocol === 'http:' || target.protocol === 'https:') target.protocol = target.protocol === 'http:' ? 'ws:' : 'wss:';
                    if (!['ws:', 'wss:'].includes(target.protocol) || target.hash) throw new DOMException('Invalid WebSocket URL ' + url, 'SyntaxError');
                    Object.assign(this, {url: target.href, readyState: 0, protocol: '', extensions: '', bufferedAmount: 0, binaryType: 'blob',
                                         onopen: null, onmessage: null, onerror: null, onclose: null});
                    const fire = (type, fields = {}) => {
                      const event = type === 'message' ? new MessageEvent('message', {data: fields.data, origin: new URL(this.url).origin}) : Object.assign(new Event(type), fields);
                      this.dispatchEvent(event);
                      try { this['on' + type]?.call(this, event); } catch (error) { console.error(error); }
                    };
                    const closed = (code = 1006, reason = '', wasClean = false) => {
                      if (this.readyState === 3) return;
                      const failed = !wasClean && this.readyState !== 2;
                      this.readyState = 3;
                      if (failed) fire('error');
                      fire('close', {code, reason, wasClean});
                    };
                    ask('ws.open', {url: this.url, protocols: [protocols].flat().map(String), worker: (globalThis.__vaneWorker ??= crypto.randomUUID())}).then(async ({id, protocol}) => {
                      this.#socket = id;
                      if (this.readyState !== 0) { ask('ws.close', {id}).catch(() => {}); return closed(); }
                      Object.assign(this, {readyState: 1, protocol});
                      fire('open');
                      for (;;) {
                        const next = await ask('ws.next', {id});
                        if (!('data' in next) && !('binary' in next)) return closed(next.code, next.reason, next.clean);
                        if (this.readyState !== 1) continue;
                        if ('binary' in next) {
                          const bytes = fromBase64(next.binary);
                          fire('message', {data: this.binaryType === 'arraybuffer' ? bytes.buffer : new Blob([bytes])});
                        } else fire('message', {data: next.data});
                      }
                    }).catch(() => closed());
                  }
                  send(data) {
                    if (this.readyState === 0) throw new DOMException('WebSocket is still connecting.', 'InvalidStateError');
                    if (this.readyState !== 1) return;
                    const id = this.#socket;
                    const bytes = data instanceof ArrayBuffer ? new Uint8Array(data)
                      : ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : null;
                    const blob = data instanceof Blob ? data : null;
                    const size = bytes?.byteLength ?? blob?.size ?? String(data).length;
                    // Copied now: the caller may reuse its buffer before the send goes out.
                    const frame = bytes ? Promise.resolve({binary: toBase64(bytes)})
                      : blob ? blob.arrayBuffer().then(buffer => ({binary: toBase64(new Uint8Array(buffer))})) : Promise.resolve({data: String(data)});
                    this.bufferedAmount += size;
                    this.#sending = this.#sending.then(() => frame).then(fields => ask('ws.send', {id, ...fields})).catch(() => {})
                      .finally(() => { this.bufferedAmount -= size; });
                  }
                  close(code, reason = '') {
                    if (this.readyState >= 2) return;
                    if (code !== undefined && code !== 1000 && (code < 3000 || code > 4999)) throw new DOMException('Invalid close code ' + code, 'InvalidAccessError');
                    this.readyState = 2;
                    const id = this.#socket;
                    if (id !== undefined) this.#sending.then(() => ask('ws.close', {id, code: code ?? 1000, reason: String(reason)})).catch(() => {});
                  }
                }
                for (const [key, value] of Object.entries(states)) { Object.defineProperty(WebSocket, key, {value}); Object.defineProperty(WebSocket.prototype, key, {value}); }
                Object.defineProperty(globalThis, 'WebSocket', {configurable: true, writable: true, value: WebSocket});
              }
              // Everything below is Chrome's API.
              if (safari) continue;
              \#(ExtensionStartup.script)
              \#(ExtensionDownloadsAPI.script)
              \#(ExtensionBrowsingAPIs.script)
              \#(ExtensionContentSettings.script)
              \#(ExtensionChromeSettings.script)
              \#(ExtensionSystem.script)
              \#(ExtensionSpeech.script)
              \#(ExtensionManagementAPI.script)
              \#(ExtensionExtrasAPI.script)
              \#(ExtensionOmniboxAPI.script)
              \#(ExtensionUserScriptsAPI.script)
              // Outside a tab WebKit answers getCurrent with null; Chrome with undefined, which
              // extensions test for (`getCurrent() === undefined` means a side panel or popup).
              // In an action popup WebKit answers with the page's tab, as Safari does; a Chrome
              // build that closes "its" tab when done would close the page instead.
              if (typeof api.tabs?.getCurrent === 'function') {
                const getCurrent = api.tabs.getCurrent.bind(api.tabs);
                const popup = () => { try { return api.extension?.getViews?.({type: 'popup'})?.includes(globalThis) === true; } catch { return false; } };
                Object.defineProperty(api.tabs, 'getCurrent', {configurable: true, value: callback =>
                  answer((typeof ServiceWorkerGlobalScope !== 'undefined' && globalThis instanceof ServiceWorkerGlobalScope) || popup()
                    ? Promise.resolve(undefined) : Promise.resolve(getCurrent()).then(tab => tab ?? undefined), callback)});
              }
              // WebKit's alarms.create returns nothing; Chrome's returns a promise, which
              // extensions chain on (`create(...).catch(...)`). Keep the native write.
              // WebKit also stores `when` as a delay from now, so its scheduledTime is a few ms
              // off; Chrome's is `when` itself. The host keeps each name's `when`, past worker
              // restarts, and an alarm still within a second of it reports it.
              if (typeof api.alarms?.create === 'function') {
                const alarms = api.alarms, create = alarms.create.bind(alarms);
                const exact = async (found, op = 'alarms.times', args = {}) => {
                  const list = [found].flat().filter(alarm => typeof alarm?.scheduledTime === 'number');
                  if (!list.length) return found;
                  const times = await ask(op, args).catch(() => ({}));
                  for (const alarm of list)
                    if (Math.abs(alarm.scheduledTime - times[alarm.name]) < 1000) alarm.scheduledTime = times[alarm.name];
                  return found;
                };
                Object.defineProperty(alarms, 'create', {configurable: true, value: (...args) => {
                  const callback = typeof args.at(-1) === 'function' ? args.pop() : null;
                  const name = typeof args[0] === 'string' ? args[0] : '', info = (typeof args[0] === 'string' ? args[1] : args[0]) ?? {};
                  const exact = typeof info.when === 'number', period = info.periodInMinutes;
                  const time = exact ? info.when : Date.now() + (info.delayInMinutes ?? period) * 60000;
                  return answer(Promise.resolve(settled(() => create(...args)))
                    .then(() => ask('alarms.when', {name, time, exact, period}).catch(() => {}))
                    .then(() => {}), callback && (() => callback()));
                }});
                for (const key of ['get', 'getAll', 'clear', 'clearAll']) {
                  if (typeof alarms[key] !== 'function') continue;
                  const call = alarms[key].bind(alarms);
                  Object.defineProperty(alarms, key, {configurable: true, value: (...args) => {
                    const callback = typeof args.at(-1) === 'function' ? args.pop() : null;
                    return answer(Promise.resolve(settled(() => call(...args))).then(result => {
                      if (key.startsWith('get')) return exact(result);
                      return ask('alarms.cleared', key === 'clear' ? {name: args[0] ?? ''} : {}).catch(() => {}).then(() => result);
                    }), callback);
                  }});
                }
                relisten(alarms.onAlarm, listener => alarm =>
                  exact(alarm, 'alarms.fired', {name: alarm?.name}).then(listener).catch(error => console.error(error)));
              }
              // WebKit answers `undefined` both when a tab has no listener and when its listener
              // does not reply. Chrome fails the first, which is how extensions that add their
              // script on demand know to add it. `releaseWithPage` answers for each page's listeners,
              // but only of a rebuilt extension (`releases`) is it in every page it can reach.
              const rebuilt = /__vane_worker_entry_/.test(manifest.background?.service_worker);
              if (rebuilt && typeof api.tabs?.sendMessage === 'function') {
                const native = api.tabs.sendMessage.bind(api.tabs);
                Object.defineProperty(api.tabs, 'sendMessage', {configurable: true, enumerable: true, writable: true, value: (tabId, message, options, callback) => {
                  if (typeof options === 'function') [options, callback] = [undefined, options];
                  const send = message => options == null ? native(tabId, message) : native(tabId, message, options);
                  return answer(send(message).then(async reply => {
                    if (reply !== undefined || await send({\#(receiverProbe): true}).catch(() => true) !== undefined) return reply;
                    throw new Error('Could not establish connection. Receiving end does not exist.');
                  }), callback);
                }});
              }
              // Cookies written down in Chrome name its default store '0' and may leave
              // `sameSite` unspecified; WebKit refuses both.
              for (const key of api.cookies ? ['get', 'getAll', 'set', 'remove'] : []) {
                if (typeof api.cookies[key] !== 'function') continue;
                const native = api.cookies[key].bind(api.cookies);
                owners.push(api.cookies);
                Object.defineProperty(api.cookies, key, {configurable: true, value: (details, ...rest) => {
                  if (!details || typeof details !== 'object') return native(details, ...rest);
                  const {storeId, sameSite, ...other} = details;
                  return native({...other, ...(storeId === undefined || storeId === '0' ? {} : {storeId}),
                                 ...(sameSite === undefined || sameSite === 'unspecified' ? {} : {sameSite})}, ...rest);
                }});
              }
              // One hidden page per extension. Chrome validates reasons and justification.
              if (declared.has('offscreen')) {
                define(api, 'offscreen', namespace());
                const reasons = ['TESTING', 'AUDIO_PLAYBACK', 'IFRAME_SCRIPTING', 'DOM_SCRAPING', 'BLOBS', 'DOM_PARSER', 'USER_MEDIA',
                                 'DISPLAY_MEDIA', 'WEB_RTC', 'CLIPBOARD', 'LOCAL_STORAGE', 'WORKERS', 'BATTERY_STATUS', 'MATCH_MEDIA', 'GEOLOCATION'];
                constants(api.offscreen, 'Reason', Object.fromEntries(reasons.map(key => [key, key])));
                define(api.offscreen, 'createDocument', (parameters, callback) => answer((async () => {
                  if (!Array.isArray(parameters?.reasons) || !parameters.reasons.length || !parameters.reasons.every(reason => reasons.includes(reason)))
                    throw new TypeError('offscreen.createDocument needs one or more valid reasons.');
                  if (typeof parameters.justification !== 'string') throw new TypeError('offscreen.createDocument needs a justification.');
                  const root = new URL(api.runtime.getURL('/')), url = new URL(String(parameters.url ?? ''), root);
                  if (url.origin !== root.origin) throw new Error('Offscreen documents must be inside the extension.');
                  await ask('offscreenCreate', {url: url.pathname + url.search + url.hash, reasons: parameters.reasons});
                })(), callback));
                define(api.offscreen, 'hasDocument', callback => answer(ask('offscreenHas'), callback));
                define(api.offscreen, 'closeDocument', callback => answer(ask('offscreenClose').then(() => {}), callback));
              }
              // A devtools_page runs in Vane's Web Inspector, where WebKit gives it panels.create,
              // themeName, onThemeChanged, inspectedWindow (eval, reload, tabId) and
              // network.onNavigated. Chrome's other members, as stand-ins: React DevTools
              // subscribes to elements.onSelectionChanged as it starts. Methods (sidebar panes,
              // getHAR, openResource) stay undefined.
              const devtools = api.devtools;
              if (devtools?.panels) {
                owners.push(devtools.panels);
                // Chrome takes an empty icon and React DevTools passes one; WebKit throws.
                // The extension's own icon stands in.
                const create = devtools.panels.create, icons = manifest.icons ?? {};
                const icon = icons[Object.keys(icons).sort((a, b) => b - a)[0]] ?? 'icon.png';
                // WebKit fires onShown with the panel's window before its page loads, while
                // the frame is still cross-origin (then about:blank); Chrome waits for the page.
                // React and Vue DevTools render into that window at once, so their listeners
                // wait for it, for up to ten seconds; a page that never
                // loads never shows, as in Chrome. WebKit's panel object keeps its native
                // onShown over an own property, so callers get a proxy of it.
                const ready = panelWindow => { try { return panelWindow.location.origin === location.origin && panelWindow.document.readyState === 'complete'; } catch { return false; } };
                const loaded = (panelWindow, run, deadline = Date.now() + 10000) =>
                  ready(panelWindow) ? run() : Date.now() > deadline ? undefined : setTimeout(() => loaded(panelWindow, run, deadline), 20);
                const panels = new WeakMap();
                const settle = panel => {
                  if (!panel?.onShown) return panel;
                  if (panels.has(panel)) return panels.get(panel);
                  const shown = panel.onShown, held = new Map();
                  owners.push(panel, shown);
                  const onShown = Object.freeze({
                    addListener(listener) {
                      if (held.has(listener)) return;
                      held.set(listener, panelWindow => loaded(panelWindow, () => held.has(listener) && listener(panelWindow)));
                      shown.addListener(held.get(listener));
                    },
                    removeListener(listener) { if (held.has(listener)) shown.removeListener(held.get(listener)); held.delete(listener); },
                    hasListener: listener => held.has(listener),
                    hasListeners: () => held.size > 0
                  });
                  const proxy = new Proxy(panel, {get: (target, key) => {
                    if (key === 'onShown') return onShown;
                    const value = Reflect.get(target, key);
                    return typeof value === 'function' ? value.bind(target) : value;
                  }});
                  panels.set(panel, proxy);
                  return proxy;
                };
                if (create) Object.defineProperty(devtools.panels, 'create', {configurable: true, value: function (...args) {
                  if (!args[1]) args[1] = icon;
                  if (typeof args[3] === 'function') { const callback = args[3]; args[3] = panel => callback(settle(panel)); }
                  const result = create.apply(this, args);
                  return typeof result?.then === 'function' ? result.then(settle) : result;
                }});
                for (const key of ['elements', 'sources']) define(devtools.panels, key, Object.freeze({onSelectionChanged: event()}));
              }
              // Chrome calls back with (result, exceptionInfo); WebKit passes one [result,
              // exceptionInfo] array, and nothing when it refuses. React DevTools reads both.
              const inspected = devtools?.inspectedWindow, evaluate = inspected?.eval;
              if (evaluate) {
                owners.push(inspected);
                Object.defineProperty(inspected, 'eval', {configurable: true, value: function (expression, options, callback) {
                  if (typeof options === 'function') [options, callback] = [undefined, options];
                  const result = options == null ? evaluate.call(this, expression) : evaluate.call(this, expression, options);
                  if (typeof callback !== 'function') return result;
                  const fail = error => callback(undefined, {isError: true, code: 'E_FAILED', description: String(error?.message ?? error), details: []});
                  // WebKit's exception info carries its internal key names.
                  Promise.resolve(result).then(answer => {
                    if (!Array.isArray(answer)) return fail('Vane could not inspect this page.');
                    const [value, exception] = answer;
                    callback(value, exception && (({isExceptionKey, valueKey, ...rest}) =>
                      ({...rest, isException: rest.isException ?? isExceptionKey, value: rest.value ?? valueKey}))(exception));
                  }, fail);
                }});
              }
              if (devtools?.network) {
                owners.push(devtools.network);
                define(devtools.network, 'onRequestFinished', event());
              }
              // Vane lists every extension with an action in its toolbar menu.
              if (api.action) define(api.action, 'getUserSettings', callback => reply(callback, {isOnToolbar: true}));
              // Workers, side panels, offscreen documents, popups and extension tabs. Tab and
              // window IDs are WebKit's to give, which the host cannot name: -1. Some WebKit
              // versions answer natively for the contexts they know; Vane adds the rest.
              const nativeContexts = typeof api.runtime.getContexts === 'function' ? api.runtime.getContexts.bind(api.runtime) : null;
              const contexts = async () => {
                const own = await ask('contexts');
                if (!nativeContexts) return own;
                const known = await nativeContexts({}).catch(() => []);
                const urls = new Set(known.map(context => context.documentUrl)), types = new Set(known.map(context => context.contextType));
                return [...known, ...own.filter(context => !urls.has(context.documentUrl) && !(context.contextType === 'BACKGROUND' && types.has('BACKGROUND')))];
              };
              Object.defineProperty(api.runtime, 'getContexts', {configurable: true, value: (filter, callback) => answer(contexts().then(list => list.filter(context =>
                ['contextTypes', 'contextIds', 'documentUrls', 'documentOrigins', 'tabIds', 'windowIds', 'frameIds'].every(key =>
                  !Array.isArray(filter?.[key]) || filter[key].includes(context[key.slice(0, -1)]))
                && (typeof filter?.incognito !== 'boolean' || filter.incognito === context.incognito))), callback)});
              Object.defineProperty(api, Symbol('Vane Chromium API owners'), {value: owners});
              // Vane replaces accepted code at once; no update ever waits for a reload.
              define(api.runtime, 'onUpdateAvailable', event());
              for (const [key, value] of Object.entries(\#(runtimeConstants))) define(api.runtime, key, Object.freeze(value));
              // WebKit rejects `clipboardRead` by name. Reading goes through WebKit's own paste
              // confirmation, as in Safari, so answer it as granted instead of throwing. It also
              // rejects the names of what Vane provides itself: declared, those are granted.
              const permissions = api.permissions;
              if (!safari && permissions && !permissions[Symbol.for('vane.clipboardRead')]) {
                const provided = \#(ownPermissions).filter(name => declared.has(name) && (name !== 'downloads.open' || declared.has('downloads')));
                const strip = request => {
                  const names = Array.isArray(request?.permissions) ? request.permissions : [];
                  const rest = names.filter(name => name !== 'clipboardRead' && !provided.includes(name));
                  return rest.length < names.length ? {...request, permissions: rest} : null;
                };
                const empty = request => !request.permissions.length && !(request.origins ?? []).length;
                // WebKit answers yes, asking nobody and allowing nothing, when a site the extension
                // has is among those it wants: one, of every site. `contains` knows better.
                const contains = permissions.contains?.bind(permissions), native = permissions.request, remove = permissions.remove;
                const allow = wanted => {
                  const before = wanted.origins?.length && wanted.permissions?.length ? permissions.getAll() : null;
                  return native.call(permissions, wanted).then(async granted => {
                    if (!granted || !wanted.origins?.length || await contains(wanted)) return granted;
                    if (await ask('permissions.request', {origins: wanted.origins})) return true;
                    // All or nothing.
                    const held = before && (await before).permissions, extra = held ? wanted.permissions.filter(name => !held.includes(name)) : [];
                    if (extra.length) await remove.call(permissions, {permissions: extra});
                    return false;
                  });
                };
                for (const [key, alone] of [['contains', true], ['request', true], ['remove', false]]) {
                  const original = permissions[key];
                  if (typeof original !== 'function') continue;
                  Object.defineProperty(permissions, key, {configurable: true, value: (request, callback) => {
                    const rest = strip(request);
                    if (key === 'request' && !(rest && empty(rest))) return answer(allow(rest ?? request), callback);
                    if (!rest) return original.call(permissions, request, callback);
                    if (key === 'remove' && request.permissions.some(name => provided.includes(name)))
                      return answer(Promise.reject(new Error('You cannot remove required permissions.')), callback);
                    if (empty(rest)) return reply(callback, alone);
                    return answer(Promise.resolve(original.call(permissions, rest)), callback);
                  }});
                }
                if (typeof permissions.getAll === 'function' && provided.length) {
                  const all = permissions.getAll.bind(permissions);
                  Object.defineProperty(permissions, 'getAll', {configurable: true, value: callback => answer(all().then(held =>
                    ({...held, permissions: [...new Set([...held.permissions ?? [], ...provided])]})), callback)});
                }
                Object.defineProperty(permissions, Symbol.for('vane.clipboardRead'), {value: true});
              }
              // Chrome answers getSelf without the `management` permission.
              define(api, 'management', namespace());
              define(api.management, 'getSelf', callback => reply(callback, {
                id: api.runtime.id, name: localized(manifest.name), shortName: localized(manifest.short_name ?? manifest.name),
                description: localized(manifest.description ?? ''), version: manifest.version, versionName: manifest.version_name,
                type: 'extension', installType: 'normal', enabled: true, mayDisable: true, isApp: false, offlineEnabled: false,
                homepageUrl: manifest.homepage_url ?? '', updateUrl: manifest.update_url,
                optionsUrl: manifest.options_ui?.page ?? manifest.options_page ? api.runtime.getURL(manifest.options_ui?.page ?? manifest.options_page) : '',
                permissions: (manifest.permissions ?? []).filter(name => !name.includes(':') && name !== '<all_urls>'),
                hostPermissions: manifest.host_permissions ?? [],
                icons: Object.entries(manifest.icons ?? {}).map(([size, path]) => ({size: Number(size), url: api.runtime.getURL(path)}))
              }));
              // Notification Center, under the extension's name (`ExtensionNotifications`). Its
              // events reach the worker by a long poll that runs while notifications are up;
              // the host says when to stop (idle), and loads the worker again for a later event.
              const notifications = api.notifications;
              if (declared.has('notifications') && notifications && typeof notifications.create !== 'function') {
                const listeners = {clicked: new Set(), closed: new Set(), buttonClicked: new Set()};
                const worker = typeof ServiceWorkerGlobalScope === 'function' && globalThis instanceof ServiceWorkerGlobalScope;
                // This worker's name: the host hands a click again to a new worker if the old went mid-poll.
                let polling = false, again = false, me = String(Math.random()).slice(2);
                const poll = () => {
                  again = true;
                  if (polling || !worker) return;
                  polling = true;
                  (async () => {
                    while (again) {
                      again = false;
                      for (;;) {
                        const {events = [], idle} = await ask('notifications.next', {worker: me}).catch(() => ({idle: true}));
                        for (const {type, id, byUser, index} of events) for (const listener of [...(listeners[type] ?? [])])
                          try { type === 'closed' ? listener(id, byUser) : type === 'buttonClicked' ? listener(id, index) : listener(id); } catch (error) { console.error(error); }
                        if (idle) break;
                      }
                    }
                    polling = false;
                  })();
                };
                for (const type of Object.keys(listeners)) Object.defineProperty(notifications, 'on' + type[0].toUpperCase() + type.slice(1), {configurable: true, value: Object.freeze({
                  addListener(listener) {
                    if (typeof listener !== 'function') throw new TypeError('Listener must be a function');
                    listeners[type].add(listener);
                    poll();
                  },
                  removeListener(listener) { listeners[type].delete(listener); },
                  hasListener: listener => listeners[type].has(listener),
                  hasListeners: () => listeners[type].size > 0
                })});
                const plain = value => JSON.parse(JSON.stringify(value ?? {}));
                const method = (key, value) => Object.defineProperty(notifications, key, {configurable: true, value});
                method('create', (...args) => {
                  const callback = typeof args.at(-1) === 'function' ? args.pop() : null;
                  const [id, options] = args.length > 1 ? args : [undefined, args[0]];
                  return answer(ask('notifications.create', {id: id == null ? '' : String(id), options: plain(options)})
                    .then(value => { poll(); return value; }), callback);
                });
                method('update', (id, options, callback) => answer(ask('notifications.update', {id: String(id), options: plain(options)}), callback));
                method('clear', (id, callback) => answer(ask('notifications.clear', {id: String(id)}), callback));
                method('getAll', callback => answer(ask('notifications.getAll'), callback));
                method('getPermissionLevel', callback => answer(ask('notifications.getPermissionLevel'), callback));
              }
              define(api.scripting, 'ExecutionWorld', Object.freeze({ISOLATED: 'ISOLATED', MAIN: 'MAIN'}));
              // The in-memory resource table uses package-relative paths, including for
              // scripts declared at runtime. Let WebKit validate the adjusted requests.
              const contentPaths = paths => paths.map(path => {
                if (typeof path !== 'string') return path;
                const relative = path.replace(/^(?:\.\/)+/, '');
                return relative && !relative.startsWith('/') && !relative.includes(':') && !relative.includes('\\') &&
                       !relative.split('/').includes('..') ? relative : path;
              });
              const contentFiles = (options, keys) => {
                if (!options || typeof options !== 'object' || Array.isArray(options)) return options;
                const adjusted = {...options};
                for (const key of keys)
                  if (Array.isArray(adjusted[key])) adjusted[key] = contentPaths(adjusted[key]);
                return adjusted;
              };
              // Scripts added at runtime let go of their pages too (`releaseWithPage`). Only an
              // extension `ExtensionWorkerIdentity.prepare` rebuilt has the resource.
              const release = '\#(releasePath)';
              const releases = options => options && typeof options === 'object' && options.world !== 'MAIN'
                && rebuilt;
              const releasing = (options, key) => releases(options) && Array.isArray(options[key]) && options[key].length
                && !options[key].includes(release) ? {...options, [key]: [release, ...options[key]]} : options;
              const releasingFunction = options => {
                const key = releases(options) && ['func', 'function'].find(key => typeof options[key] === 'function');
                if (!key) return options;
                // WebKit sends the function as its text, which `toString` gives.
                const source = 'function (...args) { (' + releaseWithPage + ')(); return (' + options[key] + ').apply(this, args); }';
                return {...options, [key]: Object.defineProperty(() => {}, 'toString', {value: () => source})};
              };
              for (const key of ['registerContentScripts', 'updateContentScripts']) {
                if (typeof api.scripting?.[key] !== 'function') continue;
                const call = api.scripting[key].bind(api.scripting);
                Object.defineProperty(api.scripting, key, {configurable: true, value: (scripts, ...rest) =>
                  call(Array.isArray(scripts) ? scripts.map(script => releasing(safari ? script : contentFiles(script, ['js', 'css']), 'js')) : scripts, ...rest)});
              }
              if (typeof api.scripting?.getRegisteredContentScripts === 'function') {
                const registered = api.scripting.getRegisteredContentScripts.bind(api.scripting);
                Object.defineProperty(api.scripting, 'getRegisteredContentScripts', {configurable: true, value: (...args) => {
                  const callback = typeof args.at(-1) === 'function' ? args.pop() : null;
                  return answer(registered(...args).then(scripts => scripts.map(script =>
                    Array.isArray(script.js) ? {...script, js: script.js.filter(path => path !== release)} : script)), callback);
                }});
              }
              // WebKit puts a style meant for an embedded frame on the page around it (webkit.org/b/262491),
              // so a script in that frame adds or removes it.
              // ponytail: an author style, which the frame's own inline `!important` beats, also for `origin: 'USER'`.
              const inFrames = api.scripting?.executeScript?.bind(api.scripting);
              const styleFrames = async (call, options, insert) => {
                const {css, files, target} = options, frameIds = target.frameIds.filter(id => id !== 0);
                const sheets = files ? await Promise.all(files.map(async file => (await fetch(runtime.getURL(file))).text())) : [String(css)];
                if (frameIds.length < target.frameIds.length) await call({...options, target: {...target, frameIds: [0]}});
                await inFrames({target: {...target, frameIds}, args: [sheets, insert], func: (sheets, insert) => {
                  const kept = globalThis[Symbol.for('vane.frame.styles')] ??= new Map();
                  for (const css of sheets) {
                    const known = kept.get(css), others = [...document.adoptedStyleSheets].filter(item => item !== known);
                    if (insert) {
                      const sheet = known ?? new CSSStyleSheet();
                      if (!known) { sheet.replaceSync(css); kept.set(css, sheet); }
                      others.push(sheet);
                    } else kept.delete(css);
                    document.adoptedStyleSheets = others;
                  }
                }});
              };
              for (const key of ['executeScript', 'insertCSS', 'removeCSS']) {
                if (typeof api.scripting?.[key] !== 'function' || safari && key !== 'executeScript') continue;
                const call = api.scripting[key].bind(api.scripting);
                Object.defineProperty(api.scripting, key, {configurable: true, value: (options, ...rest) => {
                  const adjusted = safari ? options : contentFiles(options, ['files']);
                  if (key !== 'executeScript')
                    return Array.isArray(adjusted?.target?.frameIds) && adjusted.target.frameIds.some(id => id !== 0)
                      ? answer(styleFrames(call, adjusted, key === 'insertCSS'), rest[0]) : call(adjusted, ...rest);
                  const files = releasing(adjusted, 'files');
                  if (files === adjusted) return call(releasingFunction(adjusted), ...rest);
                  // WebKit answers for every file; Vane's own ends in its name.
                  return answer(call(files).then(results => results.filter(item => item?.result !== release)), rest[0]);
                }});
              }
              // Only the types WebKit accepts in a listener filter: it refuses webtransport and webbundle.
              define(api.webRequest, 'ResourceType', Object.freeze({MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame', STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object', XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media', WEBSOCKET: 'websocket', OTHER: 'other'}));
              // A tab another tab opened. Source frame and process are unknown.
              if (api.webNavigation && api.tabs?.onCreated) define(api.webNavigation, 'onCreatedNavigationTarget', targets(api.tabs));
              const navigation = api.webNavigation;
              if (!safari && declared.has('webNavigation') && navigation?.onCommitted && api.tabs?.onUpdated &&
                  (!navigation.onHistoryStateUpdated || !navigation.onReferenceFragmentUpdated)) {
                // Only use URLs WebKit revealed to this extension. Suspend history changes
                // until a pending navigation commits or fails, keeping the previous document on failure.
                const documents = new Map(), history = new Map(), fragments = new Map(), navigating = new Set();
                let subscription = 0, seeding = false;
                const committed = details => {
                  if (details.frameId !== 0) return;
                  navigating.delete(details.tabId);
                  if (details.url) documents.set(details.tabId, {...details});
                  else documents.delete(details.tabId);
                };
                const started = details => { if (details.frameId === 0) navigating.add(details.tabId); };
                const failed = details => { if (details.frameId === 0) navigating.delete(details.tabId); };
                const removed = tabId => { documents.delete(tabId); navigating.delete(tabId); };
                const matches = (filter, url) => Object.entries(filter).every(([key, value]) => {
                  if (key === 'schemes') return value.includes(url.protocol.slice(0, -1));
                  if (key === 'ports') {
                    const port = Number(url.port || (url.protocol === 'https:' ? 443 : 80));
                    return value.some(item => Array.isArray(item) ? item[0] <= port && port <= item[1] : item === port);
                  }
                  const parts = {host: url.hostname, path: url.pathname, query: url.search.slice(1), url: url.href.split('#')[0]};
                  if (key === 'urlMatches' || key === 'originAndPathMatches') {
                    try { return new RegExp(value).test(key === 'urlMatches' ? parts.url : url.origin + url.pathname); } catch { return false; }
                  }
                  const field = /^(host|path|query|url)(Equals|Contains|Prefix|Suffix)$/.exec(key);
                  if (!field) return false;
                  // Chrome puts a dot before the host here, so '.example.com' finds example.com too.
                  const dotted = field[1] === 'host' && (field[2] === 'Contains' || field[2] === 'Suffix');
                  const text = (dotted ? '.' : '') + parts[field[1]];
                  switch (field[2]) {
                    case 'Equals': return text === value;
                    case 'Contains': return text.includes(value);
                    case 'Prefix': return text.startsWith(value);
                    case 'Suffix': return text.endsWith(value);
                  }
                });
                const updated = (tabId, change, tab) => {
                  if (!change.url || (change.status ?? tab?.status) !== 'loading') return moved(tabId, change);
                  // A new document's address, or one of the page's own: the host knows which.
                  Promise.resolve().then(() => ask('tabs.movedInDocument', {}, tabId))
                    .then(own => { if (own) moved(tabId, change); }).catch(() => {});
                };
                const moved = (tabId, change) => {
                  let doc = documents.get(tabId);
                  // This change can be what woke the worker, or beat `query` to the new address.
                  // The address before it is then unknown; the change itself is not.
                  const unknown = doc ? doc.seeded && change.url === doc.url : seeding;
                  if (navigating.has(tabId) || !(doc || unknown) || !change.url || (change.url === doc?.url && !unknown)) return;
                  let next, previous;
                  try { next = new URL(change.url); previous = unknown ? null : new URL(doc.url); } catch { return; }
                  if (previous ? next.protocol !== previous.protocol || next.host !== previous.host : !/^https?:$/.test(next.protocol)) return;
                  const sameDocument = previous ? next.href.split('#')[0] === previous.href.split('#')[0] : next.hash !== '';
                  const listeners = sameDocument ? fragments : history;
                  if (!doc) documents.set(tabId, doc = {});
                  doc.seeded = false;
                  doc.url = change.url;
                  const details = {tabId, frameId: 0, parentFrameId: -1, frameType: 'outermost_frame',
                    url: change.url, timeStamp: Date.now(), ...(doc.documentId ? {documentId: doc.documentId} : {})};
                  for (const [listener, filters] of [...listeners]) try {
                    if (!filters || filters.some(filter => matches(filter, next))) listener({...details});
                  } catch (error) { console.error(error); }
                };
                const sources = [[navigation.onCommitted, committed], [navigation.onBeforeNavigate, started], [navigation.onErrorOccurred, failed],
                  [api.tabs.onUpdated, updated], [api.tabs.onRemoved, removed]].filter(([source]) => source)
                  // WebKit's own, not the ones below that ask how each page came about.
                  .map(([source, handler]) => ({handler, add: source.addListener.bind(source), remove: source.removeListener.bind(source)}));
                const changes = listeners => Object.freeze({
                  addListener(listener, filter) {
                    if (typeof listener !== 'function') throw new TypeError('Listener must be a function');
                    if (!history.size && !fragments.size) {
                      for (const {add, handler} of sources) add(handler);
                      // Workers can start after a tab committed. Never overwrite a newer commit.
                      const token = ++subscription;
                      if (api.tabs.query) {
                        seeding = true;
                        api.tabs.query({}).then(tabs => {
                          if (token !== subscription) return;
                          seeding = false;
                          for (const {id, url} of tabs)
                            if (url && !documents.has(id)) documents.set(id, {url, seeded: true});
                        }).catch(() => { if (token === subscription) seeding = false; });
                      }
                    }
                    listeners.set(listener, filter?.url);
                  },
                  removeListener(listener) {
                    if (listeners.delete(listener) && !history.size && !fragments.size) {
                      for (const {remove, handler} of sources) remove(handler);
                      ++subscription; documents.clear(); navigating.clear();
                    }
                  },
                  hasListener: listener => listeners.has(listener),
                  hasListeners: () => listeners.size !== 0
                });
                define(navigation, 'onHistoryStateUpdated', changes(history));
                define(navigation, 'onReferenceFragmentUpdated', changes(fragments));
              }
              // WebKit leaves out how the page came about, and lets go of a tab's badge on every load:
              // an extension that gives it back after a reload waits for `transitionType`. Asked as the
              // page sets off, since `onCommitted` cannot wait: extensions clear the last page's state
              // there, before the new page's script speaks.
              // ponytail: a page that commits before the answer counts as a link, as one typed always does.
              if (!safari && declared.has('webNavigation') && navigation?.onCommitted && navigation.onBeforeNavigate) {
                const target = navigation.onCommitted, transitions = new Map(), listeners = new WeakMap();
                owners.push(target, navigation.onBeforeNavigate);
                let asking = false;
                const setsOff = ({tabId, frameId}) => {
                  if (frameId !== 0) return;
                  transitions.delete(tabId);
                  ask('tabs.transition', {}, tabId).then(how => transitions.set(tabId, how)).catch(() => {});
                };
                for (const key of ['addListener', 'removeListener', 'hasListener']) {
                  const call = target[key].bind(target);
                  Object.defineProperty(target, key, {configurable: true, value: (listener, ...args) => {
                    if (key === 'addListener' && typeof listener === 'function' && !listeners.has(listener)) {
                      if (!asking) navigation.onBeforeNavigate.addListener(setsOff);
                      asking = true;
                      listeners.set(listener, details => listener({transitionType: details.frameId === 0 ? 'link' : 'auto_subframe', transitionQualifiers: [],
                                                                   ...(details.frameId === 0 ? transitions.get(details.tabId) : {}), ...details}));
                    }
                    return call(listeners.get(listener) ?? listener, ...args);
                  }});
                }
              }
              if (navigation) define(navigation, 'onTabReplaced', event());
              // WebKit refuses a whole listener filter over one ws:// or wss:// pattern, which
              // Chrome accepts. Drop those patterns and keep the rest of the listener.
              for (const key of ['onBeforeRequest', 'onBeforeSendHeaders', 'onSendHeaders', 'onHeadersReceived', 'onAuthRequired',
                                 'onResponseStarted', 'onBeforeRedirect', 'onCompleted', 'onErrorOccurred']) {
                const target = api.webRequest?.[key];
                if (typeof target?.addListener !== 'function') continue;
                owners.push(target);
                const add = target.addListener.bind(target);
                Object.defineProperty(target, 'addListener', {configurable: true, value: (listener, filter, ...rest) => {
                  const urls = filter?.urls?.filter?.(url => !/^wss?:/i.test(url));
                  if (!urls || urls.length === filter.urls.length) return add(listener, filter, ...rest);
                  if (urls.length) return add(listener, {...filter, urls}, ...rest);
                }});
              }
              const rules = api.declarativeNetRequest;
              if (!safari) {
                // WebKit can reject disabling an already disabled list. Reconcile against
                // live state, serializing overlapping updates in this extension world.
                const resources = manifest.declarative_net_request?.rule_resources;
                // Observe, rather than replace, the native Promise. Chained updates
                // can start another compile as soon as the previous one resolves.
                const trackUpdate = result => {
                  if (!Array.isArray(resources) || typeof result?.then !== 'function') return result;
                  let started;
                  try { started = ask('rules.begin').catch(() => false); } catch { return result; }
                  const finish = () => started.then(active => active && ask('rules.end')).catch(() => {});
                  result.then(finish, finish);
                  return result;
                };
                if (Array.isArray(resources) && typeof rules?.getEnabledRulesets === 'function' &&
                    typeof rules.updateEnabledRulesets === 'function' && !rules[Symbol.for('vane.rulesets')]) {
                  const ids = new Set(resources.map(resource => resource.id));
                  const update = rules.updateEnabledRulesets.bind(rules);
                  let pending = Promise.resolve();
                  Object.defineProperty(rules, 'updateEnabledRulesets', {configurable: true, value: (...args) => {
                    const [options, callback] = args;
                    const {enableRulesetIds = [], disableRulesetIds = []} = options ?? {};
                    if (!options || typeof options !== 'object' || Array.isArray(options) || args.length > 2 ||
                        (callback !== undefined && typeof callback !== 'function') ||
                        ![enableRulesetIds, disableRulesetIds].every(list => Array.isArray(list) && list.every(id => ids.has(id))))
                      return update(...args);
                    const enable = new Set(enableRulesetIds), disable = new Set(disableRulesetIds);
                    const result = pending.then(async () => {
                      const active = new Set(await rules.getEnabledRulesets());
                      // Chrome applies disables first, then enables.
                      const add = [...enable].filter(id => !active.has(id));
                      const remove = [...disable].filter(id => active.has(id) && !enable.has(id));
                      if (!add.length && !remove.length) return;
                      // WebKit saves only the lists an update names, and once any is saved a relaunch turns on
                      // no others: the ones the manifest turns on would stay off. So name those that are on too,
                      // unless that passes WebKit's limit of 50, which counts them twice.
                      const on = resources.filter(({id, enabled}) => enabled && active.has(id) && !remove.includes(id)).map(({id}) => id);
                      const kept = active.size - remove.length + add.length + on.length > 50 ? [] : on;
                      try { await trackUpdate(update({enableRulesetIds: [...add, ...kept], disableRulesetIds: remove})); }
                      catch (error) {
                        // A failed update turns off every list it named.
                        if (kept.length) await update({enableRulesetIds: kept}).catch(() => {});
                        throw error;
                      }
                    });
                    pending = result.catch(() => {});
                    return answer(result, callback);
                  }});
                  Object.defineProperty(rules, Symbol.for('vane.rulesets'), {value: true});
                }
                if (typeof rules?.getEnabledRulesets === 'function' &&
                    rules.getDisabledRuleIds === undefined && rules.updateStaticRules === undefined) {
                  // WebKit can toggle whole rulesets but has no per-rule disabled state.
                  const validate = options => {
                    if (typeof options?.rulesetId !== 'string' || !Array.isArray(resources) ||
                        !resources.some(set => set?.id === options.rulesetId)) throw new Error('Unknown static ruleset.');
                  };
                  define(rules, 'getDisabledRuleIds', (options, callback) => answer((async () => {
                    validate(options);
                    return [];
                  })(), callback));
                  define(rules, 'updateStaticRules', (options, callback) => answer((async () => {
                    validate(options);
                    const {enableRuleIds = [], disableRuleIds = []} = options;
                    if (!Array.isArray(enableRuleIds) || !Array.isArray(disableRuleIds))
                      throw new TypeError('Expected arrays of static rule IDs.');
                    if (enableRuleIds.length || disableRuleIds.length)
                      throw new Error('WebKit does not support changing individual static rules.');
                  })(), callback));
                }
                // This common Chrome end-of-path pattern requires alternation, which
                // WebKit rejects. An optional query or fragment matches the same URLs.
                const suffix = String.raw`(?:\?.*|#.*|$)`;
                // Expand small, greedy repetitions of a single character class. The
                // content blocker supports repeated atoms and optional atoms, but not braces.
                const tokens = /(\[(?:\\.|[^\]\\])*\]|\\.|.)(?:\{([1-9]\d?)(?:,([1-9]\d?))?\}(?!\?))?/gs;
                const webKitRule = rule => {
                  const regex = rule?.condition?.regexFilter;
                  if (typeof regex !== 'string') return rule;
                  const hasSuffix = regex.endsWith(suffix);
                  if (!hasSuffix && !regex.includes('{')) return rule;
                  try { new RegExp(regex); } catch { return rule; }
                  let result = regex;
                  if (hasSuffix) {
                    const prefix = regex.slice(0, -suffix.length);
                    try { new RegExp(prefix); } catch { return rule; }
                    result = prefix + '(?:[?#].*)?$';
                  }
                  result = result.replace(tokens, (token, atom, start, end = start) => {
                    const min = Number(start), max = Number(end);
                    if (!start || max < min || max > 32 || !(atom.startsWith('[') || atom === '\\d')) return token;
                    const klass = atom === '\\d' ? '[0-9]' : atom;
                    return klass.repeat(min) + (klass + '?').repeat(max - min);
                  });
                  return result === regex ? rule : {...rule, condition: {...rule.condition, regexFilter: result}};
                };
                // WebKit refuses alternation, and one refused rule rejects the whole update. A rule
                // with `a|b` is stored as one rule per alternative: the first keeps the rule's ID,
                // the others are tagged and take IDs from 2^30 up
                // (WebKit stores 32-bit IDs, so there is no range Chrome extensions cannot use).
                // ponytail: at most 8 parts, no quantified group and no rule ID from 2^27 up; past
                // that WebKit still refuses it. An extension's own ID could meet a part's only above 2^30.
                const maxParts = 8;
                const splittable = id => Number.isSafeInteger(id) && id > 0 && id < 2 ** 27;
                const partID = (id, part) => 2 ** 30 + id * (maxParts - 1) + part - 1;
                const alternatives = regex => {
                  const token = /\\.|\[(?:\\.|[^\]\\])*\]|\(\?:|\(\?|[^]/y;
                  const read = () => token.exec(regex)?.[0];
                  let next = read();
                  const sequence = () => {
                    const done = [];
                    let open = [''];
                    for (; next !== undefined && next !== ')'; next = read()) {
                      if (next === '|') { done.push(...open); open = ['']; continue; }
                      if (next === '(?') return [];
                      let choices = [next];
                      if (next === '(' || next === '(?:') {
                        const group = next;
                        next = read();
                        choices = sequence().map(choice => group + choice + ')');
                        if (choices.length > 1 && /[*+?{]/.test(regex[token.lastIndex] ?? '')) return [];
                      }
                      open = open.flatMap(start => choices.map(choice => start + choice));
                      if (!open.length || done.length + open.length > maxParts) return [];
                    }
                    return [...done, ...open];
                  };
                  return sequence();
                };
                const splitRule = rule => {
                  const regex = rule?.condition?.regexFilter;
                  if (typeof regex !== 'string' || !regex.includes('|') || !splittable(rule.id)) return [rule];
                  // Chrome's RE2 reads `[]a]` and `[[:alpha:]]` as one class; JavaScript does not.
                  if (/\[\^?\]|\[:\^?[a-z]+:\]/.test(regex)) return [rule];
                  // Parts that both match would append twice, and dropping a branch renumbers captures.
                  const {requestHeaders, responseHeaders, redirect} = rule.action ?? {};
                  if (redirect?.regexSubstitution !== undefined ||
                      [requestHeaders, responseHeaders].some(list => Array.isArray(list) && list.some(header => header?.operation === 'append')))
                    return [rule];
                  try { new RegExp(regex); } catch { return [rule]; }
                  const parts = alternatives(regex);
                  if (parts.length < 2) return [rule];
                  return parts.map((regexFilter, part) => ({...rule, id: part ? partID(rule.id, part) : rule.id,
                    condition: {...rule.condition, regexFilter}, ...(part ? {vaneRulePart: true} : {})}));
                };
                // The rules WebKit gets for one of the extension's. Any change keeps the original to read back.
                const webKitRules = original => splitRule(matchableTypes(webKitRule(original))).map(rule =>
                  rule?.vaneRulePart || rule?.condition === original?.condition ? rule : {...rule, vaneCondition: original.condition});
                const joinRules = list => list.filter(rule => !rule.vaneRulePart).map(rule => {
                  const {vaneCondition: condition, ...stored} = rule;
                  return condition === undefined ? rule : {...stored, condition};
                });
                const withParts = ids => [...ids, ...ids.filter(splittable)
                  .flatMap(id => Array.from({length: maxParts - 1}, (_, part) => partID(id, part + 1)))];
                // WebKit rejects an entire update if any rule targets only types its content
                // blocker cannot match, and never applies a rule listing several beside others.
                const unmatchedResourceTypes = new Set(['object', 'csp_report', 'webtransport', 'webbundle']);
                const actionTypes = new Set(['allow', 'block', 'modifyHeaders', 'redirect', 'upgradeScheme']);
                const canMatch = rule => {
                  const condition = rule?.condition;
                  const types = condition?.resourceTypes;
                  // Leave malformed entries to native validation, including a conflicting exclusion.
                  return !Number.isSafeInteger(rule?.id) || rule.id < 1 || !actionTypes.has(rule?.action?.type) ||
                    condition?.excludedResourceTypes !== undefined ||
                    !Array.isArray(types) || !types.length || !types.every(type => unmatchedResourceTypes.has(type));
                };
                // WebKit ignores `tabIds` and `responseHeaders`, so a rule that names a tab or a kind of
                // response but no address would act on every page: Zotero's import rules sent each one to
                // Zotero's own page.
                // ponytail: one that names an address, or the extension's own requests (tab -1), still goes
                // through, for that address in every tab.
                const actsOnEveryPage = rule => {
                  const {tabIds, responseHeaders, urlFilter, regexFilter, requestDomains, initiatorDomains, domains} = rule?.condition ?? {};
                  const forTabs = Array.isArray(tabIds) && tabIds.length > 0 && !tabIds.includes(-1);
                  const forResponses = Array.isArray(responseHeaders) && responseHeaders.length > 0;
                  if (!forTabs && !forResponses || requestDomains || initiatorDomains || domains) return false;
                  if (regexFilter === undefined) return /^\|?(https?)?[:/*|]*$/.test(urlFilter ?? '');
                  try { return ['http://a.test/', 'https://b.example/c?d=1'].every(url => new RegExp(regexFilter).test(url)); }
                  catch { return false; }
                };
                const matchableTypes = rule => {
                  const condition = rule?.condition, types = condition?.resourceTypes;
                  if (condition?.excludedResourceTypes !== undefined || !Array.isArray(types)) return rule;
                  const resourceTypes = types.filter(type => !unmatchedResourceTypes.has(type));
                  return !resourceTypes.length || resourceTypes.length === types.length ? rule
                    : {...rule, condition: {...condition, resourceTypes}};
                };
                // WebKit can return every rule when none of the requested IDs
                // exist. Never report unrelated rules as matches in either store.
                for (const key of ['getDynamicRules', 'getSessionRules']) {
                  if (typeof rules?.[key] !== 'function') continue;
                  const get = rules[key].bind(rules);
                  Object.defineProperty(rules, key, {configurable: true, value: (...args) => {
                    const [filter, callback] = args;
                    // `getSessionRules(callback)`: the filter is optional.
                    if (args.length === 1 && typeof filter === 'function') return answer(get().then(joinRules), filter);
                    if (args.length > 2 || (callback !== undefined && typeof callback !== 'function')) return get(...args);
                    if (!Array.isArray(filter?.ruleIds) || !filter.ruleIds.length)
                      return answer((filter === undefined ? get() : get(filter)).then(joinRules), callback);
                    const ids = new Set(filter.ruleIds);
                    return answer(get(filter).then(list => joinRules(list.filter(rule => ids.has(rule.id)))), callback);
                  }});
                }
                for (const key of ['updateDynamicRules', 'updateSessionRules']) {
                  if (typeof rules?.[key] !== 'function') continue;
                  const update = rules[key].bind(rules);
                  Object.defineProperty(rules, key, {configurable: true, value: (...args) => {
                    if (Array.isArray(args[0]?.addRules)) {
                      args[0] = {...args[0], addRules: args[0].addRules.filter(rule => canMatch(rule) && !actsOnEveryPage(rule)).flatMap(webKitRules)};
                    }
                    if (Array.isArray(args[0]?.removeRuleIds)) args[0] = {...args[0], removeRuleIds: withParts(args[0].removeRuleIds)};
                    return trackUpdate(update(...args));
                  }});
                }
                // Ad blockers drop a rule this refuses, so ask about the pattern the updates would store.
                // ponytail: alternation still reads as unsupported. Splitting it depends on the rule's
                // action, which this call does not say, and one refused rule rejects a whole update.
                if (typeof rules?.isRegexSupported === 'function') {
                  const supported = rules.isRegexSupported.bind(rules);
                  Object.defineProperty(rules, 'isRegexSupported', {configurable: true, value: (options, ...rest) =>
                    supported(typeof options?.regex !== 'string' ? options
                      : {...options, regex: webKitRule({condition: {regexFilter: options.regex}}).condition.regexFilter}, ...rest)});
                }
              }
              define(rules, 'RuleActionType', Object.freeze({BLOCK: 'block', REDIRECT: 'redirect', ALLOW: 'allow', UPGRADE_SCHEME: 'upgradeScheme', MODIFY_HEADERS: 'modifyHeaders', ALLOW_ALL_REQUESTS: 'allowAllRequests'}));
              // WebKit sets no static rule limit, only 50 enabled rulesets. Answer Chrome's
              // guaranteed minimum so an extension's budget check passes.
              // ponytail: constant, not net of enabled rules; WebKit would accept more anyway.
              define(rules, 'GUARANTEED_MINIMUM_STATIC_RULES', 30000);
              define(rules, 'getAvailableStaticRuleCount', callback => reply(callback, 30000));
              define(rules, 'HeaderOperation', Object.freeze({APPEND: 'append', SET: 'set', REMOVE: 'remove'}));
              define(rules, 'ResourceType', Object.freeze({MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame', STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object', XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media', WEBSOCKET: 'websocket', WEBTRANSPORT: 'webtransport', WEBBUNDLE: 'webbundle', OTHER: 'other'}));
              // An extension page framed in a website runs in the site's web process, where
              // WebKit refuses `tabs` calls and kills the process for trying. Vane's frame
              // script (`frameScript`) sends them here instead; the worker makes them with
              // the sender's own tab. The extension's listeners never see these messages.
              const relayKey = '\#(frameRelayKey)';
              const isWorker = typeof ServiceWorkerGlobalScope !== 'undefined' && globalThis instanceof ServiceWorkerGlobalScope;
              let relayListeners;
              if (isWorker) {
                const origin = new URL(runtime.getURL('')).origin;
                const framed = sender => Number.isInteger(sender?.tab?.id) && typeof sender.url === 'string' && sender.url.startsWith(origin);
                const relayed = message => message !== null && typeof message === 'object' && Object.hasOwn(message, relayKey);
                // A frame reaches only its own tab, in any of that tab's frames.
                const ownTab = (sender, tabId) => {
                  if (!framed(sender)) throw new Error('Only a framed extension page can use the frame relay');
                  if (tabId !== sender.tab.id) throw new Error('A framed extension page can only reach its own tab');
                };
                relayListeners = [(message, sender, sendResponse) => {
                  if (!relayed(message)) return;
                  Promise.resolve().then(() => {
                    switch (message[relayKey]) {
                      case 'tab': ownTab(sender, sender?.tab?.id); return sender.tab;
                      case 'send': ownTab(sender, message.tabId); return api.tabs.sendMessage(message.tabId, message.message, message.options ?? {});
                      default: throw new Error('Unknown request');
                    }
                  }).then(value => sendResponse({value}), error => sendResponse({error: String(error?.message ?? error)}));
                  return true;
                }, port => {
                  if (typeof port?.name !== 'string' || !port.name.startsWith(relayKey)) return;
                  let target;
                  try {
                    const {tabId, name, frameId} = JSON.parse(port.name.slice(relayKey.length));
                    ownTab(port.sender, tabId);
                    target = api.tabs.connect(tabId, {...(name !== undefined ? {name} : {}), ...(Number.isInteger(frameId) ? {frameId} : {})});
                  } catch { port.disconnect(); return; }
                  target.onMessage.addListener(message => port.postMessage(message));
                  port.onMessage.addListener(message => target.postMessage(message));
                  target.onDisconnect.addListener(() => port.disconnect());
                  port.onDisconnect.addListener(() => target.disconnect());
                }];
              }
              hideFrameRelay(runtime, owners, relayListeners);
              // The rest of Chrome's shape, last so the answers above win: enums, constants and
              // events (which never fire) of each namespace the extension already has, WebKit's
              // or a stand-in. Code that reads them at its top level no longer stops there.
              // No namespace is invented: `chrome.userScripts` existing is
              // how extensions choose what to call, and an empty one would mislead them.
              for (const [path, {enums = {}, constants: values = {}, events = []}] of Object.entries(\#(shape))) {
                const owner = path.split('.').reduce((parent, key) => parent?.[key], api);
                // A frozen stand-in (identity, tabGroups) is complete as it is.
                if (owner === undefined || owner === null || typeof owner !== 'object' && typeof owner !== 'function' || !Object.isExtensible(owner)) continue;
                owners.push(owner);
                for (const [key, value] of Object.entries(enums)) constants(owner, key, value);
                for (const [key, value] of Object.entries(values)) {
                  const current = owner[key];
                  // A stand-in answers any capitalised key with an empty enum; a constant replaces it.
                  if (current === undefined || typeof current === 'object' && current !== null && !Object.keys(current).length)
                    Object.defineProperty(owner, key, {configurable: true, value});
                }
                for (const key of events) define(owner, key, event());
              }
            } catch (error) { console.error(error); }
          }
        })();
        """#

    /// Marks the frame relay's messages and port names; see `frameScript`.
    nonisolated static let frameRelayKey = "__vaneFrameRelay:"

    /// JS `hideFrameRelay(runtime, keep, own)`: the extension's `runtime.onMessage` and
    /// `onConnect` listeners skip the frame relay's messages and ports, in every context that
    /// runs it (`script`, `frameScript`). `own` are the worker's relay listeners, added
    /// unwrapped and left out of `hasListeners`. Once per event; `keep` holds the wrappers.
    nonisolated static let hideFrameRelay = #"""
        const hideFrameRelay = (runtime, keep, own) => {
          const relayKey = '\#(frameRelayKey)';
          const onMessage = runtime?.onMessage, onConnect = runtime?.onConnect;
          if (!onMessage || !onConnect || onMessage[relayKey] || !Object.isExtensible(onMessage) || !Object.isExtensible(onConnect)) return;
          keep.push(runtime, onMessage, onConnect);
          Object.defineProperty(onMessage, relayKey, {value: true});
          const events = [[onMessage, message => message !== null && typeof message === 'object' && Object.hasOwn(message, relayKey), own?.[0]],
            [onConnect, port => typeof port?.name === 'string' && port.name.startsWith(relayKey), own?.[1]]];
          for (const [event, skip, relay] of events) {
            if (relay) event.addListener(relay);
            const wrapped = new WeakMap(), added = new Set();
            for (const key of ['addListener', 'removeListener', 'hasListener']) {
              if (typeof event[key] !== 'function') continue;
              const call = event[key].bind(event);
              Object.defineProperty(event, key, {configurable: true, value: (listener, ...args) => {
                if (typeof listener !== 'function') return call(listener, ...args);
                if (key === 'addListener' && !wrapped.has(listener))
                  wrapped.set(listener, function (first, ...rest) { if (!skip(first)) return listener.call(this, first, ...rest); });
                if (key === 'addListener') added.add(listener);
                if (key === 'removeListener') added.delete(listener);
                return call(wrapped.get(listener) ?? listener, ...args);
              }});
            }
            if (relay && typeof event.hasListeners === 'function')
              Object.defineProperty(event, 'hasListeners', {configurable: true, value: () => added.size > 0});
          }
        };
        """#

    /// An extension page framed in a website (an overlay or picker) runs in the site's web
    /// process. WebKit takes a `tabs` call from there for a forged one and kills the
    /// process, and the site with it. Chrome extensions ask such a frame's tab with
    /// `tabs.getCurrent` and reach the page's content script with `tabs.connect`, so the
    /// frame sends those to the extension's worker (`script`), which makes them for its tab.
    /// Every extension frame, framed or not, also hides the relay from its own listeners.
    // ponytail: getCurrent, connect and sendMessage only; other privileged calls from such
    // a frame still end its page.
    nonisolated static let frameScript = #"""
        ;(() => {
          if (!/-extension:$/.test(location.protocol)) return;
          (\#(releaseWithPage))();
          \#(hideFrameRelay)
          const keep = [];
          // WebKit weakly caches nested API wrappers; keep these and their replacements.
          Object.defineProperty(globalThis, Symbol('Vane frame relay'), {value: keep});
          for (const api of new Set([globalThis.chrome, globalThis.browser]))
            try { hideFrameRelay(api?.runtime, keep); } catch (error) { console.error(error); }
          if (window.top === window) return;
          const ancestors = location.ancestorOrigins;
          if (!ancestors?.length || ancestors[ancestors.length - 1] === location.origin) return;
          const key = '\#(frameRelayKey)';
          // `withLastError` without its `tabs.create` fallback, a call that would end this page.
          const withLastError = (error, callback) => {
            const message = String(error?.message ?? error ?? 'Unknown error'), lastError = Object.freeze({message});
            let checked = false;
            const restore = [];
            for (const runtime of new Set([globalThis.chrome?.runtime, globalThis.browser?.runtime])) {
              if (!runtime) continue;
              try {
                const previous = Object.getOwnPropertyDescriptor(runtime, 'lastError');
                Object.defineProperty(runtime, 'lastError', {configurable: true, get: () => { checked = true; return lastError; }});
                restore.push([runtime, previous]);
              } catch {}
            }
            try { callback(); } finally {
              for (const [runtime, previous] of restore)
                try { if (previous) Object.defineProperty(runtime, 'lastError', previous); else delete runtime.lastError; } catch {}
              if (!checked) console.error('Unchecked runtime.lastError: ' + message);
            }
          };
          for (const api of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              const runtime = api?.runtime, tabs = api?.tabs;
              if (typeof runtime?.sendMessage !== 'function' || !tabs || !Object.isExtensible(tabs)) continue;
              // Only an MV3 service worker answers the relay (`script`); elsewhere leave WebKit's.
              // ponytail: a Safari app extension's worker skips the relay too, so a getCurrent or
              // sendMessage from its framed page fails with "Receiving end does not exist".
              const manifest = runtime.getManifest?.();
              if (manifest?.manifest_version !== 3 || !manifest.background?.service_worker) continue;
              keep.push(tabs);
              const ask = request => runtime.sendMessage({[key]: request.op, ...request}).then(reply => {
                if (reply === null || typeof reply !== 'object') throw new Error('Could not establish connection. Receiving end does not exist.');
                if ('error' in reply) throw new Error(reply.error);
                return reply?.value;
              });
              const answer = (promise, callback) => {
                if (typeof callback !== 'function') return promise;
                promise.then(value => callback(value), error => withLastError(error, callback));
              };
              Object.defineProperty(tabs, 'getCurrent', {configurable: true, value: callback =>
                answer(ask({op: 'tab'}).then(tab => tab ?? undefined), callback)});
              Object.defineProperty(tabs, 'sendMessage', {configurable: true, value: (tabId, message, ...rest) => {
                const callback = typeof rest.at(-1) === 'function' ? rest.pop() : undefined;
                return answer(ask({op: 'send', tabId, message, options: rest[0]}), callback);
              }});
              Object.defineProperty(tabs, 'connect', {configurable: true, value: (tabId, info = {}) => {
                const port = runtime.connect({name: key + JSON.stringify({tabId, name: info.name, frameId: info.frameId})});
                // The extension's code sees a port with the name it asked for. Not frozen:
                // extensions keep their own state on their ports.
                const wrapper = {name: info.name ?? '', sender: undefined,
                  postMessage: message => port.postMessage(message), disconnect: () => port.disconnect()};
                const relay = (source, pass) => {
                  const listeners = new Map();
                  return Object.freeze({
                    addListener(listener) {
                      if (listeners.has(listener)) return;
                      const call = (...args) => listener(...pass(...args));
                      listeners.set(listener, call);
                      source.addListener(call);
                    },
                    removeListener(listener) { const call = listeners.get(listener); listeners.delete(listener); if (call) source.removeListener(call); },
                    hasListener: listener => listeners.has(listener),
                    hasListeners: () => listeners.size > 0
                  });
                };
                wrapper.onMessage = relay(port.onMessage, message => [message, wrapper]);
                wrapper.onDisconnect = relay(port.onDisconnect, () => [wrapper]);
                return wrapper;
              }});
            } catch (error) { console.error(error); }
          }
        })();
        """#

    /// Websites an extension lists in `externally_connectable` message it as Chrome has
    /// them: `chrome.runtime.sendMessage(id, …)`. WebKit offers the same calls on every
    /// page as `browser` only, so sign-ins such as claude.ai's never reach the extension.
    /// Only matching pages get `chrome`; elsewhere `window.chrome` stays undefined.
    /// WebKit also answers a message to an extension that isn't installed with
    /// `undefined`, which claude.ai takes for success from Anthropic's internal build
    /// before ever trying the store one. Chrome fails it, and so does this `chrome`.
    // ponytail: patterns are read when a tab's web view is made; a tab open before an
    // install gets them from its next web view.
    nonisolated static func webPageScript(_ extensions: [(id: String, manifest: [String: Any])]) -> String? {
        let entries: [[Any]] = extensions.compactMap { id, manifest in
            let patterns = ((manifest["externally_connectable"] as? [String: Any])?["matches"] as? [String] ?? [])
                .compactMap(pageRegex).sorted()
            return patterns.isEmpty ? nil : [id, patterns]
        }
        guard !entries.isEmpty, let json = try? JSONSerialization.data(withJSONObject: entries, options: .sortedKeys) else { return nil }
        return """
            ;(() => {
              const native = globalThis.browser?.runtime;
              if (globalThis.chrome !== undefined || typeof native?.sendMessage !== 'function') return;
              // Match patterns never see the fragment: `/app` still matches `/app#settings`.
              const url = location.href.split('#')[0];
              const ids = \(String(decoding: json, as: UTF8.self))
                .filter(([, patterns]) => patterns.some(pattern => new RegExp(pattern).test(url))).map(([id]) => id);
              if (!ids.length) return;
              let lastError;
              const settle = (promise, callback) => {
                if (typeof callback !== 'function') return promise;
                promise.then(value => callback(value), error => {
                  lastError = {message: error?.message ?? String(error)};
                  try { callback(); } finally { lastError = undefined; }
                });
              };
              const runtime = Object.freeze({
                sendMessage(id, message, ...rest) {
                  const callback = typeof rest.at(-1) === 'function' ? rest.pop() : undefined;
                  return settle(ids.includes(id) ? native.sendMessage(id, message, ...rest)
                    : Promise.reject(new Error('Could not establish connection. Receiving end does not exist.')), callback);
                },
                connect: (...args) => native.connect(...args),
                get lastError() { return lastError; }
              });
              Object.defineProperty(globalThis, 'chrome', {configurable: true, writable: true, value: Object.freeze({runtime})});
            })();
            """
    }

    /// A match pattern (`https://*.claude.ai/*`) as a regular expression over a page URL.
    nonisolated static func pageRegex(_ pattern: String) -> String? {
        guard let range = pattern.range(of: "://") else { return nil }
        let scheme = pattern[..<range.lowerBound], rest = pattern[range.upperBound...]
        guard ["*", "http", "https"].contains(scheme), let slash = rest.firstIndex(of: "/") else { return nil }
        let host = String(rest[..<slash]), path = String(rest[slash...])
        // Chrome refuses a wildcard for every host here; so does Vane, or every site would get `chrome`.
        // ponytail: a dot after `*.` refuses `*.com`; a public-suffix list would also refuse `*.co.uk`.
        guard !host.isEmpty, !host.dropFirst().contains("*"),
              !host.hasPrefix("*") || (host.hasPrefix("*.") && host.dropFirst(2).contains(".")) else { return nil }
        let escape = NSRegularExpression.escapedPattern(for:)
        let hostRegex = host.hasPrefix("*.") ? "([^/:]+\\.)?" + escape(String(host.dropFirst(2))) : escape(host)
        let pathRegex = path.split(separator: "*", omittingEmptySubsequences: false).map { escape(String($0)) }.joined(separator: ".*")
        return "^" + (scheme == "*" ? "https?" : String(scheme)) + "://" + hostRegex + "(:\\d+)?" + pathRegex + "$"
    }

    /// One question the stand-ins ask the host over `bridgePath`.
    struct Request {
        let operation: String
        let arguments: [String: Any]

        /// Only the owning extension's bridge URL is a request; anything else is a tab.
        nonisolated init?(_ url: URL?, base: URL) {
            guard let url, url.scheme == base.scheme, url.host == base.host, url.port == base.port,
                  url.path == bridgePath,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems else { return nil }
            // `URLSearchParams` writes a space as `+`, which Foundation leaves alone.
            func value(_ name: String) -> String? {
                items.first { $0.name == name }?.value?.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            guard let operation = value("op") else { return nil }
            self.operation = operation
            arguments = value("args").flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            } ?? [:]
        }
    }

    /// The bridge's reply: `{value}`, or `{error}` for the stand-in to throw.
    nonisolated static func reply(_ result: Result<Any, any Error>) -> String {
        let object: [String: Any] = switch result {
        case .success(let value): ["value": value]
        case .failure(let error): ["error": error.localizedDescription]
        }
        // A tab title cut mid-emoji holds a lone UTF-16 surrogate, which JSONSerialization
        // refuses: write it as U+FFFD rather than fail the whole call.
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]))
            ?? (try? JSONSerialization.data(withJSONObject: wellFormed(object), options: [.fragmentsAllowed]))
            ?? Data(#"{"error":"Vane could not encode its answer."}"#.utf8)
        return marker + String(decoding: data, as: UTF8.self)
    }

    nonisolated private static func wellFormed(_ value: Any) -> Any {
        switch value {
        case let text as String: return String(decoding: Array(text.utf8), as: UTF8.self)
        case let object as [String: Any]: return object.mapValues { wellFormed($0) }
        case let list as [Any]: return list.map { wellFormed($0) }
        default: return value
        }
    }

    static func configure(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
            forMainFrameOnly: true, in: .page))
        // An extension page's own frames hide the frame relay from their listeners too.
        configuration.userContentController.addUserScript(WKUserScript(source: frameScript, injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: .page))
    }
}

/// The sockets extension workers open through the gaps' `WebSocket`, one table per host.
@MainActor final class ExtensionWebSockets {
    private struct Socket { let owner: ObjectIdentifier; let task: URLSessionWebSocketTask }
    private let profileID: UUID
    private let sessions = ProfileSessions { .ephemeral }
    private var sockets: [Int: Socket] = [:]
    private var nextID = 0
    /// Each extension's running worker, by the id it made up when it started. A worker WebKit
    /// stopped leaves its sockets open and polled by no one; its successor's first open
    /// closes them, so the server does not keep talking to the dead one.
    // ponytail: a stopped worker's sockets stay until the next one opens a socket or the
    // extension unloads; close sockets nobody polls if one that never reconnects matters.
    private var workers: [ObjectIdentifier: String] = [:]
    private static let perExtension = 32

    init(profileID: UUID) { self.profileID = profileID }

    /// `ws.open` → `{id, protocol}` once connected; `ws.next` → `{data}` (text), `{binary}`
    /// (base64) or, once, the close `{code, reason, clean}`; `ws.send` (`data` or `binary`)
    /// and `ws.close` → null.
    // ponytail: the extension's cookies stay behind; its own token travels in its messages.
    func answer(_ operation: String, _ arguments: [String: Any], origin: String, owner: ObjectIdentifier) async throws -> Any? {
        if operation == "ws.open" {
            guard let url = (arguments["url"] as? String).flatMap(URL.init(string:)), ["ws", "wss"].contains(url.scheme) else {
                throw ExtensionHost.Failure("Invalid WebSocket URL.")
            }
            let worker = arguments["worker"] as? String ?? ""
            if workers[owner] != worker {
                close(owner: owner)
                workers[owner] = worker
            }
            guard sockets.values.filter({ $0.owner == owner }).count < Self.perExtension else {
                throw ExtensionHost.Failure("Too many WebSockets are open.")
            }
            var request = URLRequest(url: url)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            if let protocols = arguments["protocols"] as? [String], !protocols.isEmpty {
                request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
            }
            let task = sessions.session(for: profileID).webSocketTask(with: request)
            task.maximumMessageSize = 64 << 20
            nextID += 1
            let id = nextID
            sockets[id] = Socket(owner: owner, task: task)
            task.resume()
            // The first pong proves the handshake is done: the open event.
            do {
                // Foundation can call a ping's handler twice when the connection drops while
                // it waits (seen: a pong, then "Software caused connection abort"). Only the
                // first call counts.
                let once = OSAllocatedUnfairLock(initialState: false)
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                    task.sendPing { error in
                        guard once.withLock({ called in defer { called = true }; return !called }) else { return }
                        if let error { done.resume(throwing: error) } else { done.resume() }
                    }
                }
            } catch { sockets[id] = nil; task.cancel(); throw error }
            let accepted = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") ?? ""
            return ["id": id, "protocol": accepted]
        }
        guard let id = (arguments["id"] as? NSNumber)?.intValue, let socket = sockets[id], socket.owner == owner else {
            throw ExtensionHost.Failure("The WebSocket is closed.")
        }
        switch operation {
        case "ws.send":
            if let binary = arguments["binary"] as? String {
                guard let data = Data(base64Encoded: binary) else { throw ExtensionHost.Failure("Invalid WebSocket frame.") }
                try await socket.task.send(.data(data))
            } else {
                try await socket.task.send(.string(arguments["data"] as? String ?? ""))
            }
            return NSNull()
        case "ws.close":
            let code = URLSessionWebSocketTask.CloseCode(rawValue: (arguments["code"] as? NSNumber)?.intValue ?? 1000) ?? .normalClosure
            socket.task.cancel(with: code, reason: (arguments["reason"] as? String).map { Data($0.utf8) })
            // A `ws.next` in flight keeps its own copy and still reports the close.
            sockets[id] = nil
            return NSNull()
        case "ws.next":
            do {
                switch try await socket.task.receive() {
                case .string(let text): return ["data": text]
                case .data(let data): return ["binary": data.base64EncodedString()]
                @unknown default: return ["data": ""]
                }
            } catch {
                sockets[id] = nil
                let code = socket.task.closeCode
                return ["code": code == .invalid ? 1006 : code.rawValue, "clean": code != .invalid,
                        "reason": String(decoding: socket.task.closeReason ?? Data(), as: UTF8.self)]
            }
        default:
            return nil
        }
    }

    /// An unloaded extension's sockets close with it.
    func close(owner: ObjectIdentifier) {
        for (id, socket) in sockets where socket.owner == owner {
            socket.task.cancel(with: .goingAway, reason: nil)
            sockets[id] = nil
        }
        workers[owner] = nil
    }
}
