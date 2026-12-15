import AppKit
import SwiftUI
import WebKit

/// `chrome.debugger` for system WebKit, which has no such API: the part of the Chrome
/// DevTools Protocol that page-driving extensions use, answered by the host with public
/// WebKit calls. Also `runtime.getContexts`. Vendor resources remain unchanged.
@MainActor package enum ExtensionDebuggerAPI {
    /// Never a resource: the host consumes this URL before anything can load it.
    nonisolated static let bridgePath = "/__vane_bridge__"
    package nonisolated static let permission = "debugger"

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

    /// Required, not optional: the install review is where the user accepts it.
    package nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        (manifest["permissions"] as? [String])?.contains(permission) == true
    }

    package struct Request {
        package let operation: String
        package let values: [String: String]

        /// Only the owning extension's bridge URL is a request; anything else is a tab.
        /// `path` is another bridge's, such as `ExtensionTabGroupsAPI.bridgePath`.
        nonisolated init?(_ url: URL?, base: URL, path: String = bridgePath) {
            guard let url, url.scheme == base.scheme, url.host == base.host, url.port == base.port,
                  url.path == path,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems else { return nil }
            // `URLSearchParams` writes a space as `+`, which Foundation leaves alone.
            var values: [String: String] = [:]
            for item in items {
                values[item.name] = (item.value ?? "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            guard let operation = values["op"] else { return nil }
            self.operation = operation
            self.values = values
        }
    }

    /// A protocol failure in Chrome's shape: `lastError.message` is this JSON.
    package nonisolated static func failure(_ code: Int, _ message: String) -> ExtensionHost.Failure {
        let data = try? JSONSerialization.data(withJSONObject: ["code": code, "message": message], options: [.sortedKeys])
        return ExtensionHost.Failure(data.map { String(decoding: $0, as: UTF8.self) } ?? message)
    }

    /// Key events Vane made for an extension. WebKit hands a key the page left alone back
    /// to the application (`NSApp.sendEvent`), where every key monitor, Vane's shortcuts
    /// and the main menu would take it as the user's. It is dropped on arrival there,
    /// ahead of them all. Held weakly, by identity.
    private static let synthesized = NSHashTable<NSEvent>(options: [.weakMemory, .objectPointerPersonality])
    static func isSynthesized(_ event: NSEvent) -> Bool { synthesized.contains(event) }
    package static func markSynthesized(_ event: NSEvent) {
        _ = guardsApplication
        synthesized.add(event)
    }

    // Local event monitors run inside `sendEvent`, newest first, so no monitor is early
    // enough; the method itself is. Exchanged once, when the first key is synthesized.
    // ponytail: a swizzle, because the application object is not always Vane's to subclass
    // (the test host makes its own). An `NSApplication` subclass is the plainer form.
    private static let guardsApplication: Void = {
        guard let original = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.sendEvent(_:))),
              let guarded = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.vaneSendEvent(_:))) else { return }
        method_exchangeImplementations(original, guarded)
    }()

    /// Every tab's main frame runs this at document start, in Vane's isolated world: a drag
    /// the page would start from a synthesized press becomes an AppKit drag session, which
    /// follows the real pointer. The listener is the window's first, so no listener of the
    /// page's can stop the event short of it. Armed by a synthesized press (`armDragGuard`)
    /// and disarmed by the release that follows, in the page, in event order. A count, not
    /// a flag: the next press may be announced before the last release has arrived.
    // ponytail: the main frame only; a draggable link inside a frame still starts a
    // session. Refusing the session in AppKit needs a web view subclass and WebKit's
    // drag-end bookkeeping; that is the upgrade.
    nonisolated static let dragGuard = """
        globalThis.__vaneDragGuard = {on: 0};
        addEventListener('dragstart', event => { if (__vaneDragGuard.on > 0) event.preventDefault(); }, true);
        addEventListener('mouseup', event => { if (event.isTrusted && event.button === 0 && __vaneDragGuard.on > 0) __vaneDragGuard.on--; }, true);
        """
    package nonisolated static func armDragGuard(_ on: Bool) -> String {
        "globalThis.__vaneDragGuard && (__vaneDragGuard.on \(on ? "+= 1" : "= 0")); 0"
    }

    /// A URL's origin as `location.origin` writes it: an IPv6 host keeps its brackets.
    package nonisolated static func origin(of url: URL) -> String {
        let host = url.host ?? ""
        return (url.scheme ?? "") + "://" + (host.contains(":") ? "[\(host)]" : host) + (url.port.map { ":\($0)" } ?? "")
    }

    package nonisolated static let backgroundKey = "debuggerBackgroundTabs"
    /// Whether the user lets this extension script tabs that are not on screen, from its
    /// page in Extensions. Off unless they turn it on.
    package static func reachesBackground(_ context: WKWebExtensionContext) -> Bool {
        UserDefaults.vane.bool(forKey: backgroundKey + "." + (context.baseURL.host ?? ""))
    }

    /// Whether `web` is the page the user is looking at, under the pill that names its
    /// driver and stops it. Nothing else is driven: not a page kept hidden behind the one
    /// showing, not a tab in the background, not a Peek (which has no pill).
    package static func isShowing(_ web: WKWebView) -> Bool {
        guard let host = web.superview as? WebHost, host.web === web, host.showsDebuggerPill else { return false }
        return web.window?.isVisible == true && !web.isHiddenOrHasHiddenAncestor
    }
}

