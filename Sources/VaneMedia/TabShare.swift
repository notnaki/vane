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
/// The picture is `WKWebView.takeSnapshot` — measured on macOS 27 at about 2.3 ms for a
/// 1440-point page, with fresh frames at the page's own rate — encoded to H.264 on the
/// hardware encoder and handed to the asking page as base64, where WebCodecs decodes it
/// into a `VideoTrackGenerator` track (`TabShareScripts`). No Screen Recording permission is
/// involved, as there is none in Chrome. The sound is the shared page's own audio graph,
/// copied off by the tap half of `TabShareScripts`, relayed through here.
///
/// Everything reaches a page as the reply to a message it sent: the asking page pulls video
/// and sound (`pull`), each tapping frame waits to be told to tap (`wait`). Nothing is ever
/// evaluated in a page to feed it, so no page is handed a user gesture by a share.
///
/// A shared tab out of sight must keep drawing, which a hidden web view does not: the page
/// card conceals it instead (`WebHost.conceal`), and `TabShares.busy` keeps it out of
/// suspension and in the window.
@MainActor enum TabShareService {
    // MARK: - Wiring

    package static func install() {
        TabShareHooks.install = { TabShareScripts.install(on: $0) }
        TabShareHooks.attach = { attach($0, to: $1) }
        TabShareHooks.documentEnded = { documentEnded($0) }
        TabShareHooks.released = { released($0) }
        TabShareHooks.mainResponse = { tab, response in policies[tab.id] = displayCaptureAllowed(response) ? nil : false }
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
                guard let tab, let web = tab.existingWeb, message.webView === web,
                      TabShareService.mayAsk(message.frameInfo, in: web) else { return }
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
    /// Windows with a picker up: one at a time, as with every other site question.
    private static var choosing: Set<ObjectIdentifier> = []
    private static var nextSource = 0

    #if DEBUG
    /// Fixtures answer the picker themselves: no popover, nothing on screen.
    static var chooserForTesting: ((Request) -> Choice)?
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

    /// The main frame, or a frame of the same origin, as `display-capture`'s default
    /// allowlist (`self`) has it.
    static func mayAsk(_ frame: WKFrameInfo, in web: WKWebView) -> Bool {
        if frame.isMainFrame { return true }
        guard let url = web.url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return false }
        let origin = frame.securityOrigin
        let port = url.port ?? 0
        return origin.protocol.lowercased() == scheme && origin.host.lowercased() == host
            && (origin.port == port || (origin.port == 0 && port == 0))
    }

    /// `Permissions-Policy: display-capture=…` (and the older `Feature-Policy`) on the
    /// page's own response.
    static func displayCaptureAllowed(_ response: HTTPURLResponse?) -> Bool {
        guard let response else { return true }
        if let header = response.value(forHTTPHeaderField: "Permissions-Policy") {
            for member in header.split(separator: ",") {
                let parts = member.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[0].lowercased() == "display-capture" else { continue }
                let value = parts[1].lowercased()
                if value == "*" { return true }
                guard value.hasPrefix("(") else { return false }
                let items = value.dropFirst().dropLast().split(separator: " ").map(String.init)
                return items.contains("self") || items.contains("*")
            }
        }
        if let header = response.value(forHTTPHeaderField: "Feature-Policy") {
            for member in header.split(separator: ";") {
                let words = member.split(separator: " ").map { $0.lowercased() }
                guard words.first == "display-capture" else { continue }
                return words.dropFirst().contains { $0 == "'self'" || $0 == "*" }
            }
        }
        return true
    }

    // MARK: - The request

