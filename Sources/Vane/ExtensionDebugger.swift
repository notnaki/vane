import AppKit
import SwiftUI
import WebKit

/// `chrome.debugger` for system WebKit, which has no such API: the part of the Chrome
/// DevTools Protocol that page-driving extensions use, answered by the host with public
/// WebKit calls. Also `runtime.getContexts`. Vendor resources remain unchanged.
@MainActor package enum ExtensionDebuggerAPI {
    /// Never a resource: the host consumes this URL before anything can load it.
    package nonisolated static let bridgePath = "/__vane_bridge__"
    package nonisolated static let permission = "debugger"

    /// Required, not optional: the install review is where the user accepts it.
    package nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        (manifest["permissions"] as? [String])?.contains(permission) == true
    }

    package struct Request {
        package let operation: String
        package let values: [String: String]

        /// Only the owning extension's bridge URL is a request; anything else is a tab.
        /// `path` is another bridge's, such as `ExtensionTabGroupsAPI.bridgePath`.
        package nonisolated init?(_ url: URL?, base: URL, path: String = bridgePath) {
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

    /// DOM `code` to the Mac virtual key code WebKit derives it back from.
    nonisolated package static let keyCodes: [String: UInt16] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
        "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19,
        "Digit3": 20, "Digit4": 21, "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
        "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33, "KeyI": 34, "KeyP": 35,
        "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40, "Semicolon": 41, "Backslash": 42, "Comma": 43,
        "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51,
        "Escape": 53, "NumpadEnter": 76, "F5": 96, "F6": 97, "F7": 98, "F3": 99, "F8": 100, "F9": 101, "F11": 103,
        "F10": 109, "F12": 111, "Home": 115, "PageUp": 116, "Delete": 117, "F4": 118, "End": 119, "F2": 120,
        "PageDown": 121, "F1": 122, "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126
    ]

    /// What AppKit puts in `characters` for keys that type nothing.
    nonisolated package static let functionCharacters: [String: Int] = [
        "Enter": 0x0D, "NumpadEnter": 0x03, "Tab": 0x09, "Backspace": 0x7F, "Escape": 0x1B, "Delete": NSDeleteFunctionKey,
        "ArrowUp": NSUpArrowFunctionKey, "ArrowDown": NSDownArrowFunctionKey, "ArrowLeft": NSLeftArrowFunctionKey,
        "ArrowRight": NSRightArrowFunctionKey, "Home": NSHomeFunctionKey, "End": NSEndFunctionKey,
        "PageUp": NSPageUpFunctionKey, "PageDown": NSPageDownFunctionKey, "F1": NSF1FunctionKey, "F2": NSF2FunctionKey,
        "F3": NSF3FunctionKey, "F4": NSF4FunctionKey, "F5": NSF5FunctionKey, "F6": NSF6FunctionKey, "F7": NSF7FunctionKey,
        "F8": NSF8FunctionKey, "F9": NSF9FunctionKey, "F10": NSF10FunctionKey, "F11": NSF11FunctionKey, "F12": NSF12FunctionKey
    ]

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
    /// Whether the user lets this extension drive tabs that are not on screen, from its
    /// page in Extensions. Off unless they turn it on.
    package static func reachesBackground(_ context: WKWebExtensionContext) -> Bool {
        UserDefaults.vane.bool(forKey: backgroundKey + "." + (context.baseURL.host ?? ""))
    }

    /// Where a page driven in the background lives when no window holds it: a window that
    /// is never ordered in. A view needs a window to take events and be captured; this one
    /// is never seen, never key and in no accessibility tree. The page card takes the page
    /// back the moment the user shows its tab (a view has one superview), and the session's
    /// end lets it go. The sidebar row's glyph is the page's notice meanwhile.
    // ponytail: one window for every such page. Events are handed to each web view
    // directly, so pages never compete for hit-testing or first responder.
    private static let stage: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        return window
    }()

    /// The window `web` takes background events in: the one it is in, else the stage. None
    /// while some host holds it out of a window (a rebuild, a Space switch): that host
    /// will show it again, and must find it where it left it.
    package static func stage(_ web: WKWebView) -> NSWindow? {
        if let window = web.window { return window }
        guard web.superview == nil else { return nil }
        // A page never shown has no size; this is the stage's, a common laptop viewport.
        if web.frame.isEmpty { web.frame = stage.contentView?.bounds ?? .zero }
        stage.contentView?.addSubview(web)
        return stage
    }

    /// Takes `web` off the stage, if it is there.
    package static func unstage(_ web: WKWebView?) {
        if let web, web.superview === stage.contentView { web.removeFromSuperview() }
    }

    /// Whether `web` is the page the user is looking at, under the pill that names its
    /// driver and stops it. Nothing else is driven: not a page kept hidden behind the one
    /// showing, not a tab in the background, not a Peek (which has no pill).
    package static func isShowing(_ web: WKWebView) -> Bool {
        guard let host = web.superview as? WebHost, host.web === web, host.showsDebuggerPill else { return false }
        return web.window?.isVisible == true && !web.isOutOfSight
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

    @Published package var sessions: [Session] = [] {
        didSet {
            Self.driven.subtract(oldValue.map(\.tabID))
            Self.driven.formUnion(sessions.map(\.tabID))
        }
    }
    /// Every profile's driven tabs. A tab an extension is driving is in use, on screen or
    /// not, and is never suspended under it.
    package private(set) static var driven = Set<Tab.ID>()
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
    /// A page driven in the background leaves the stage.
    package func release(_ session: Session) {
        session.tab?.existingWeb?.evaluateJavaScript(ExtensionDebuggerAPI.armDragGuard(false), in: nil, in: .defaultClient)
        ExtensionDebuggerAPI.unstage(session.tab?.existingWeb)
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
    @Environment(\.controlActiveState) private var activeState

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
                .onAppear { if activeState != .inactive { axAnnounce("\(name) is controlling this tab") } }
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
