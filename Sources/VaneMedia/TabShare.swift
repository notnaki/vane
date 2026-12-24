import AppKit
import CoreMedia
import SwiftUI
import VideoToolbox
import WebKit
import vane

/// Tab sharing for `getDisplayMedia`, as Chrome has it and WebKit does not: Vane's own
/// picker with Tab, Window and Entire Screen; a tab's picture that keeps coming while you
/// use other tabs; and, when asked for, only that page's sound.
///
/// The picture is the window server's own, of the window the page is in, cropped to the page
/// (`TabShareCapture`), at 60 frames a second unless the site asks for fewer. Where that
/// would show anything but the page, or cannot run, it is `WKWebView.takeSnapshot` instead.
/// Either is encoded to H.264 on the hardware encoder and handed to the asking page as
/// base64, where WebCodecs decodes it into a `VideoTrackGenerator` track (`TabShareScripts`).
/// No Screen Recording permission is involved, as there is none in Chrome. The sound is the
/// shared page's own audio graph, copied off by the tap half of `TabShareScripts`, relayed
/// through here.
///
/// Everything reaches a page as the reply to a message it sent: the asking page pulls video
/// and sound (`pull`), each tapping frame waits to be told to tap (`wait`). Nothing is ever
/// evaluated in a page to feed it, so no page is handed a user gesture by a share.
///
/// A shared tab out of sight must keep drawing, which a hidden web view does not: it goes to
/// a stage of its own instead (`ShareStage`), and `TabShares.busy` keeps it out of suspension.
@MainActor enum TabShareService {
    // MARK: - Wiring

    package static func install() {
        TabShareHooks.install = { TabShareScripts.install(on: $0) }
        TabShareHooks.attach = { attach($0, to: $1) }
        TabShareHooks.documentEnded = { documentEnded($0) }
        TabShareHooks.released = { released($0) }
        TabShareHooks.mainResponse = { tab, response in
            staged[tab.id] = (response?.url, displayCaptureAllowed(response, origin: response?.url))
        }
        TabShareHooks.responseAbandoned = { staged[$0.id] = nil }
        TabShareHooks.prompt = { window in pickers[ObjectIdentifier(window)] }
        TabShares.stop = { stop($0) }
        TabShares.shareInstead = { retarget($0, to: $1) }
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        let controller = web.configuration.userContentController
        controller.add(Gesture(tab), contentWorld: TabShareScripts.gestureWorld, name: TabShareScripts.gestureName)
        controller.addScriptMessageHandler(Bridge(tab, tap: false), contentWorld: .page, name: TabShareScripts.requestName)
        controller.addScriptMessageHandler(Bridge(tab, tap: true), contentWorld: .page, name: TabShareScripts.tapName)
    }