    private static func request(_ op: String, _ body: [String: Any], message: WKScriptMessage, tab: Tab, reply: @escaping Reply) {
        guard let web = tab.existingWeb, mayAsk(message.frameInfo, in: web) else { reply(nil); return }
        if op == "request" {
            Task { @MainActor in reply(await ask(body, message: message, tab: tab, web: web)) }
            return
        }
        // Everything else names a share this very frame asked for.
        guard let id = (body["id"] as? String).flatMap(UUID.init), let capture = captures[id],
              capture.session.requester === tab, sameFrame(capture.frame, message.frameInfo)
        else { reply(op == "pull" ? ["ended": true] : nil); return }
        switch op {
        case "ready": reply(capture.start(audio: body["audio"] as? Bool == true))
        case "pull": capture.pull(video: body["kind"] as? String != "audio", reply: reply)
        case "stop": end(capture); reply(nil)
        case "keyframe": capture.forceKeyFrame = true; reply(nil)
        case "focus": capture.focus(body["focus"] as? Bool == true); reply(nil)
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
        guard let gesture = gestures.removeValue(forKey: tab.id), ContinuousClock.now - gesture < .seconds(5) else { return webkit }
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        let local = ["localhost", "127.0.0.1", "::1"].contains(origin.host)
        guard origin.protocol == "https" || local else { return webkit }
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
        switch constraint(video?["displaySurface"]) {
        case "window": asked.pane = .window
        case "monitor" where asked.screens: asked.pane = .screen
        default: break
        }
        let choice = await choose(asked, web: web)
        guard !tab.tornDown, tab.existingWeb === web else { return ["choice": "cancel"] }
        switch choice {
        case .cancel: return ["choice": "cancel"]
        case .system:
            // Inside the evaluation's user gesture: the page's own click was spent on the
            // picker. The entry point's name is this web view's own, never the page's word.
            let made = try? await web.callAsyncJavaScript("return window[k].system(r)", arguments: ["k": key, "r": request],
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
                  fixture || candidates(for: tab, includeSelf: true).contains(where: { $0 === source }) else { return ["choice": "cancel"] }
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
                    "width": capture.size.width, "height": capture.size.height, "fps": capture.fps]
        }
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

    /// The tabs the page may be shown: this profile's, private only for a private request,
    /// never a locked folder's, and only real pages. This window's first, in sidebar order.
    private static func candidates(for requester: Tab, includeSelf: Bool) -> [Tab] {
        let stores = TabStore.all.filter { $0.profileID == requester.profileID && $0.isPrivate == requester.isPrivate }
        let mine = stores.filter { $0.everyTab.contains { $0 === requester } }
        var seen = Set<UUID>(), out: [Tab] = []
        if includeSelf { out.append(requester); seen.insert(requester.id) }
        for store in mine + stores.filter({ store in !mine.contains { $0 === store } }) {
            for tab in store.everyTab where !seen.contains(tab.id) && !tab.tornDown && !store.isTabLocked(tab.id)
                && tab.easelSession == nil && tab.vanePage == nil && tab !== requester && tab.currentURL != nil {
                seen.insert(tab.id); out.append(tab)
            }
        }
        return out
    }

    private static func choose(_ request: Request, web: WKWebView) async -> Choice {
        #if DEBUG
        if let chooserForTesting { return chooserForTesting(request) }
        #endif
        guard let window = web.window, window.isVisible, !web.isOutOfSight, window.attachedSheet == nil,
              SitePermissions.activePrompt(in: window) == nil, !choosing.contains(ObjectIdentifier(window))
        else { return .cancel }
        choosing.insert(ObjectIdentifier(window))
        defer { choosing.remove(ObjectIdentifier(window)) }
        var choice = Choice.cancel
        let prompt = SitePermissionPrompt(width: 600) { respond in
            AnyView(TabSharePicker(request: request) { picked in
                choice = picked
                if case .cancel = picked { respond(.abort) } else { respond(.OK) }
            })
        }
        // The page that asked has to stay the page on screen for as long as the question is.
        let tab = request.requester
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                if tab.existingWeb !== web || web.window !== window || web.isOutOfSight { prompt.finish(.abort) }
            }
        }
        let response = await prompt.present(in: window, tabID: tab.id)
        monitor.cancel()
        return response == .OK ? choice : .cancel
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
        for frame in audioFrames.removeValue(forKey: tab.id) ?? [] { frame.answer(nil) }
        for capture in Array(captures.values) where capture.session.requester === tab { end(capture) }
    }