extension NSApplication {
    /// `sendEvent(_:)` once exchanged, so the call below is the original.
    @objc fileprivate dynamic func vaneSendEvent(_ event: NSEvent) {
        if event.type == .keyDown, ExtensionDebuggerAPI.isSynthesized(event) { return }
        vaneSendEvent(event)
    }
}

/// The answer to one bridge call: the "tab" `tabs.create` resolves to. It is in no
/// window and no query; its URL is the extension's own, so the extension may read its
/// title, which is the JSON.
@MainActor package final class ExtensionBridgeReply: NSObject, WKWebExtensionTab {
    private let location: URL
    fileprivate var json = "null"
    /// Until WebKit has read the answer, or this passes: a call whose caller went away is
    /// never read, and must not hold the object for as long as the extension is loaded.
    fileprivate var busyUntil = Date.distantPast

    fileprivate init(base: URL) { location = base.appendingPathComponent(String(ExtensionDebuggerAPI.bridgePath.dropFirst())) }

    package func url(for context: WKWebExtensionContext) -> URL? { location }

    /// WebKit reads this once, as the call resolves; the object then serves another call,
    /// so WebKit's table of tabs it has seen does not grow by one per command.
    package func title(for context: WKWebExtensionContext) -> String? {
        DispatchQueue.main.async { [self] in busyUntil = .distantPast }
        return json
    }
}