    private final class Gesture: NSObject, WKScriptMessageHandler {
        private weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                // Only the user's own click or key counts.
                guard let tab, let web = tab.existingWeb, message.webView === web, tab.hasRecentUserInput,
                      TabShareService.mayAsk(message.frameInfo, in: tab) else { return }
                gestures[tab.id] = .now
            }
        }
    }

    /// The reply form, so every answer is the promise the page is awaiting.
    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        private weak var tab: Tab?
        private let tap: Bool
        init(_ tab: Tab, tap: Bool) { self.tab = tab; self.tap = tap }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            MainActor.assumeIsolated {
                guard let tab, !tab.tornDown, message.webView === tab.existingWeb,
                      let body = message.body as? [String: Any], let op = body["op"] as? String
                else { replyHandler(nil, nil); return }
                let reply: Reply = { replyHandler($0, nil) }
                if tap { TabShareService.tap(op, body, message: message, tab: tab, reply: reply); return }
                TabShareService.request(op, body, message: message, tab: tab, reply: reply)
            }
        }
    }

    typealias Reply = @MainActor (Any?) -> Void

    // MARK: - State

    /// When each tab's isolated world last saw a click.
    private static var gestures: [UUID: ContinuousClock.Instant] = [:]
    /// The live capture behind each `TabShares.Session`.
    static var captures: [UUID: Capture] = [:]
    /// Each tab's frames with an audio graph, oldest first.
    static var audioFrames: [UUID: [AudioFrame]] = [:]
    /// Tabs whose page's Permissions Policy refuses `display-capture`.
    private static var policies: [UUID: Bool] = [:]
    /// Each tab's next document's policy, from its response, until that document commits.
    private static var staged: [UUID: (url: URL?, allowed: Bool)] = [:]
    /// What each tab's document lets a page it is shared with know of it, until it goes.
    private static var handles: [UUID: CaptureHandle] = [:]
    /// Each back/forward entry's policy, for a page that comes back from the back/forward
    /// cache with no response of its own.
    private static let entryPolicies = NSMapTable<WKBackForwardListItem, NSNumber>.weakToStrongObjects()
    /// Windows with a picker up: one at a time, as with every other site question, and
    /// what `SitePermissions.activePrompt` reports so nothing else stacks on it.
    private static var pickers: [ObjectIdentifier: SitePermissionPrompt] = [:]
    private static var nextSource = 0

    #if DEBUG
    /// Requests whose answer is still being worked out.
    static var pendingAsksForTesting = 0
    /// Fixtures answer the picker themselves: no popover, nothing on screen.
    static var chooserForTesting: ((Request) async -> Choice)?
    #endif

    /// What the page asked for, as the picker needs it.
    struct Request {
        let requester: Tab
        let site: String
        let candidates: [Tab]
        let wantsAudio: Bool
        let preferCurrentTab: Bool
        /// The pane `displaySurface` asks to start on.
        var pane: TabSharePicker.Pane = .tab
        /// `monitorTypeSurfaces: "exclude"` takes Entire Screen away.
        var screens = true
        /// The candidates as they are now: the picker's list follows tabs opening, closing and
        /// changing while it is up.
        var live: (@MainActor () -> [Tab])?
    }

    enum Choice {
        case tab(Tab, audio: Bool)
        /// Window or Entire Screen: WebKit's own call, and the macOS picker.
        case system
        case cancel
    }

    // MARK: - Frames

    /// The frame's identity across messages (`_WKFrameHandle`, which compares by frame ID),
    /// and its document's. respondsToSelector-guarded SPI; without it a frame is known by
    /// the token its script made.
    static func handle(_ frame: WKFrameInfo) -> AnyHashable? {
        object(frame, "_handle").map(AnyHashable.init)
    }

    static func document(_ frame: WKFrameInfo) -> AnyHashable? {
        object(frame, "_documentIdentifier").map(AnyHashable.init)
    }

    private static func object(_ frame: WKFrameInfo, _ name: String) -> NSObject? {
        let selector = NSSelectorFromString(name)
        guard frame.responds(to: selector) else { return nil }
        return frame.perform(selector)?.takeUnretainedValue() as? NSObject
    }

    private static func sameFrame(_ a: WKFrameInfo, _ b: WKFrameInfo) -> Bool {
        if let x = handle(a), let y = handle(b) { return x == y }
        return a.isMainFrame == b.isMainFrame && sameOrigin(a.securityOrigin, b.securityOrigin)
    }

    private static func sameOrigin(_ a: WKSecurityOrigin, _ b: WKSecurityOrigin) -> Bool {
        a.protocol == b.protocol && a.host == b.host && a.port == b.port
    }

    /// The main frame, or a frame of the same origin as the page on screen — the committed
    /// document, not WebKit's `url`, which already names a provisional destination — as
    /// `display-capture`'s default allowlist (`self`) has it.
    static func mayAsk(_ frame: WKFrameInfo, in tab: Tab) -> Bool {
        if frame.isMainFrame { return true }
        guard let url = tab.currentURL else { return false }
        return sameOrigin(frame.securityOrigin, url)
    }

    static func sameOrigin(_ origin: WKSecurityOrigin, _ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return false }
        let port = url.port ?? 0
        return origin.protocol.lowercased() == scheme && origin.host.lowercased() == host
            && (origin.port == port || (origin.port == 0 && port == 0)
                || (origin.port == 0 && defaultPort(scheme) == port) || (port == 0 && defaultPort(scheme) == origin.port))
    }

    private static func defaultPort(_ scheme: String?) -> Int? {
        switch scheme?.lowercased() {
        case "https", "wss": 443
        case "http", "ws": 80
        default: nil
        }
    }

    /// `Permissions-Policy: display-capture=…` (and the older `Feature-Policy`) on the
    /// page's own response, as Chrome reads them: `*`, `self`, the page's own origin, or an
    /// inner list of those, with any parameters (`;report-to=…`) ignored. `()` and anything
    /// else that does not name the page refuse it.
    static func displayCaptureAllowed(_ response: HTTPURLResponse?, origin url: URL?) -> Bool {
        guard let response else { return true }
        func names(_ item: Substring) -> Bool {
            let item = item.trimmingCharacters(in: .whitespaces)
            if item == "*" || item.lowercased() == "self" || item == "'self'" { return true }
            let quoted = item.count >= 2 && (item.hasPrefix("\"") && item.hasSuffix("\"") || item.hasPrefix("'") && item.hasSuffix("'"))
            let text = quoted ? String(item.dropFirst().dropLast()) : item
            guard let url, let them = URL(string: text), them.host() != nil else { return false }
            return them.scheme?.lowercased() == url.scheme?.lowercased() && them.host()?.lowercased() == url.host()?.lowercased()
                && (them.port ?? defaultPort(them.scheme)) == (url.port ?? defaultPort(url.scheme))
        }
        if let header = response.value(forHTTPHeaderField: "Permissions-Policy") {
            // A structured-field dictionary: a key given twice means its last value.
            var verdict: Bool?
            for member in header.split(separator: ",") {
                let parts = member.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "display-capture" else { continue }
                var value = parts[1].trimmingCharacters(in: .whitespaces)[...]
                if value.hasPrefix("(") {
                    guard let close = value.firstIndex(of: ")") else { verdict = false; continue }
                    value = value[value.index(after: value.startIndex)..<close]
                    verdict = value.split(separator: " ").contains(where: names)
                } else {
                    // A bare item, with its parameters cut off.
                    verdict = names(value.split(separator: ";", maxSplits: 1).first ?? "")
                }
            }
            if let verdict { return verdict }
        }
        if let header = response.value(forHTTPHeaderField: "Feature-Policy") {
            for member in header.split(separator: ";") {
                let words = member.split(separator: " ")
                guard words.first?.lowercased() == "display-capture" else { continue }
                return words.dropFirst().contains(where: names)
            }
        }
        return true
    }

    // MARK: - The request

    private static func request(_ op: String, _ body: [String: Any], message: WKScriptMessage, tab: Tab, reply: @escaping Reply) {
        guard let web = tab.existingWeb, mayAsk(message.frameInfo, in: tab) else { reply(nil); return }
        if op == "request" {
            #if DEBUG
            pendingAsksForTesting += 1
            #endif
            Task { @MainActor in
                let answer = await ask(body, message: message, tab: tab, web: web)
                #if DEBUG
                pendingAsksForTesting -= 1
                #endif
                reply(answer)
            }
            return
        }
        if op == "handle" { setHandle(body, from: message.frameInfo, of: tab); reply(nil); return }
        // Everything else names a share this very frame asked for.
        guard let id = (body["id"] as? String).flatMap(UUID.init), let capture = captures[id],
              capture.session.requester === tab, sameFrame(capture.frame, message.frameInfo)
        else { reply(op == "pull" ? ["ended": true] : nil); return }
        switch op {
        case "ready": reply(capture.start(audio: body["audio"] as? Bool == true))
        case "pull": capture.pull(video: body["kind"] as? String != "audio", reply: reply)
        case "stop": end(capture); reply(nil)
        case "keyframe": capture.forceKeyFrame = true; reply(nil)
        case "focus": capture.decideFocus(body["focus"] as? Bool == true); reply(nil)
        case "constraints":
            capture.constrain(body["video"] as? [String: Any])
            reply(["width": capture.size.width, "height": capture.size.height, "fps": capture.fps])
        default: reply(nil)
        }
    }

    private static func ask(_ body: [String: Any], message: WKScriptMessage, tab: Tab, web: WKWebView) async -> [String: Any] {
        let webkit: [String: Any] = ["choice": "webkit"]
        guard let request = body["request"] as? Int, let key = TabShareScripts.key(for: web.configuration.userContentController)
        else { return webkit }
        // The click must be the user's, seen by the world the page cannot reach. Without it,
        // the page gets whatever WebKit itself says to a call with no gesture. Five seconds,
        // Chrome's transient activation.
        // With no recent input the request is refused here.
        guard let gesture = gestures.removeValue(forKey: tab.id), ContinuousClock.now - gesture < .seconds(5)
        else { return tab.hasRecentUserInput ? webkit : ["choice": "cancel"] }
        let frame = message.frameInfo
        // The document that asked: the question goes away with it (`choose`), and nothing is
        // done for whatever document is in its place once the picker answers.
        let generation = tab.permissionGeneration
        let asking = { @MainActor in
            !tab.tornDown && tab.existingWeb === web && tab.permissionGeneration == generation
                && mayAsk(frame, in: tab)
        }
        let origin = frame.securityOrigin
        guard trustworthy(origin) else { return webkit }
        // A page whose policy refuses display capture is refused, as WebKit would.
        if policies[tab.id] == false { return ["choice": "cancel"] }
        let options = body["options"] as? [String: Any] ?? [:]
        let site = origin.host.isEmpty ? "this page" : origin.host
        let video = options["video"] as? [String: Any]
        let preferCurrent = options["preferCurrentTab"] as? Bool == true
        let includeSelf = preferCurrent || options["selfBrowserSurface"] as? String == "include"
        var asked = Request(requester: tab, site: site, candidates: candidates(for: tab, includeSelf: includeSelf),
                            wantsAudio: wants(options["audio"]), preferCurrentTab: preferCurrent)
        asked.screens = options["monitorTypeSurfaces"] as? String != "exclude"
        asked.live = { [weak tab] in tab.map { candidates(for: $0, includeSelf: includeSelf) } ?? [] }
        switch constraint(video?["displaySurface"]) {
        case "window": asked.pane = .window
        case "monitor" where asked.screens: asked.pane = .screen
        default: break
        }
        let choice = await choose(asked, web: web, frame: frame, asking: asking)
        // The page may have navigated, or its frame moved on, while the picker was up: the
        // main frame's document is the tab's (`asking`); a subframe's must be vouched for.
        let there = asking() ? await stillThere(frame, in: web) : false
        guard asking(), there != false, frame.isMainFrame || there == true else { return ["choice": "cancel"] }
        switch choice {
        case .cancel: return ["choice": "cancel"]
        case .system:
            // Inside the evaluation's user gesture: the page's own click was spent on the
            // picker. The entry point's name is this web view's own, never the page's word,
            // and it is reached only in a document of the asking origin: another origin's
            // document committing in that frame since could have put its own function there.
            // A file: document's origin reads "null" to itself, so its scheme is what is checked.
            let made = try? await web.callAsyncJavaScript(
                "if (o === 'file:' ? location.protocol !== o : location.origin !== o) return false; return window[k].system(r)",
                arguments: ["k": key, "r": request,
                            "o": origin.protocol.lowercased() == "file" ? "file:" : originString(origin)],
                in: frame, contentWorld: .page) as? Bool
            return ["choice": made == true ? "system" : "cancel"]
        case .tab(let source, let audio):
            // The picker was up a while: the tab may have closed, locked or crashed since.
            #if DEBUG
            let fixture = chooserForTesting != nil
            #else
            let fixture = false
            #endif
            guard !source.tornDown, !source.needsRecovery,
                  fixture || source === tab || TabShares.shareable(source, for: tab) else { return ["choice": "cancel"] }
            if source.suspended { source.resume() }
            guard source.existingWeb != nil else { return ["choice": "cancel"] }
            let session = TabShares.Session(source: source, requester: tab, site: site, audio: audio && asked.wantsAudio,
                                            surfaceSwitching: options["surfaceSwitching"] as? String == "include")
            let quiet = (options["audio"] as? [String: Any])?["suppressLocalAudioPlayback"].map(constraintBool) ?? false
            let capture = Capture(session: session, web: web, frame: frame, video: video, quiet: quiet)
            captures[session.id] = capture
            TabShares.shared.add(session)
            capture.armTimeout()
            return ["choice": "tab", "id": session.id.uuidString, "audio": session.audio, "suppress": quiet,
                    "width": capture.size.width, "height": capture.size.height, "fps": capture.fps, "handle": capture.toldHandle]
        }
    }

    /// WebKit's potentially trustworthy origins, the secure contexts the page script runs its
    /// request half in: https and wss, file, and http(s) on localhost, a `.localhost` name,
    /// 127.0.0.0/8 or ::1. Narrower than WebKit, a secure local page would be answered
    /// 'webkit' after the await, outside its click, and lose WebKit's own picker too.
    static func trustworthy(_ origin: WKSecurityOrigin) -> Bool { trustworthy(scheme: origin.protocol, host: origin.host) }

    static func trustworthy(scheme: String, host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        switch scheme.lowercased() {
        case "https", "wss", "file": return true
        case "http", "ws":
            if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
        default: return false
        }
    }

    /// `location.origin` of a document of this origin, as the page itself would read it.
    static func originString(_ origin: WKSecurityOrigin) -> String {
        let host = origin.host.contains(":") ? "[\(origin.host)]" : origin.host
        return origin.port == 0 ? "\(origin.protocol)://\(host)" : "\(origin.protocol)://\(host):\(origin.port)"
    }

    private static func wants(_ audio: Any?) -> Bool {
        if let flag = audio as? Bool { return flag }
        return audio is [String: Any]
    }

    /// A ConstrainDOMString as the page wrote it: a string, or `{ ideal }` / `{ exact }`.
    private static func constraint(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let object = value as? [String: Any] { return (object["ideal"] ?? object["exact"]) as? String }
        return nil
    }

    private static func constraintBool(_ value: Any) -> Bool {
        if let flag = value as? Bool { return flag }
        if let object = value as? [String: Any] { return (object["ideal"] ?? object["exact"]) as? Bool ?? false }
        return false
    }

    /// The tabs the page may be shown (`TabShares.shareable`), this window's first, in
    /// sidebar order.
    static func candidates(for requester: Tab, includeSelf: Bool) -> [Tab] {
        // Each store's tabs are listed once, and each tab is weighed against the store it was
        // found in: no per-tab search of every store.
        let stores = TabStore.all.filter { $0.profileID == requester.profileID && $0.isPrivate == requester.isPrivate }
            .map { (store: $0, tabs: $0.everyTab) }
        let mine = stores.filter { $0.tabs.contains { $0 === requester } }
        var seen = Set<UUID>(), out: [Tab] = []
        if includeSelf { out.append(requester); seen.insert(requester.id) }
        for entry in mine + stores.filter({ entry in !mine.contains { $0.store === entry.store } }) {
            for tab in entry.tabs where !seen.contains(tab.id) && tab !== requester
                && TabShares.shareable(tab, for: requester, in: entry.store) {
                seen.insert(tab.id); out.append(tab)
            }
        }
        return out
    }

    private static func choose(_ request: Request, web: WKWebView, frame: WKFrameInfo,
                               asking: @escaping @MainActor () -> Bool) async -> Choice {
        #if DEBUG
        if let chooserForTesting { return await chooserForTesting(request) }
        #endif
        guard let window = web.window, window.isVisible, !web.isOutOfSight, window.attachedSheet == nil,
              SitePermissions.activePrompt(in: window) == nil, pickers[ObjectIdentifier(window)] == nil
        else { return .cancel }
        var choice = Choice.cancel
        let prompt = SitePermissionPrompt(width: 600) { respond in
            AnyView(TabSharePicker(request: request) { picked in
                choice = picked
                if case .cancel = picked { respond(.abort) } else { respond(.OK) }
            })
        }
        pickers[ObjectIdentifier(window)] = prompt
        defer { pickers[ObjectIdentifier(window)] = nil }
        // The page that asked has to stay the page on screen, and the document that asked
        // has to stay in its frame, for as long as the question is up. Chrome closes its
        // picker when the tab navigates.
        let tab = request.requester
        // Like Chrome's tab-scoped picker, it goes while the user is on another tab and comes
        // back with the tab.
        let monitor = Task { @MainActor in
            var checks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                if tab.existingWeb !== web || web.window !== window || !asking() {
                    prompt.finish(.abort); return
                }
                if web.isOutOfSight { prompt.setAway(true) } else if prompt.isAway { prompt.setAway(false) }
                checks += 1
                if !frame.isMainFrame, checks % 4 == 0, await stillThere(frame, in: web) == false {
                    prompt.finish(.abort); return
                }
            }
        }
        let response = await prompt.present(in: window, tabID: tab.id)
        monitor.cancel()
        return response == .OK ? choice : .cancel
    }

    /// Whether `frame`'s document is still the one in that frame: false once it has gone or
    /// been replaced, nil when WebKit cannot say. `_frames:`, `_handle` and
    /// `_documentIdentifier` are respondsToSelector-guarded SPI; a WebContent process that
    /// does not answer within five seconds is "cannot say".
    static func stillThere(_ frame: WKFrameInfo, in web: WKWebView) async -> Bool? {
        guard let handle = handle(frame), let document = document(frame) else { return nil }
        let selector = NSSelectorFromString("_frames:")
        guard web.responds(to: selector) else { return nil }
        return await withCheckedContinuation { continuation in
            let once = FrameTreeReply(continuation)
            let block: @convention(block) (NSObject?) -> Void = { root in
                MainActor.assumeIsolated { once.resume(root.flatMap { find(handle, document, in: $0) }) }
            }
            web.perform(selector, with: unsafeBitCast(block, to: AnyObject.self))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                once.resume(nil)
            }
        }
    }

    /// Whether the frame tree has `handle` with `document` in it: nil when it cannot say.
    private static func find(_ handle: AnyHashable, _ document: AnyHashable, in root: NSObject) -> Bool? {
        func read(_ node: NSObject, _ key: String) -> Any? {
            node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
        }
        var stack = [root]
        while let node = stack.popLast() {
            if let info = (node as? WKFrameInfo) ?? read(node, "info") as? WKFrameInfo, self.handle(info) == handle {
                guard let now = self.document(info) else { return nil }
                return now == document
            }
            stack += read(node, "childFrames") as? [NSObject] ?? []
        }
        return false
    }

    @MainActor private final class FrameTreeReply {
        private var continuation: CheckedContinuation<Bool?, Never>?
        init(_ continuation: CheckedContinuation<Bool?, Never>) { self.continuation = continuation }
        func resume(_ answer: Bool?) {
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    // MARK: - Capture handles

    /// `setCaptureHandleConfig`, as the page gave it. Its origin is WebKit's word, not the page's.
    struct CaptureHandle {
        private let handle: String, origin: String?, permitted: Set<String>

        /// Nil for one that tells nothing, and for one the page's script would never send.
        init?(_ body: [String: Any], origin: String) {
            guard let handle = body["handle"] as? String, handle.utf16.count <= 1024,
                  let origins = body["origins"] as? [String], origins.reduce(0, { $0 + $1.utf8.count }) <= 64 * 1024 else { return nil }
            self.handle = handle
            self.origin = body["expose"] as? Bool == true ? origin : nil
            permitted = Set(origins)
            if handle.isEmpty, self.origin == nil { return nil }
        }

        func shown(to asker: String) -> [String: String]? {
            guard permitted == ["*"] || permitted.contains(asker) else { return nil }
            var shown = ["handle": handle]
            shown["origin"] = origin
            return shown
        }
    }

    /// The main document's own only, and not one that has just been replaced: the message of a
    /// page in another process may come after the commit.
    private static func setHandle(_ body: [String: Any], from frame: WKFrameInfo, of tab: Tab) {
        guard frame.isMainFrame, trustworthy(frame.securityOrigin), let url = tab.currentURL, sameOrigin(frame.securityOrigin, url) else { return }
        handles[tab.id] = CaptureHandle(body, origin: originString(frame.securityOrigin))
        handleChanged(tab)
    }

    private static func handleChanged(_ tab: Tab) {
        for capture in captures.values where capture.session.source === tab { capture.handleChanged() }
    }

    /// What the asking page may know of the page it is shown. As in Chrome, private tabs tell
    /// each other nothing.
    private static func handle(for capture: Capture) -> [String: String]? {
        guard let source = capture.session.source, !source.isPrivate || source === capture.session.requester else { return nil }
        return handles[source.id]?.shown(to: originString(capture.frame.securityOrigin))
    }

    // MARK: - Ending

    static func stop(_ session: TabShares.Session) {
        captures[session.id].map(end)
    }

    /// The asking page hears about it through its pending pull.
    fileprivate static func end(_ capture: Capture) {
        guard captures.removeValue(forKey: capture.session.id) != nil else { return }
        capture.stop()
        let source = capture.session.source
        TabShares.shared.remove(capture.session)
        source.map(updateArming)
    }

    /// The tab's main document is gone, and its tracks and audio graphs with it. A shared
    /// page that navigates stays shared, as in Chrome; its new document's taps say hello again.
    static func documentEnded(_ tab: Tab) {
        gestures[tab.id] = nil
        commitPolicy(tab)
        for frame in audioFrames.removeValue(forKey: tab.id) ?? [] { frame.answer(nil) }
        for capture in Array(captures.values) where capture.session.requester === tab { end(capture) }
        // A closing tab's share is about to end, which is all its asking page hears.
        if handles.removeValue(forKey: tab.id) != nil, !tab.tornDown { handleChanged(tab) }
    }

    /// The tab let go of its page — a close, or a suspension — so nothing is left to show.
    static func released(_ tab: Tab) {
        documentEnded(tab)
        policies[tab.id] = nil
        staged[tab.id] = nil
        for capture in Array(captures.values) where capture.session.source === tab { end(capture) }
    }

    /// The policy a document lives under is the one from its own response, applied when it
    /// commits: a response that turns into a download, or a 204, never reaches the page on
    /// screen. A page back from the back/forward cache has no response and gets its entry's.
    private static func commitPolicy(_ tab: Tab) {
        guard let web = tab.existingWeb, let item = web.backForwardList.currentItem else { return }
        let allowed: Bool
        // The response's URL never carries the fragment the committed URL may; a stage with no
        // URL names no document.
        if let next = staged.removeValue(forKey: tab.id), let url = next.url, let now = web.url,
           withoutFragment(url) == withoutFragment(now) {
            allowed = next.allowed
            entryPolicies.setObject(NSNumber(value: allowed), forKey: item)
        } else {
            allowed = entryPolicies.object(forKey: item)?.boolValue ?? true
        }
        policies[tab.id] = allowed ? nil : false
    }

    static func withoutFragment(_ url: URL) -> URL {
        guard url.fragment(percentEncoded: true) != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.fragment = nil
        return parts.url ?? url
    }

    #if DEBUG
    static func policyRefusesForTesting(_ tab: Tab) -> Bool { policies[tab.id] == false }
    #endif

    /// "Share this tab instead", with the picker's own rules: a tab the picker would not
    /// list (locked, private across, a Vane page, empty) is not shared.
    static func retarget(_ session: TabShares.Session, to tab: Tab) {
        guard let capture = captures[session.id], session.source !== tab, !tab.tornDown, !tab.needsRecovery,
              let requester = session.requester, tab !== requester, TabShares.shareable(tab, for: requester) else { return }
        let old = session.source
        if tab.suspended { tab.resume() }
        guard tab.existingWeb != nil else { return }
        TabShares.shared.retarget(session, to: tab)
        capture.retargeted()
        old.map(updateArming)
        updateArming(tab)
    }

    // MARK: - Audio

    /// A frame of a page with an audio graph, known by its frame and the token its script made.
    final class AudioFrame {
        let key: AnyHashable
        let token: String
        let document: AnyHashable?
        let main: Bool
        /// Native's number for this frame in the receiving page's mixer: never the page's token.
        /// A frame keeps it across documents, so a hello is no way to get a fresh ring.
        let source: Int
        /// The graph numbers this document said it is using (`graph`): samples for any other
        /// are not forwarded.
        var graphs = Set<Int>()
        private var waiting: (reply: Reply, on: Bool)?
        /// The one timer behind the held `wait`: a new wait replaces it, an answer cancels it.
        private var timeout: Task<Void, Never>?
        /// What this frame sent in the current second, against `admit`'s budget, and its
        /// hellos. Both carry over to the frame's next entry: saying hello again resets neither.
        private var second = ContinuousClock.now, messages = 0, bytes = 0, hellos = 0

        init(key: AnyHashable, token: String, document: AnyHashable?, main: Bool, source: Int, after previous: AudioFrame? = nil) {
            self.key = key; self.token = token; self.document = document; self.main = main; self.source = source
            if let previous {
                second = previous.second; messages = previous.messages; bytes = previous.bytes; hellos = previous.hellos
                // The same document greeting again (after a back/forward restore) keeps its graphs.
                if previous.token == token { graphs = previous.graphs }
            }
        }

        /// Four hellos a second per frame: a frame's new document, or a page back from the
        /// cache, says hello once.
        func greets() -> Bool {
            guard admit(0) else { return false }
            hellos += 1
            return hellos <= 4
        }

        /// Held until the tab's arming differs from what the frame last heard, or a minute.
        @MainActor func wait(_ reply: @escaping Reply, on: Bool, now: Bool) {
            answer(["on": now])
            if now != on { reply(["on": now]); return }
            waiting = (reply, on)
            timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.answer(["on": on])
            }
        }

        @MainActor func update(_ now: Bool) {
            guard let waiting, waiting.on != now else { return }
            answer(["on": now])
        }

        @MainActor func answer(_ value: Any?) {
            timeout?.cancel()
            timeout = nil
            guard let waiting else { return }
            self.waiting = nil
            waiting.reply(value)
        }

        /// A frame may send what eight audio graphs at up to 96 kHz send, and no more: a page
        /// flooding the bridge is cut off for the rest of the second before anything is
        /// looked at.
        func admit(_ size: Int) -> Bool {
            let now = ContinuousClock.now
            if now - second >= .seconds(1) { second = now; messages = 0; bytes = 0; hellos = 0 }
            messages += 1
            bytes += size
            return messages <= TabShareService.graphsPerFrame * 60 && bytes <= 4 << 20
        }
    }

    /// Audio graphs per frame the mixer keeps apart; the tap numbers its graphs below this.
    nonisolated static let graphsPerFrame = 8

    /// `^[0-9a-f]{1,16}$`, by hand.
    static func validToken(_ value: Any?) -> String? {
        guard let token = value as? String, (1...16).contains(token.utf8.count),
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return token
    }

    /// Strict standard base64 — whole quads, padding only at the end — in one pass over the
    /// bytes, after the length check: a regular expression over a sample took milliseconds.
    static func validBase64(_ value: Any?, limit: Int) -> String? {
        guard var data = value as? String else { return nil }
        let count = data.utf8.count
        guard count <= limit, count % 4 == 0 else { return nil }
        data.makeContiguousUTF8()
        let valid = data.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            var padding = 0
            for (index, byte) in bytes.enumerated() {
                switch byte {
                case 65...90, 97...122, 48...57, 43, 47: if padding > 0 { return false }
                case 61: if index < count - 2 { return false }; padding += 1
                default: return false
                }
            }
            return true
        } ?? false
        return valid ? data : nil
    }

    private static func frame(for message: WKScriptMessage, token: String, tab: Tab) -> AudioFrame? {
        let key = handle(message.frameInfo) ?? AnyHashable("token:" + token)
        return audioFrames[tab.id]?.first { $0.key == key && $0.token == token }
    }

    /// The tap's messages: a frame saying it has an audio graph, waiting to be armed, and
    /// its samples. Nothing a page sends here is ever turned into script.
    private static func tap(_ op: String, _ body: [String: Any], message: WKScriptMessage, tab: Tab, reply: @escaping Reply) {
        guard let token = validToken(body["token"]) else { reply(nil); return }
        switch op {
        case "hello":
            let info = message.frameInfo
            let key = handle(info) ?? AnyHashable("token:" + token)
            var frames = audioFrames[tab.id] ?? []
            // One entry per frame: a frame's new document replaces its last, and inherits its
            // budget and its mixer number.
            let previous = frames.firstIndex(where: { $0.key == key }).map { frames[$0] }
            guard previous?.greets() ?? true else { reply(nil); return }
            if let previous { frames.removeAll { $0 === previous }; previous.answer(nil) }
            let source = previous?.source ?? { nextSource += 1; return nextSource }()
            frames.append(AudioFrame(key: key, token: token, document: document(info), main: info.isMainFrame,
                                     source: source, after: previous))
            // Ceiling: 64 per page, oldest first, never the main frame.
            while frames.count > 64, let index = frames.firstIndex(where: { !$0.main }) { frames.remove(at: index).answer(nil) }
            audioFrames[tab.id] = frames
            reply(true)
        case "wait":
            guard let frame = frame(for: message, token: token, tab: tab) else { reply(nil); return }
            frame.wait(reply, on: body["on"] as? Bool == true, now: arming(tab).on)
        case "graph":
            guard let frame = frame(for: message, token: token, tab: tab), frame.admit(0),
                  let graph = body["ctx"] as? Int, (0..<graphsPerFrame).contains(graph) else { reply(nil); return }
            frame.graphs.insert(graph)
            reply(nil)
        case "pcm":
            // The cheap questions first: a frame Vane knows, of a tab someone is listening to,
            // within its budget, for a graph it said it uses. Only then is the sample looked at.
            func refuse(_ why: String) {
                #if DEBUG
                refusedForTesting[tab.id, default: [:]][why, default: 0] += 1
                #endif
                reply(nil)
            }
            guard let frame = frame(for: message, token: token, tab: tab) else { refuse("frame"); return }
            guard captures.values.contains(where: { $0.session.source === tab && $0.audioLive }) else { refuse("unshared"); return }
            guard let raw = body["data"] as? String, frame.admit(raw.utf8.count) else { refuse("budget"); return }
            guard let graph = body["ctx"] as? Int, frame.graphs.contains(graph),
                  let rate = body["sr"] as? Double, (8000...192_000).contains(rate) else { refuse("graph"); return }
            guard heard(tab) else { refuse("silent"); return }
            guard let data = validBase64(raw, limit: 64 * 1024) else { refuse("sample"); return }
            #if DEBUG
            pcmForTesting[tab.id, default: 0] += 1
            #endif
            // One ring in the mixer per audio graph: a frame may have several.
            for capture in captures.values where capture.session.source === tab && capture.audioLive {
                capture.push(source: frame.source * graphsPerFrame + graph, rate: Int(rate), base64: data)
            }
            reply(nil)
        default: reply(nil)
        }
    }

    /// Only what the user could hear is shared: samples are forwarded while WebKit says the
    /// page is playing sound (`_isPlayingAudio`, respondsToSelector-guarded SPI; it ignores
    /// the page's mute — the user's, and `suppressLocalAudioPlayback`'s — as Chrome's capture
    /// does). Residual: a page that is playing something can send other samples than it
    /// plays — its tap is page script like any other.
    private static func heard(_ tab: Tab) -> Bool {
        guard let web = tab.existingWeb, web.responds(to: NSSelectorFromString("_isPlayingAudio")) else { return true }
        return web.value(forKey: "_isPlayingAudio") as? Bool ?? true
    }

    #if DEBUG
    /// Samples forwarded per tab, and refused per tab and reason.
    static var pcmForTesting: [UUID: Int] = [:]
    static var refusedForTesting: [UUID: [String: Int]] = [:]
    #endif

    private static func arming(_ tab: Tab) -> (on: Bool, quiet: Bool) {
        let live = captures.values.filter { $0.session.source === tab && $0.audioLive }
        return (!live.isEmpty, live.contains { $0.quiet })
    }

    /// Tell every audio frame in the tab, through its waiting message, whether anyone is
    /// listening. `suppressLocalAudioPlayback`, as Chrome has it, keeps the whole tab off the
    /// speakers while it is shared: WebKit's page mute, which silences the output only — the
    /// tap, before it, still hears every graph, and media elements are decoded by Vane.
    static func updateArming(_ tab: Tab) {
        let now = arming(tab)
        TabAudio.setSuppressed(tab, now.quiet)
        for frame in audioFrames[tab.id] ?? [] { frame.update(now.on) }
    }

    // MARK: - The capture

    /// One share's picture and sound, from the source page to the asking one.
    @MainActor final class Capture {
        let session: TabShares.Session
        /// The asking page's web view, and the frame in it that asked.
        let web: WKWebView
        let frame: WKFrameInfo
        /// The frame rate and the most the site takes (its constraints; 60 frames of 1080p
        /// unless it asks for fewer, or for more up to 4K), until it applies others.
        private(set) var fps = 60
        private var limits = (width: 1920, height: 1080)
        /// The size frames are encoded at: the shared page's own, within the limits — Chrome's
        /// display capture follows the tab. The first drawable frame sets it; a page that
        /// resizes (or a tab shared instead) is followed once its size has held for 300 ms, and
        /// is scaled into the old size until then.
        private(set) var size = (width: 1280, height: 720)
        private var resizing: (size: (width: Int, height: Int), since: ContinuousClock.Instant)?
        private var drawn = false
        private lazy var capturer = TabShareCapture(onFrame: { [weak self] in self?.captured($0) },
                                                    onGap: { [weak self] in self?.missed() },
                                                    onEnd: { [weak self] in self?.captureEnded(byUser: $0) })
        /// When to try the window server again after it refused or stopped, in host seconds,
        /// and how often it has in a row.
        private var retryAt = 0.0, refusals = 0
        /// Where the page was at each look in the last half second: nil while a capture of its
        /// window would have shown anything else (`SharedPageView`).
        private var looks: [(at: Double, rect: CGRect?)] = []
        /// The last captured frame, kept to send again; `unsent` until it has gone once.
        private var latest: TabShareCapture.Frame?
        private var unsent = false
        private var corners = CACornerMask()
        /// Since when no captured frame has been the page as it is now. Snapshots fill in.
        private var starved: Double?
        /// How often the capture may have missed a change (`missed`), and when last.
        private var gaps = 0, missedAt = 0.0
        private var sentAt = 0.0, housekeeping = 0.0
        private var lastStamp: Int64 = -1
        /// What a snapshot takes, averaged: they are spaced to fill at most a quarter of the
        /// time, so a heavy page is not held up by its share.
        private var snapCost = 0.0
        /// The pointer as last seen, and when it last moved (Chrome draws it while it moves).
        private var pointer: (at: NSPoint, moved: ContinuousClock.Instant)?
        let quiet: Bool
        fileprivate(set) var audioLive = false
        var forceKeyFrame = true
        private var timer: Timer?
        private var started = false
        private var snapping = false, encoding = 0
        private var encoder: Encoder?
        private var generation = 0
        /// Frames in a row the encoder failed, and sessions in a row it lost: past either
        /// limit the share ends, as Chrome's does when its capturer fails, rather than
        /// rebuilding forever in silence.
        private var failures = 0, rebuilds = 0
        /// Host seconds, the window server's clock, at the start.
        private let clock = CACurrentMediaTime()
        private var lastSnap = 0.0
        /// The asking page's last pull of either kind. A suspending clock: a Mac asleep is
        /// not a page that stopped pulling.
        private var lastPull = SuspendingClock.now
        private var checking = false, nextCheck = SuspendingClock.now
        private var focused = false
        private var focusWindow: Task<Void, Never>?
        private var activity: NSObjectProtocol?
        private var video: [[String: Any]] = [], audio: [[String: Any]] = []
        private var videoPull: (reply: Reply, id: Int)?, audioPull: (reply: Reply, id: Int)?
        private var pulls = 0
        /// The shared page's capture handle as the asking page last heard it, and whether that
        /// is out of date: the next answered pull puts it right.
        private var told: [String: String]?, stale = false
        var toldHandle: Any { told.map { $0 as Any } ?? NSNull() }
        private var readyTimeout: Task<Void, Never>?

        init(session: TabShares.Session, web: WKWebView, frame: WKFrameInfo, video: [String: Any]?, quiet: Bool) {
            self.session = session; self.web = web; self.frame = frame; self.quiet = quiet
            constrain(video)
            told = TabShareService.handle(for: self)
        }

        /// The site's video constraints, at the request or from `applyConstraints`.
        func constrain(_ video: [String: Any]?) {
            func number(_ name: String) -> Double? {
                if let n = video?[name] as? Double { return n }
                guard let c = video?[name] as? [String: Any] else { return nil }
                return [c["max"], c["exact"], c["ideal"]].compactMap { $0 as? Double }.min()
            }
            let rate = Int(min(60, max(1, number("frameRate") ?? 60)))
            limits = (Int(min(3840, max(16, number("width") ?? 1920))), Int(min(2160, max(16, number("height") ?? 1080))))
            let page = session.source?.existingWeb
            let width = page.map { $0.bounds.width * ($0.window?.backingScaleFactor ?? 2) } ?? 0
            let height = page.map { $0.bounds.height * ($0.window?.backingScaleFactor ?? 2) } ?? 0
            let want = fitted(width >= 4 && height >= 4 ? (width, height) : (1280, 720))
            if want != size { size = want; resizing = nil }
            if rate != fps {
                fps = rate
                if timer != nil { timer?.invalidate(); startTimer() }
            }
        }

        private func fitted(_ pixels: (Double, Double)) -> (width: Int, height: Int) {
            let fit = min(1, Double(limits.width) / pixels.0, Double(limits.height) / pixels.1)
            return (max(16, Int(pixels.0 * fit) & ~1), max(16, Int(pixels.1 * fit) & ~1))
        }

        private func startTimer() {
            let timer = Timer(timeInterval: 1 / Double(fps), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        /// A page that never builds its tracks never gets frames.
        func armTimeout() {
            readyTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, !started else { return }
                TabShareService.end(self)
            }
        }

        func start(audio: Bool) -> Bool {
            guard !started else { return true }
            started = true
            readyTimeout?.cancel()
            lastPull = .now
            audioLive = audio && session.audio
            if let source = session.source { TabShareService.updateArming(source) }
            // App Nap would coalesce the frame timer, and throttle the pages, once Vane is
            // covered: a share is something the user is doing. The display stays awake while it
            // runs, as Chrome's capture holds a display-sleep blocker (kPreventDisplaySleep).
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                             reason: "Sharing a tab")
            // Chrome's focus decision is made within a second of the capture starting: what
            // the page's CaptureController said by then, else the shared tab comes forward.
            focusWindow = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.started else { return }
                self.decideFocus(true)
            }
            starved = CACurrentMediaTime()
            startTimer()
            tick()
            return true
        }

        func stop() {
            readyTimeout?.cancel()
            focusWindow?.cancel()
            timer?.invalidate(); timer = nil
            capturer.stop()
            SharePump.run(nil, for: self)
            latest = nil
            started = false
            audioLive = false
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
            encoder?.invalidate(); encoder = nil
            generation += 1
            encoding = 0
            video = []; audio = []
            if let videoPull { self.videoPull = nil; videoPull.reply(["ended": true]) }
            if let audioPull { self.audioPull = nil; audioPull.reply(["ended": true]) }
        }

        /// Chrome brings the shared tab forward once, as capture starts, unless the page's
        /// CaptureController said not to. Only the first decision counts, and only within the
        /// second after the start (`focusWindow`): a page that knows the share's id from its
        /// track's label cannot raise a window or switch Spaces minutes later.
        func decideFocus(_ wanted: Bool) {
            guard started, !focused else { return }
            focused = true
            focusWindow?.cancel()
            // A tab in two windows (SharedTabs) is brought forward in the window showing its page.
            guard wanted, let source = session.source, source !== session.requester else { return }
            let holding = TabStore.all.filter { $0.everyTab.contains { $0 === source } }
            guard let store = holding.first(where: { $0.window != nil && $0.window === source.existingWeb?.window }) ?? holding.first,
                  Windows.reveal(source, in: store), let window = store.window else { return }
            if window !== web.window { window.makeKeyAndOrderFront(nil) }
        }

        // MARK: Pulls

        /// Answered at once with what is queued, or held until something comes, for up to a
        /// second. One pull of each kind at a time; the page pulls again only once it has
        /// decoded the last, so a page that falls behind is not sent more.
        func pull(video wantsVideo: Bool, reply: @escaping Reply) {
            lastPull = .now
            if wantsVideo {
                videoPull.map { $0.reply(["chunks": []]) }
                videoPull = nil
                if !video.isEmpty || stale { answer(reply, video); video = []; return }
            } else {
                audioPull.map { $0.reply(["chunks": []]) }
                audioPull = nil
                if !audio.isEmpty { reply(["chunks": audio]); audio = []; return }
            }
            pulls += 1
            let id = pulls
            if wantsVideo { videoPull = (reply, id) } else { audioPull = (reply, id) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                if self.videoPull?.id == id { self.videoPull = nil; reply(["chunks": []]) }
                if self.audioPull?.id == id { self.audioPull = nil; reply(["chunks": []]) }
            }
        }

        private func answer(_ reply: Reply, _ chunks: [[String: Any]]) {
            var body: [String: Any] = ["chunks": chunks]
            if stale {
                stale = false
                told = TabShareService.handle(for: self)
                body["handle"] = toldHandle
            }
            reply(body)
        }

        /// The shared page set another handle or was replaced, or another tab is shared instead.
        fileprivate func handleChanged() {
            stale = TabShareService.handle(for: self) != told
            if stale, let videoPull { self.videoPull = nil; answer(videoPull.reply, []) }
        }

        private func deliver(_ chunk: [String: Any]) {
            #if DEBUG
            delivered += 1
            #endif
            if let videoPull { self.videoPull = nil; answer(videoPull.reply, [chunk]); return }
            video.append(chunk)
        }

        fileprivate func push(source: Int, rate: Int, base64: String) {
            let chunk: [String: Any] = ["s": source, "r": rate, "d": base64]
            #if DEBUG
            pushed += 1
            #endif
            if let audioPull { self.audioPull = nil; audioPull.reply(["chunks": [chunk]]); return }
            // ponytail: a page that falls behind loses audio rather than queueing it. The
            // mixer would only skip ahead over a backlog anyway.
            audio.append(chunk)
            if audio.count > 25 { audio.removeFirst(audio.count - 25) }
        }

        // MARK: Frames

        /// The asking page is an eighth of a second behind (it takes all there is at each pull),
        /// or the encoder three frames: a new one waits, or gives way to the next, rather than
        /// being encoded and dropped, which would break the chain of frames the decoder needs.
        private var full: Bool { encoding >= 3 || video.count >= 8 }
        /// Battery Saver: 15 frames a second at most.
        private var rate: Int { BatterySaver.shared.isActive ? min(fps, 15) : fps }

        /// Once a frame: keep the capture on the page, wherever it is now, and see that the
        /// asking page has its picture.
        private func tick() {
            guard started else { return }
            watch()
            let now = CACurrentMediaTime()
            if now - housekeeping >= 1 {
                housekeeping = now
                ShareStage.reconcile(patient: true)
            }
            guard let page = session.source?.existingWeb, let window = page.window,
                  page.bounds.width >= 2, page.bounds.height >= 2 else { starved = starved ?? now; return }
            let scale = window.backingScaleFactor
            let want = fitted((page.bounds.width * scale, page.bounds.height * scale))
            if want == size { resizing = nil }
            else if !drawn || (resizing.map { $0.size == want && ContinuousClock.now - $0.since >= .milliseconds(300) } ?? false) {
                size = want; resizing = nil
            } else if resizing.map({ $0.size != want }) ?? true { resizing = (want, .now) }
            drawn = true
            SharePump.run(capturer.still ? min(rate, SharePump.idle) : rate, for: self)
            if capturer.stalled {
                capturer.stop()
                captureEnded(byUser: false)
                #if DEBUG
                stalls += 1
                #endif
            }
            #if DEBUG
            if Self.snapshotsOnlyForTesting { retryAt = now + 1; if capturer.stream != nil { capturer.stop() } }
            #endif
            if let rect = look(at: page, now), now >= retryAt {
                capturer.show(.init(window: CGWindowID(window.windowNumber), rect: rect, width: size.width, height: size.height,
                                    fps: rate, cursor: pointing(at: page)))
            } else { starved = starved ?? now }
            // A page that is not changing is sent again once a second, and whenever the asking
            // page needs a whole picture.
            if latest != nil, unsent || forceKeyFrame || now - sentAt >= 1 { flush(now) }
            if starved.map({ now - $0 > 0.1 }) ?? (latest == nil && (forceKeyFrame || now - sentAt >= 1)), now - lastSnap >= max(0.9 / Double(rate), snapCost * 4) { snapshot(page, scale, now) }
        }

        private func look(at page: WKWebView, _ now: Double) -> CGRect? {
            let rect = SharedPageView.rect(of: page)
            looks.removeAll { $0.at < now - 0.5 }
            looks.append((now, rect))
            return rect
        }

        /// A frame of the window: sent only if the page was all it can have shown, by where
        /// the page has been since just before the window server drew it.
        private func captured(_ frame: TabShareCapture.Frame) {
            let now = CACurrentMediaTime()
            guard started, let page = session.source?.existingWeb, let window = page.window else { return }
            _ = look(at: page, now)
            let clean = CGWindowID(window.windowNumber) == frame.target.window && looks.allSatisfy { look in
                look.at < frame.shown - 0.1 || look.rect.map {
                    $0.insetBy(dx: -0.5, dy: -0.5).contains(frame.target.rect)
                } == true
            }
            guard clean else {
                #if DEBUG
                refused += 1
                #endif
                starved = starved ?? now
                return
            }
            #if DEBUG
            accepted += 1
            #endif
            latest = frame; unsent = true
            corners = (page.superview as? WebHost)?.corners ?? []
            // One shown before the last gap says nothing of what came in it.
            starved = frame.shown > missedAt ? nil : starved ?? now
            refusals = 0
            flush(now)
        }

        private func flush(_ now: Double) {
            guard let latest else { return }
            guard !full else {
                #if DEBUG
                held += 1
                #endif
                return
            }
            encode(.captured(latest.buffer, corners, latest.target.rect.size), at: unsent ? latest.shown : now)
            unsent = false
            sentAt = now
        }

        /// The page may have changed with no frame to show for it, and be still from now on: unless
        /// one comes, a snapshot taken after this does (`snapshot`'s `settled`).
        private func missed() {
            gaps += 1
            missedAt = CACurrentMediaTime()
            starved = starved ?? missedAt
        }

        /// The capture stopped. macOS's own "Stop Sharing" stops the share, as Chrome's does;
        /// anything else is tried again, and snapshots carry on meanwhile.
        private func captureEnded(byUser: Bool) {
            if byUser { TabShareService.end(self); return }
            let now = CACurrentMediaTime()
            starved = starved ?? now
            refusals += 1
            retryAt = now + min(5, 0.1 * pow(2, Double(refusals)))
        }

        /// "Share this tab instead": nothing of the last tab is sent again.
        func retargeted() {
            latest = nil; unsent = false; looks = []
            starved = CACurrentMediaTime()
            forceKeyFrame = true
            handleChanged()
        }

        private func snapshot(_ page: WKWebView, _ scale: Double, _ now: Double) {
            guard !snapping, !full else { return }
            lastSnap = now
            snapping = true
            // With the capture in place and nothing in its way, whatever changes from here on
            // comes from it: a still page needs this one picture, not one a frame.
            let settled = capturer.applied != nil && now >= retryAt && looks.allSatisfy { $0.at < now - 0.1 || $0.rect == capturer.applied?.target.rect }
            let gaps = gaps
            let fit = min(Double(size.width) / (page.bounds.width * scale), Double(size.height) / (page.bounds.height * scale))
            let config = WKSnapshotConfiguration()
            config.snapshotWidth = NSNumber(value: Double(page.bounds.width) * min(1, fit))
            page.takeSnapshot(with: config) { [weak self] image, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.snapping = false
                    let cost = CACurrentMediaTime() - now
                    self.snapCost = self.snapCost == 0 ? cost : self.snapCost * 0.8 + cost * 0.2
                    // A captured frame has come since (and another gap, maybe): this one is older.
                    guard self.started, self.latest == nil || self.starved.map({ $0 <= now }) == true, page === self.session.source?.existingWeb,
                          let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                    self.latest = nil
                    if settled, gaps == self.gaps { self.starved = nil }
                    self.sentAt = CACurrentMediaTime()
                    #if DEBUG
                    self.snapshots += 1
                    #endif
                    self.encode(.drawn(cg, self.cursor(over: page, in: CGSize(width: cg.width, height: cg.height))), at: CACurrentMediaTime())
                }
            }
        }

        #if DEBUG
        /// Tests: where the pointer is, in screen coordinates, in place of the real one.
        static var pointerForTesting: NSPoint?
        /// Tests: as if the window server refused every capture.
        static var snapshotsOnlyForTesting = false
        #endif

        /// Whether the pointer is over the shared page on screen, and moving or still for less
        /// than two seconds — when Chrome's tab capture draws it (MouseCursorOverlayController).
        private func pointing(at page: WKWebView) -> Bool {
            #if DEBUG
            // A test's window is never on top of the user's own: whether it is, is not asked.
            let location = Self.pointerForTesting ?? NSEvent.mouseLocation, onTop = Self.pointerForTesting != nil
            #else
            let location = NSEvent.mouseLocation, onTop = false
            #endif
            let now = ContinuousClock.now
            if pointer?.at != location { pointer = (location, now) }
            guard let pointer, now - pointer.moved < .seconds(2), let window = page.window, window.isVisible, !page.isOutOfSight,
                  page.bounds.contains(page.convert(window.convertPoint(fromScreen: location), from: nil)) else { return false }
            return onTop || NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: 0) == window.windowNumber
        }

        /// The system cursor for a snapshot, in its pixels (origin top left). The window server
        /// draws it into a captured frame itself.
        private func cursor(over page: WKWebView, in pixels: CGSize) -> Encoder.Cursor? {
            guard pointing(at: page), let location = pointer?.at, let window = page.window, let current = NSCursor.currentSystem,
                  let image = current.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let point = page.convert(window.convertPoint(fromScreen: location), from: nil)
            let scale = pixels.width / page.bounds.width
            let y = page.isFlipped ? point.y : page.bounds.height - point.y
            let size = current.image.size
            return Encoder.Cursor(image: image, rect: CGRect(x: (point.x - current.hotSpot.x) * scale, y: (y - current.hotSpot.y) * scale,
                                                             width: size.width * scale, height: size.height * scale),
                                  source: pixels)
        }

        /// An asking page that has stopped pulling is asked after, not timed out: a page held
        /// up by an alert or a breakpoint is still the page sharing, as it is in Chrome. The
        /// share ends once its frame's document is gone (a frame removed, a page frozen into
        /// the back/forward cache); if WebKit cannot say, after two minutes without a pull.
        private func watch() {
            guard videoPull == nil, audioPull == nil, !checking else { return }
            let now = SuspendingClock.now
            guard now - lastPull > .seconds(10), now >= nextCheck else { return }
            checking = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                let alive = await TabShareService.stillThere(self.frame, in: self.web)
                self.checking = false
                self.nextCheck = SuspendingClock.now + .seconds(5)
                #if DEBUG
                self.checks += 1
                #endif
                guard self.started else { return }
                if alive == false || (alive == nil && SuspendingClock.now - self.lastPull > .seconds(120)) {
                    TabShareService.end(self)
                }
            }
        }

        #if DEBUG
        /// Tests: as if the asking page last pulled `ago`.
        func pretendLastPull(_ ago: Duration) { lastPull = SuspendingClock.now - ago; nextCheck = .now }
        var isStarted: Bool { started }
        var pulling: Bool { videoPull != nil || audioPull != nil }
        var diagnostics: String { "audio queued \(audio.count), audio pull held \(audioPull != nil), last pull \(SuspendingClock.now - lastPull) ago, pushed \(pushed)" }
        private(set) var pushed = 0
        /// Frames from the window server sent on and refused, and snapshots sent.
        private(set) var accepted = 0, refused = 0, snapshots = 0, held = 0, delivered = 0, stalls = 0
        var target: TabShareCapture.Target? { capturer.applied?.target }
        var picture: String { "captured \(accepted), refused \(refused), snapshots \(snapshots), held \(held) encoding \(encoding) queued \(video.count) passed on \(delivered), over the page: \(SharedPageView.covering), window server's \(capturer.delivered), stalls \(stalls), trouble \(capturer.trouble), at \(String(describing: target)), last look \(String(describing: looks.last))" }
        func failCaptureForTesting(byUser: Bool) { capturer.stop(); captureEnded(byUser: byUser) }
        func silenceCaptureForTesting() { capturer.silenceForTesting() }
        /// Pictures sent, by way of either.
        var pictures: Int { accepted + snapshots }
        private(set) var checks = 0
        #endif

        private func encode(_ picture: Encoder.Picture, at time: Double) {
            let size: (width: Int, height: Int) = if case .captured(let buffer, _, _) = picture {
                (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
            } else { self.size }
            if let encoder, encoder.width != size.width || encoder.height != size.height { encoder.invalidate(); self.encoder = nil }
            // Always onwards: a snapshot's time and the window server's are not one series.
            let timestamp = max(lastStamp + 1, Int64((time - clock) * 1e6))
            lastStamp = timestamp
            if encoder == nil {
                generation += 1
                // Frames the old session still owed will never be counted back.
                encoding = 0
                encoder = Encoder(width: size.width, height: size.height, fps: fps)
                forceKeyFrame = true
            }
            guard let encoder else { return }
            let key = forceKeyFrame, generation = self.generation
            forceKeyFrame = false
            encoding += 1
            encoder.encode(picture, timestamp: timestamp, keyFrame: key) { [weak self] result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.started, generation == self.generation else { return }
                        self.encoding = max(0, self.encoding - 1)
                        switch result {
                        case .chunk(let chunk):
                            self.failures = 0; self.rebuilds = 0
                            self.deliver(chunk)
                        case .skipped: break
                        case .dropped:
                            // The encoder's own choice, under load: the chain carries on from the
                            // last frame it kept, so no failure, and a key frame only if this was one.
                            if key { self.forceKeyFrame = true }
                        case .failed:
                            // A frame missing from the chain: the next has to be a key frame.
                            self.forceKeyFrame = true
                            self.failures += 1
                            if self.failures >= 90 { TabShareService.end(self) }
                        case .broken:
                            // A session the system took away: a new one, and its chunks only.
                            self.encoder?.invalidate(); self.encoder = nil
                            self.rebuilds += 1
                            if self.rebuilds > 3 { TabShareService.end(self) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Encoding

    /// Realtime H.264 on the hardware encoder, at one size (a new encoder for a new size): no
    /// reordering, a key frame at least every two seconds, and the `avcC` record with every
    /// key frame, which is what WebCodecs takes as its decoder description. A captured frame
    /// goes to the encoder as it is; a snapshot is drawn into a buffer first. All of it, and
    /// base64, happens on its own queue.
    final class Encoder: @unchecked Sendable {
        enum Result: @unchecked Sendable {
            case chunk([String: Any])
            /// The same picture as the last frame, sent under a second ago.
            case skipped
            /// Left out by the encoder itself (realtime, under load): not a failure.
            case dropped
            case failed
            case broken
        }
        enum Picture: @unchecked Sendable {
            /// A frame from the window server, with the corners the page's card rounds off, and
            /// the page's size in points.
            case captured(CVPixelBuffer, CACornerMask, CGSize)
            case drawn(CGImage, Cursor?)
        }
        /// The pointer to draw over a snapshot: its image, where it goes in the snapshot's pixels
        /// (origin top left), and the snapshot's size.
        struct Cursor: @unchecked Sendable {
            let image: CGImage, rect: CGRect, source: CGSize
        }
        let width: Int, height: Int
        /// Made on `queue`, off the main thread. Only read and written on `queue`.
        private var session: VTCompressionSession?
        private var valid = true
        /// The last snapshot sent, and where they are drawn.
        private var previous: CVPixelBuffer?
        private var pool: CVPixelBufferPool?
        private var lastSent: Int64 = .min
        private let queue = DispatchQueue(label: "com.vane.tabshare.encode", qos: .userInitiated)

        init(width: Int, height: Int, fps: Int) {
            self.width = width; self.height = height
            queue.async { [self] in make(fps: fps) }
        }

        private func make(fps: Int) {
            var made: VTCompressionSession?
            VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                       codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                       imageBufferAttributes: nil,
                                       compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                       compressionSessionOut: &made)
            session = made
            guard let made else { return }
            let bits = min(12_000_000, max(1_000_000, width * height * fps / 10))
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AverageBitRate, value: bits as CFNumber)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2 as CFNumber)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
            // The colours the window server's frames are in, for the drawn ones too.
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(made, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            VTCompressionSessionPrepareToEncodeFrames(made)
        }

        func invalidate() {
            queue.async { [self] in
                valid = false
                previous = nil
                if let session { VTCompressionSessionInvalidate(session) }
            }
        }

        /// A snapshot, letterboxed into the share's size on black.
        private func draw(_ image: CGImage, _ cursor: Cursor?) -> CVPixelBuffer? {
            if pool == nil {
                CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                                   kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                                   kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
            }
            var made: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.setFillColor(CGColor(gray: 0, alpha: 1))
            context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let frame = Self.fit(CGSize(width: image.width, height: image.height), in: CGSize(width: width, height: height))
            context?.interpolationQuality = .medium
            context?.draw(image, in: frame)
            if let cursor {
                // Scaled as the page is; CoreGraphics counts from the bottom.
                let k = frame.width / cursor.source.width
                context?.draw(cursor.image, in: CGRect(x: frame.minX + cursor.rect.minX * k,
                                                       y: frame.maxY - (cursor.rect.minY + cursor.rect.height) * k,
                                                       width: cursor.rect.width * k, height: cursor.rect.height * k))
            }
            return buffer
        }

        private static func fit(_ size: CGSize, in room: CGSize) -> CGRect {
            let k = min(room.width / size.width, room.height / size.height)
            let drawn = CGSize(width: size.width * k, height: size.height * k)
            return CGRect(x: (room.width - drawn.width) / 2, y: (room.height - drawn.height) / 2, width: drawn.width, height: drawn.height)
        }

        /// The card rounds the shared page's corners, and the line round it shows there. Each
        /// row's cut-off end takes the colour of the page beside it, as if the page were square.
        private static func square(_ buffer: CVPixelBuffer, _ corners: CACornerMask, page: CGSize, radius: CGFloat) {
            guard !corners.isEmpty, CVPixelBufferGetPlaneCount(buffer) == 2,
                  CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for (plane, unit) in [(0, 1), (1, 2)] {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let width = CVPixelBufferGetWidthOfPlane(buffer, plane), height = CVPixelBufferGetHeightOfPlane(buffer, plane)
                let area = fit(page, in: CGSize(width: width, height: height))
                let r = Double(radius * area.width / page.width)
                let left = Int(area.minX), right = min(width, Int(area.maxX.rounded(.up))) - 1
                let top = Int(area.minY), bottom = min(height, Int(area.maxY.rounded(.up))) - 1
                let rows = Int(r.rounded(.up))
                guard rows > 0, right - left > 4 * rows, bottom - top > 4 * rows else { continue }
                for k in 0..<rows {
                    let dy = max(0, r - Double(k)), cut = min(rows + 1, Int((r - (r * r - dy * dy).squareRoot()).rounded(.up)) + 1)
                    for (y, isTop) in [(top + k, true), (bottom - k, false)] {
                        let row = base + y * stride
                        // Core Animation counts from the bottom.
                        if corners.contains(isTop ? .layerMinXMaxYCorner : .layerMinXMinYCorner) {
                            for x in left..<(left + cut) { memcpy(row + x * unit, row + (left + cut) * unit, unit) }
                        }
                        if corners.contains(isTop ? .layerMaxXMaxYCorner : .layerMaxXMinYCorner) {
                            for x in (right - cut + 1)...right { memcpy(row + x * unit, row + (right - cut) * unit, unit) }
                        }
                    }
                }
            }
        }

        /// `done` is called exactly once.
        func encode(_ picture: Picture, timestamp: Int64, keyFrame: Bool, done finish: @escaping @Sendable (Result) -> Void) {
            let once = Once()
            let done: @Sendable (Result) -> Void = { result in if once.claim() { finish(result) } }
            queue.async { [self] in
                guard valid, let session else { done(.broken); return }
                nonisolated(unsafe) let buffer: CVPixelBuffer
                switch picture {
                case .captured(let frame, let corners, let page):
                    Self.square(frame, corners, page: page, radius: TabShareOutline.pageRadius)
                    buffer = frame
                    previous = nil
                case .drawn(let image, let cursor):
                    guard let made = draw(image, cursor) else { done(.failed); return }
                    // A page that is not changing is not sent again, but for a frame a second.
                    if !keyFrame, let previous, timestamp - lastSent < 1_000_000, Self.same(made, previous, rows: height) {
                        done(.skipped)
                        return
                    }
                    buffer = made
                    previous = made
                }
                lastSent = timestamp
                let (width, height) = (self.width, self.height)
                let properties = keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
                let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                                                presentationTimeStamp: CMTime(value: timestamp, timescale: 1_000_000),
                                                duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { status, flags, sample in
                    if status == kVTInvalidSessionErr { done(.broken); return }
                    if status == noErr, flags.contains(.frameDropped) {
                        // Never sent: the next frame is compared with the one before it.
                        self.queue.async { if self.previous === buffer { self.previous = nil } }
                        done(.dropped); return
                    }
                    guard status == noErr, let sample, let block = sample.dataBuffer
                    else { done(.failed); return }
                    let length = CMBlockBufferGetDataLength(block)
                    var bytes = Data(count: length)
                    let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                    guard copied == noErr else { done(.failed); return }
                    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                    let isKey = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
                    var chunk: [String: Any] = ["d": bytes.base64EncodedString(), "k": isKey, "t": timestamp,
                                                "c": "avc1.640028", "w": width, "h": height]
                    if let format = sample.formatDescription,
                       let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                       let avcC = atoms["avcC"] as? Data, avcC.count > 3 {
                        chunk["c"] = String(format: "avc1.%02x%02x%02x", avcC[avcC.startIndex + 1], avcC[avcC.startIndex + 2], avcC[avcC.startIndex + 3])
                        if isKey { chunk["x"] = Self.prompt(avcC).base64EncodedString() }
                    }
                    done(.chunk(chunk))
                }
                if status != noErr { done(status == kVTInvalidSessionErr ? .broken : .failed) }
            }
        }

        /// The `avcC` record saying that no frame comes out of order, which VideoToolbox leaves out
        /// (reordering off or not). WebKit's decoder then holds back as many frames as the level
        /// allows — 14 at 800×400 — and a still page, sent once a second, showed its last change
        /// that many seconds late. It is said at the end of the SPS (H.264 E.1.1,
        /// `bitstream_restriction_flag`); libwebrtc rewrites the streams it receives the same way.
        /// One that does not read as expected is left as it is.
        static func prompt(_ avcC: Data) -> Data {
            let record = [UInt8](avcC)
            guard record.count > 8, record[5] & 31 == 1 else { return avcC }
            let end = 8 + (Int(record[6]) << 8 | Int(record[7]))
            guard end > 12, end <= record.count else { return avcC }
            // The bits, without the 3 that keeps a start code out of them.
            var bits: [Bool] = [], zeros = 0, at = 0
            for byte in record[8..<end] {
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                zeros = byte == 0 ? zeros + 1 : 0
                for shift in (0..<8).reversed() { bits.append(byte >> shift & 1 == 1) }
            }
            // Past the end every bit is set, so that nothing below runs on.
            func bit() -> Bool { defer { at += 1 }; return at < bits.count ? bits[at] : true }
            func number() -> Int {
                var length = 0
                while !bit() { length += 1 }
                return (0..<length).reduce(1) { value, _ in value &<< 1 | (bit() ? 1 : 0) } &- 1
            }
            func numbers(_ count: Int) { for _ in 0..<count { _ = number() } }
            func rates() {
                let count = number()
                at += 8
                for _ in 0...min(max(0, count), 31) { numbers(2); at += 1 }
                at += 20
            }
            at = 32
            numbers(1)
            if [100, 110, 122, 244, 44].contains(record[9]) {
                if number() == 3 { at += 1 }
                numbers(2)
                at += 1
                guard !bit() else { return avcC }   // Scaling lists: VideoToolbox sends none.
            }
            numbers(1)
            switch number() {
            case 0: numbers(1)
            case 1: at += 1; numbers(2); numbers(min(max(0, number()), 255))
            default: break
            }
            let references = number()
            at += 1
            numbers(2)
            if !bit() { at += 1 }
            at += 1
            if bit() { numbers(4) }
            let described = at
            if bit() {
                if bit() { if (0..<8).reduce(0, { value, _ in value << 1 | (bit() ? 1 : 0) }) == 255 { at += 32 } }
                if bit() { at += 1 }
                if bit() { at += 4; if bit() { at += 24 } }
                if bit() { numbers(2) }
                if bit() { at += 65 }
                let nal = bit()
                if nal { rates() }
                let vcl = bit()
                if vcl { rates() }
                if nal || vcl { at += 1 }
                at += 1
            } else {
                // None at all: one that says nothing else.
                bits.replaceSubrange(described..., with: [true] + [Bool](repeating: false, count: 8))
                at = bits.count
                bits.append(false)
            }
            guard at < bits.count, (0...16).contains(references) else { return avcC }
            func write(_ value: Int) {
                let length = (value + 1).bitWidth - (value + 1).leadingZeroBitCount
                bits += [Bool](repeating: false, count: length - 1)
                bits += (0..<length).reversed().map { (value + 1) >> $0 & 1 == 1 }
            }
            bits.removeSubrange(at...)
            bits += [true, true]
            // The limits there are when none are said, no frame out of order, and none kept but
            // those others refer to.
            for value in [2, 1, 16, 16, 0, references] { write(value) }
            bits.append(true)
            while bits.count % 8 != 0 { bits.append(false) }
            var made: [UInt8] = []
            zeros = 0
            for start in stride(from: 0, to: bits.count, by: 8) {
                let byte = bits[start..<(start + 8)].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
                if zeros >= 2, byte <= 3 { made.append(3); zeros = 0 }
                made.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
            }
            return Data(record[..<6] + [UInt8(made.count >> 8), UInt8(made.count & 255)] + made + record[end...])
        }

        /// The encoder may report a frame both by its status and through its handler.
        private final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }

        private static func same(_ a: CVPixelBuffer, _ b: CVPixelBuffer, rows: Int) -> Bool {
            CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            guard CVPixelBufferGetBytesPerRow(a) == CVPixelBufferGetBytesPerRow(b),
                  let x = CVPixelBufferGetBaseAddress(a), let y = CVPixelBufferGetBaseAddress(b) else { return false }
            return memcmp(x, y, CVPixelBufferGetBytesPerRow(a) * rows) == 0
        }
    }
}