    /// The tab let go of its page — a close, or a suspension — so nothing is left to show.
    static func released(_ tab: Tab) {
        documentEnded(tab)
        policies[tab.id] = nil
        for capture in Array(captures.values) where capture.session.source === tab { end(capture) }
    }

    static func retarget(_ session: TabShares.Session, to tab: Tab) {
        guard let capture = captures[session.id], session.source !== tab, !tab.tornDown, !tab.needsRecovery else { return }
        let old = session.source
        if tab.suspended { tab.resume() }
        guard tab.existingWeb != nil else { return }
        TabShares.shared.retarget(session, to: tab)
        capture.forceKeyFrame = true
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
        /// Native's number for this graph in the receiving page's mixer: never the page's token.
        let source: Int
        private var waiting: (reply: Reply, on: Bool, quiet: Bool, id: Int)?
        private var waits = 0

        init(key: AnyHashable, token: String, document: AnyHashable?, main: Bool, source: Int) {
            self.key = key; self.token = token; self.document = document; self.main = main; self.source = source
        }

        /// Held until the tab's arming differs from what the frame last heard, or a minute.
        @MainActor func wait(_ reply: @escaping Reply, on: Bool, quiet: Bool, now: (on: Bool, quiet: Bool)) {
            answer(["on": now.on, "quiet": now.quiet])
            if now.on != on || now.quiet != quiet { reply(["on": now.on, "quiet": now.quiet]); return }
            waits += 1
            let id = waits
            waiting = (reply, on, quiet, id)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard let self, self.waiting?.id == id else { return }
                self.answer(["on": on, "quiet": quiet])
            }
        }

        @MainActor func update(_ now: (on: Bool, quiet: Bool)) {
            guard let waiting, waiting.on != now.on || waiting.quiet != now.quiet else { return }
            answer(["on": now.on, "quiet": now.quiet])
        }