/// One profile's debugger sessions: which extension drives which tab, the commands they
/// send, and the events they are owed.
@MainActor package final class ExtensionDebugger: ObservableObject {
    package final class Session {
        package let context: WKWebExtensionContext
        package private(set) weak var tab: Tab?
        package let tabID: Tab.ID
        /// The extension's own id for the tab, echoed in events and `getTargets`.
        package let label: Int

        package init(context: WKWebExtensionContext, tab: Tab, label: Int) {
            self.context = context
            self.tab = tab
            tabID = tab.id
            self.label = label
        }
    }

    @Published package var sessions: [Session] = []
    /// When each tab was last driven, and by which extension (its host): how
    /// `ExtensionTabGroups.dissolveIdle` tells a finished session's group.
    package var used: [Tab.ID: (owner: String, at: Date)] = [:]
    private let profileID: UUID
    private var replies: [ObjectIdentifier: [ExtensionBridgeReply]] = [:]
    package private(set) var logs: [ObjectIdentifier: (next: Int, items: [(sequence: Int, item: [String: Any])])] = [:]
    package private(set) var waiters: [ObjectIdentifier: [UUID: CheckedContinuation<Void, Never>]] = [:]
    package var eventNumber = 0
    /// How long one WebKit call may take before the command fails instead of hanging.
    package var patience: TimeInterval = 30
    package var crowdedPollDelay: TimeInterval = 1
    /// How long an answer WebKit has not read keeps its reply object to itself.
    var replyPatience: TimeInterval = 30

    init(profileID: UUID) { self.profileID = profileID }

    package func session(on tab: Tab.ID) -> Session? { sessions.first { $0.tabID == tab } }

    /// A bridge call. `runtime.getContexts` is answered here; the rest, `chrome.debugger`
    /// itself, by VaneExtensions (`ExtensionHooks.debuggerRequest`).
    func handle(_ request: ExtensionDebuggerAPI.Request, tab shim: ExtTab?, panels: [ExtensionSidePanel],
                for context: WKWebExtensionContext) async throws -> ExtensionBridgeReply {
        if request.operation == "contexts" { return reply(contexts(of: context, panels: panels), for: context) }
        return try await ExtensionHooks.debuggerRequest(self, request, shim, context)
    }

    /// Also answers the tab group bridge's calls; see ExtensionTabGroups.swift.
    package func reply(_ result: Any, for context: WKWebExtensionContext) -> ExtensionBridgeReply {
        let key = ObjectIdentifier(context)
        let now = Date()
        let reply = replies[key]?.first { $0.busyUntil <= now } ?? {
            let reply = ExtensionBridgeReply(base: context.baseURL)
            replies[key, default: []].append(reply)
            return reply
        }()
        let data = try? JSONSerialization.data(withJSONObject: ["result": result], options: [.fragmentsAllowed, .sortedKeys])
        reply.json = data.map { String(decoding: $0, as: UTF8.self) } ?? #"{"result":null}"#
        reply.busyUntil = now.addingTimeInterval(replyPatience)
        return reply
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

    // MARK: Events and lifetime

    package func wait(_ key: ObjectIdentifier) async {
        let id = UUID()
        await withCheckedContinuation { continuation in
            waiters[key, default: [:]][id] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(25))
                self?.waiters[key]?.removeValue(forKey: id)?.resume()
            }
        }
    }

    private func emit(_ item: [String: Any], to context: WKWebExtensionContext) {
        let key = ObjectIdentifier(context)
        var log = logs[key] ?? (0, [])
        log.items.append((log.next, item))
        log.next += 1
        if log.items.count > 256 { log.items.removeFirst(log.items.count - 256) }
        logs[key] = log
        for waiter in (waiters.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }

    private func end(_ session: Session, reason: String) {
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        sessions.remove(at: index)
        release(session)
        emit(["tabId": session.label, "reason": reason], to: session.context)
    }

    /// The page gets its own drags back, had a press not been released; see `ExtensionDebuggerAPI.dragGuard`.
    package func release(_ session: Session) {
        session.tab?.existingWeb?.evaluateJavaScript(ExtensionDebuggerAPI.armDragGuard(false), in: nil, in: .defaultClient)
    }

    /// The banner's Stop: the user takes the tab back.
    func stop(_ session: Session) { end(session, reason: "canceled_by_user") }

    /// A session lasts as long as its tab is held by one of the profile's windows.
    func sync() {
        guard !sessions.isEmpty else { return }
        let held = Set(TabStore.all.filter { $0.profileID == profileID }.flatMap { $0.everyTab.map(\.id) })
        for session in sessions where session.tab == nil || !held.contains(session.tabID) { end(session, reason: "target_closed") }
    }

    func forget(_ context: WKWebExtensionContext) {
        let key = ObjectIdentifier(context)
        for session in sessions where session.context === context { release(session) }
        sessions.removeAll { $0.context === context }
        logs[key] = nil
        replies[key] = nil
        for waiter in (waiters.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }
}

/// Chrome's "is debugging this browser" bar, as a pill over each page being driven: who
/// is driving it, and the user's way to take it back. One per pane in a split.
struct ExtensionDebuggerBanner: View {
    @ObservedObject var debugger: ExtensionDebugger
    let host: ExtensionHost
    let tab: Tab.ID
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let session = debugger.session(on: tab)
        ZStack {
            if let session {
                let name = session.context.webExtension.displayName ?? "An extension"
                HStack(spacing: Look.pillGlyphGap) {
                    if let icon = host.icon(session.context, for: nil) {
                        Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                            .frame(width: Look.rowIcon, height: Look.rowIcon)
                            .accessibilityHidden(true)
                    }
                    Text("\(name) is controlling this tab").font(Look.caption).lineLimit(1).truncationMode(.middle)
                    Button("Stop") { debugger.stop(session) }
                        .buttonStyle(.plain).font(Look.caption.weight(.semibold))
                        .padding(.horizontal, Look.pillGlyphGap).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.1), in: .capsule)
                        .contentShape(.capsule)
                        .fixedSize()
                        .help("Stop \(name) controlling this tab")
                }
                .padding(.leading, Look.rowInset).padding(.trailing, 5).padding(.vertical, 5)
                .background(Look.panelFill, in: .capsule)
                .overlay { Capsule().strokeBorder(Color(nsColor: .separatorColor)) }
                // A narrow pane shortens the name; Stop keeps its size.
                .padding(.bottom, Look.inset).padding(.horizontal, Look.inset)
                .accessibilityElement(children: .contain)
                .id(ObjectIdentifier(session))
                .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session.map(ObjectIdentifier.init))
    }
}

/// The sidebar's word for the same thing: a glyph on the row of a tab an extension is
/// driving, on screen or not, beside the speaker and in its style.
struct ExtensionDebuggerRowGlyph: View {
    @ObservedObject var debugger: ExtensionDebugger
    /// A split's row speaks for every pane in it.
    let tabs: [Tab.ID]
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let session = debugger.sessions.first { tabs.contains($0.tabID) }
        ZStack {
            if let session {
                let name = session.context.webExtension.displayName ?? "An extension"
                Image(systemName: "cursorarrow.rays")
                    .font(Look.rowGlyph)
                    .frame(width: Look.rowTarget, height: Look.rowTarget)
                    .vaneTooltip("\(name) is controlling this tab")
                    .accessibilityLabel("Controlled by \(name)")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session.map(ObjectIdentifier.init))
    }
}