        @MainActor func answer(_ value: Any?) {
            guard let waiting else { return }
            self.waiting = nil
            waiting.reply(value)
        }
    }

    private static let tokenPattern = /^[0-9a-f]{1,16}$/
    /// Strict standard base64: whole quads, padding only at the end.
    private static let base64Pattern = /^(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?$/

    static func validToken(_ value: Any?) -> String? {
        guard let token = value as? String, token.wholeMatch(of: tokenPattern) != nil else { return nil }
        return token
    }

    static func validBase64(_ value: Any?, limit: Int) -> String? {
        guard let data = value as? String, data.utf8.count <= limit, data.utf8.count % 4 == 0,
              data.wholeMatch(of: base64Pattern) != nil else { return nil }
        return data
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
            // One entry per frame: a frame's new document replaces its last.
            if let index = frames.firstIndex(where: { $0.key == key }) { frames.remove(at: index).answer(nil) }
            nextSource += 1
            frames.append(AudioFrame(key: key, token: token, document: document(info), main: info.isMainFrame, source: nextSource))
            // Ceiling: 64 per page, oldest first, never the main frame.
            while frames.count > 64, let index = frames.firstIndex(where: { !$0.main }) { frames.remove(at: index).answer(nil) }
            audioFrames[tab.id] = frames
            reply(true)
        case "wait":
            guard let frame = frame(for: message, token: token, tab: tab) else { reply(nil); return }
            frame.wait(reply, on: body["on"] as? Bool == true, quiet: body["quiet"] as? Bool == true, now: arming(tab))
        case "pcm":
            guard let data = validBase64(body["data"], limit: 128 * 1024),
                  let rate = body["sr"] as? Double, (8000...192_000).contains(rate),
                  let graph = body["ctx"] as? Int, (0..<256).contains(graph),
                  let frame = frame(for: message, token: token, tab: tab) else { reply(nil); return }
            // One ring in the mixer per audio graph: a frame may have several.
            for capture in captures.values where capture.session.source === tab && capture.audioLive {
                capture.push(source: frame.source * 256 + graph, rate: Int(rate), base64: data)
            }
            reply(nil)
        default: reply(nil)
        }
    }

    private static func arming(_ tab: Tab) -> (on: Bool, quiet: Bool) {
        let live = captures.values.filter { $0.session.source === tab && $0.audioLive }
        return (!live.isEmpty, live.contains { $0.quiet })
    }

    /// Tell every audio frame in the tab, through its waiting message, whether anyone is listening.
    static func updateArming(_ tab: Tab) {
        let now = arming(tab)
        for frame in audioFrames[tab.id] ?? [] { frame.update(now) }
    }

    // MARK: - The capture

    /// One share's picture and sound, from the source page to the asking one.
    @MainActor final class Capture {
        let session: TabShares.Session
        /// The asking page's web view, and the frame in it that asked.
        let web: WKWebView
        let frame: WKFrameInfo
        let fps: Int
        /// The track's size, fixed for the share as Chrome keeps it: a page that resizes, or a
        /// new tab shared instead, is scaled into it.
        let size: (width: Int, height: Int)
        let quiet: Bool
        fileprivate(set) var audioLive = false
        var forceKeyFrame = true
        private var timer: Timer?
        private var started = false
        private var snapping = false, encoding = 0
        private var encoder: Encoder?
        private var generation = 0
        private let clock = ContinuousClock.now
        private var lastFrame: ContinuousClock.Instant?
        private var lastPull = ContinuousClock.now
        private var focused = false
        private var video: [[String: Any]] = [], audio: [[String: Any]] = []
        private var videoPull: (reply: Reply, id: Int)?, audioPull: (reply: Reply, id: Int)?
        private var pulls = 0
        private var readyTimeout: Task<Void, Never>?

        init(session: TabShares.Session, web: WKWebView, frame: WKFrameInfo, video: [String: Any]?, quiet: Bool) {
            self.session = session; self.web = web; self.frame = frame; self.quiet = quiet
            func number(_ name: String) -> Double? {
                if let n = video?[name] as? Double { return n }
                guard let c = video?[name] as? [String: Any] else { return nil }
                return [c["max"], c["ideal"]].compactMap { $0 as? Double }.min()
            }
            fps = Int(min(60, max(1, number("frameRate") ?? 30)))
            // 1080p unless the site asks for more, up to 4K.
            let maxWidth = Int(min(3840, max(16, number("width") ?? 1920)))
            let maxHeight = Int(min(2160, max(16, number("height") ?? 1080)))
            var width = 1280.0, height = 720.0
            if let page = session.source?.existingWeb, page.bounds.width >= 2, page.bounds.height >= 2 {
                let scale = page.window?.backingScaleFactor ?? 2
                width = page.bounds.width * scale; height = page.bounds.height * scale
            }
            let fit = min(1, Double(maxWidth) / width, Double(maxHeight) / height)
            size = (max(16, Int(width * fit) & ~1), max(16, Int(height * fit) & ~1))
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
            let timer = Timer(timeInterval: 1 / Double(fps), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            tick()
            return true
        }

        func stop() {
            readyTimeout?.cancel()
            timer?.invalidate(); timer = nil
            started = false
            audioLive = false
            encoder?.invalidate(); encoder = nil
            video = []; audio = []
            if let videoPull { self.videoPull = nil; videoPull.reply(["ended": true]) }
            if let audioPull { self.audioPull = nil; audioPull.reply(["ended": true]) }
        }

        /// Chrome brings the shared tab forward once, as capture starts, unless the page's
        /// CaptureController said not to.
        func focus(_ wanted: Bool) {
            guard !focused else { return }
            focused = true
            guard wanted, let source = session.source, source !== session.requester,
                  let store = TabStore.all.first(where: { $0.everyTab.contains { $0 === source } }),
                  Windows.reveal(source, in: store), let window = store.window else { return }
            if window !== web.window { window.makeKeyAndOrderFront(nil) }
        }

        // MARK: Pulls

        /// Answered at once with what is queued, or held until something comes, for up to a
        /// second. One pull of each kind at a time; the page pulls again only once it has
        /// decoded the last, so a page that falls behind is not sent more.
        func pull(video wantsVideo: Bool, reply: @escaping Reply) {
            if wantsVideo {
                lastPull = .now
                videoPull.map { $0.reply(["chunks": []]) }
                videoPull = nil
                if !video.isEmpty { reply(["chunks": video]); video = []; return }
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

        private func deliver(_ chunk: [String: Any]) {
            if let videoPull { self.videoPull = nil; videoPull.reply(["chunks": [chunk]]); return }
            video.append(chunk)
        }

        fileprivate func push(source: Int, rate: Int, base64: String) {
            let chunk: [String: Any] = ["s": source, "r": rate, "d": base64]
            if let audioPull { self.audioPull = nil; audioPull.reply(["chunks": [chunk]]); return }
            // ponytail: a page that falls behind loses audio rather than queueing it. The
            // mixer would only skip ahead over a backlog anyway.
            audio.append(chunk)
            if audio.count > 25 { audio.removeFirst(audio.count - 25) }
        }

        // MARK: Frames

        /// One frame: a snapshot, unless the asking page is still busy with the last ones —
        /// then this tick is skipped rather than encoded and dropped, which would break the
        /// chain of frames the decoder needs.
        private func tick() {
            guard started else { return }
            // An asking page that stopped pulling (closed frame, frozen page) ends the share.
            if ContinuousClock.now - lastPull > .seconds(10) { TabShareService.end(self); return }
            guard !snapping, encoding + video.count < 2 else { return }
            // Battery Saver: 15 frames a second at most.
            let rate = BatterySaver.shared.isActive ? min(fps, 15) : fps
            let now = ContinuousClock.now
            if let lastFrame, now - lastFrame < .seconds(0.9 / Double(rate)) { return }
            guard let page = session.source?.existingWeb, page.window != nil,
                  page.bounds.width >= 2, page.bounds.height >= 2 else { return }
            lastFrame = now
            snapping = true
            let scale = page.window?.backingScaleFactor ?? 2
            let fit = min(Double(size.width) / (page.bounds.width * scale), Double(size.height) / (page.bounds.height * scale))
            let config = WKSnapshotConfiguration()
            config.snapshotWidth = NSNumber(value: Double(page.bounds.width) * min(1, fit))
            page.takeSnapshot(with: config) { [weak self] image, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.snapping = false
                    guard self.started, let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                    self.encode(cg, at: Int64((ContinuousClock.now - self.clock) / .microseconds(1)))
                }
            }
        }

        private func encode(_ image: CGImage, at timestamp: Int64) {
            if encoder == nil {
                generation += 1
                encoder = Encoder(width: size.width, height: size.height, fps: fps)
                forceKeyFrame = true
            }
            guard let encoder else { return }
            let key = forceKeyFrame, generation = self.generation
            forceKeyFrame = false
            encoding += 1
            encoder.encode(image, timestamp: timestamp, keyFrame: key) { [weak self] result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.encoding = max(0, self.encoding - 1)
                        guard self.started, generation == self.generation else { return }
                        switch result {
                        case .chunk(let chunk): self.deliver(chunk)
                        case .skipped: break
                        case .failed:
                            // A frame missing from the chain: the next has to be a key frame.
                            self.forceKeyFrame = true
                        case .broken:
                            // A session the system took away: a new one, and its chunks only.
                            self.encoder?.invalidate(); self.encoder = nil
                        }
                    }
                }
            }
        }
    }

    // MARK: - Encoding

    /// Realtime H.264 on the hardware encoder, at one size for the whole share: no
    /// reordering, a key frame at least every two seconds, and the `avcC` record with every
    /// key frame, which is what WebCodecs takes as its decoder description. Drawing,
    /// comparing, encoding and base64 all happen on its own queue.
    final class Encoder: @unchecked Sendable {
        enum Result: @unchecked Sendable {
            case chunk([String: Any])
            /// The same picture as the last frame, sent under a second ago.
            case skipped
            case failed
            case broken
        }
        let width: Int, height: Int
        private let session: VTCompressionSession?
        /// Only read and written on `queue`.
        private var valid = true
        private var previous: CVPixelBuffer?
        private var lastSent: Int64 = .min
        private let queue = DispatchQueue(label: "com.vane.tabshare.encode", qos: .userInteractive)

        init(width: Int, height: Int, fps: Int) {
            self.width = width; self.height = height
            var made: VTCompressionSession?
            VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                       codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                       imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                                               kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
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
            VTCompressionSessionPrepareToEncodeFrames(made)
        }

        func invalidate() {
            queue.async { [self] in
                valid = false
                previous = nil
                if let session { VTCompressionSessionInvalidate(session) }
            }
        }

        /// Drawn letterboxed into the share's size, centred on black. `done` is called exactly once.
        func encode(_ image: CGImage, timestamp: Int64, keyFrame: Bool, done finish: @escaping @Sendable (Result) -> Void) {
            let once = Once()
            let done: @Sendable (Result) -> Void = { result in if once.claim() { finish(result) } }
            queue.async { [self] in
                guard valid, let session else { done(.broken); return }
                guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { done(.broken); return }
                var made: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                guard let buffer = made else { done(.failed); return }
                CVPixelBufferLockBaseAddress(buffer, [])
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                        bitsPerComponent: 8, bytesPerRow: rowBytes,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                context?.setFillColor(CGColor(gray: 0, alpha: 1))
                context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
                let fit = min(Double(width) / Double(image.width), Double(height) / Double(image.height))
                let drawn = CGSize(width: Double(image.width) * fit, height: Double(image.height) * fit)
                context?.interpolationQuality = .medium
                context?.draw(image, in: CGRect(x: (Double(width) - drawn.width) / 2, y: (Double(height) - drawn.height) / 2,
                                                width: drawn.width, height: drawn.height))
                // A page that is not changing is not sent again, but for a frame a second.
                if !keyFrame, let previous, timestamp - lastSent < 1_000_000, Self.same(buffer, previous, rows: height) {
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    done(.skipped)
                    return
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                previous = buffer
                lastSent = timestamp
                let (width, height) = (self.width, self.height)
                let properties = keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
                let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                                                presentationTimeStamp: CMTime(value: timestamp, timescale: 1_000_000),
                                                duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { status, flags, sample in
                    if status == kVTInvalidSessionErr { done(.broken); return }
                    guard status == noErr, !flags.contains(.frameDropped), let sample, let block = sample.dataBuffer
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
                        if isKey { chunk["x"] = avcC.base64EncodedString() }
                    }
                    done(.chunk(chunk))
                }
                if status != noErr { done(status == kVTInvalidSessionErr ? .broken : .failed) }
            }
        }

        /// The encoder may report a frame both by its status and through its handler.
        private final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }

        private static func same(_ a: CVPixelBuffer, _ b: CVPixelBuffer, rows: Int) -> Bool {
            CVPixelBufferLockBaseAddress(b, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            guard CVPixelBufferGetBytesPerRow(a) == CVPixelBufferGetBytesPerRow(b),
                  let x = CVPixelBufferGetBaseAddress(a), let y = CVPixelBufferGetBaseAddress(b) else { return false }
            return memcmp(x, y, CVPixelBufferGetBytesPerRow(a) * rows) == 0
        }
    }
}
