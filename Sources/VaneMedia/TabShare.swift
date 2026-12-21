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
/// into a `VideoTrackGenerator` track (`TabShareScripts.request`). No Screen Recording
/// permission is involved, as there is none in Chrome. The sound is the shared page's own
/// audio graph, copied off by `TabShareScripts.tap`, relayed through here.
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
                guard let tab, message.frameInfo.isMainFrame, message.webView === tab.existingWeb else { return }
                gestures[tab.id] = .now
            }
        }
    }

    /// The reply form, so a request's answer is the promise the page is awaiting.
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
                if tap { replyHandler(TabShareService.tap(op, body, message: message, tab: tab), nil); return }
                Task { @MainActor in replyHandler(await TabShareService.request(op, body, message: message, tab: tab), nil) }
            }
        }
    }

    // MARK: - State

    /// When each tab's isolated world last saw a click.
    private static var gestures: [UUID: ContinuousClock.Instant] = [:]
    /// The live capture behind each `TabShares.Session`.
    private static var captures: [UUID: Capture] = [:]
    /// Frames of each tab whose page has an audio graph, by the token its tap script made.
    private static var audioFrames: [UUID: [String: WKFrameInfo]] = [:]
    /// Windows with a picker up: one at a time, as with every other site question.
    private static var choosing: Set<ObjectIdentifier> = []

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
    }

    enum Choice {
        case tab(Tab, audio: Bool)
        /// Window or Entire Screen: WebKit's own call, and the macOS picker.
        case system
        case cancel
    }

    // MARK: - The request

    private static func request(_ op: String, _ body: [String: Any], message: WKScriptMessage, tab: Tab) async -> Any? {
        guard message.frameInfo.isMainFrame else { return nil }
        switch op {
        case "request": return await ask(body, message: message, tab: tab)
        case "ready":
            guard let id = (body["id"] as? String).flatMap(UUID.init), let capture = captures[id],
                  capture.session.requester === tab else { return nil }
            capture.start(audio: body["audio"] as? Bool == true)
        case "stop":
            guard let id = (body["id"] as? String).flatMap(UUID.init), let capture = captures[id],
                  capture.session.requester === tab else { return nil }
            end(capture, tellPage: false)
        case "keyframe":
            guard let id = (body["id"] as? String).flatMap(UUID.init), let capture = captures[id],
                  capture.session.requester === tab else { return nil }
            capture.forceKeyFrame = true
        default: break
        }
        return nil
    }

    private static func ask(_ body: [String: Any], message: WKScriptMessage, tab: Tab) async -> [String: Any] {
        let webkit: [String: Any] = ["choice": "webkit"]
        guard let key = body["key"] as? String, key.range(of: #"^__vaneTabShare_[0-9a-f]{1,17}$"#, options: .regularExpression) != nil,
              let request = body["request"] as? Int, let web = tab.existingWeb, message.webView === web else { return webkit }
        // The click must be the user's, seen by the world the page cannot reach. Without it,
        // the page gets whatever WebKit itself says to a call with no gesture.
        guard let gesture = gestures.removeValue(forKey: tab.id), ContinuousClock.now - gesture < .seconds(2) else { return webkit }
        let origin = message.frameInfo.securityOrigin
        let local = ["localhost", "127.0.0.1", "::1"].contains(origin.host)
        guard origin.protocol == "https" || local else { return webkit }
        let options = body["options"] as? [String: Any] ?? [:]
        let site = origin.host.isEmpty ? "this page" : origin.host
        let includeSelf = options["preferCurrentTab"] as? Bool == true || options["selfBrowserSurface"] as? String == "include"
        let asked = Request(requester: tab, site: site, candidates: candidates(for: tab, includeSelf: includeSelf),
                            wantsAudio: wants(options["audio"]), preferCurrentTab: options["preferCurrentTab"] as? Bool == true)
        let choice = await choose(asked, web: web)
        guard !tab.tornDown, tab.existingWeb === web else { return ["choice": "cancel"] }
        switch choice {
        case .cancel: return ["choice": "cancel"]
        case .system:
            // Inside the evaluation's user gesture: the page's own click was spent on the picker.
            let made = try? await web.callAsyncJavaScript("return window[k].system(r)", arguments: ["k": key, "r": request],
                                                          in: nil, contentWorld: .page) as? Bool
            return ["choice": made == true ? "system" : "cancel"]
        case .tab(let source, let audio):
            if source.suspended { source.resume() }
            let session = TabShares.Session(source: source, requester: tab, site: site, audio: audio && asked.wantsAudio)
            let capture = Capture(session: session, web: web, key: key, video: options["video"] as? [String: Any])
            captures[session.id] = capture
            TabShares.shared.add(session)
            capture.armTimeout()
            return ["choice": "tab", "id": session.id.uuidString, "audio": session.audio,
                    "width": capture.size.width, "height": capture.size.height, "fps": capture.fps]
        }
    }

    private static func wants(_ audio: Any?) -> Bool {
        if let flag = audio as? Bool { return flag }
        return audio is [String: Any]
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
        captures[session.id].map { end($0, tellPage: true) }
    }

    private static func end(_ capture: Capture, tellPage: Bool) {
        guard captures.removeValue(forKey: capture.session.id) != nil else { return }
        capture.stop()
        if tellPage, capture.session.requester?.existingWeb === capture.web {
            capture.web.evaluateJavaScript("window['\(capture.key)'].end('\(capture.session.id.uuidString)'); 0",
                                           in: nil, in: .page, completionHandler: nil)
        }
        let source = capture.session.source
        TabShares.shared.remove(capture.session)
        source.map(updateArming)
    }

    /// The asking page's document is gone, and its tracks with it. A shared page that
    /// navigates stays shared, as in Chrome; its new document's taps say hello again.
    static func documentEnded(_ tab: Tab) {
        gestures[tab.id] = nil
        audioFrames[tab.id] = nil
        for capture in Array(captures.values) where capture.session.requester === tab { end(capture, tellPage: false) }
    }

    /// The tab let go of its page — a close, or a suspension — so nothing is left to show.
    static func released(_ tab: Tab) {
        documentEnded(tab)
        for capture in Array(captures.values) where capture.session.source === tab { end(capture, tellPage: true) }
    }

    static func retarget(_ session: TabShares.Session, to tab: Tab) {
        guard let capture = captures[session.id], session.source !== tab, !tab.tornDown else { return }
        let old = session.source
        if tab.suspended { tab.resume() }
        TabShares.shared.retarget(session, to: tab)
        capture.forceKeyFrame = true
        old.map(updateArming)
        updateArming(tab)
    }

    // MARK: - Audio

    /// The tap's messages: a frame saying it has an audio graph, and its samples.
    private static func tap(_ op: String, _ body: [String: Any], message: WKScriptMessage, tab: Tab) -> Any? {
        guard let token = body["token"] as? String, token.count <= 17 else { return nil }
        switch op {
        case "hello":
            var frames = audioFrames[tab.id] ?? [:]
            // ponytail: frames are not told apart when they go; a document that is gone
            // only fails its next evaluation. Ceiling: 64 per page, oldest dropped first.
            if frames.count >= 64, let any = frames.keys.first { frames[any] = nil }
            frames[token] = message.frameInfo
            audioFrames[tab.id] = frames
            return ["armed": armed(tab)]
        case "pcm":
            guard let data = body["data"] as? String, data.utf8.count <= 128 * 1024,
                  let rate = body["sr"] as? Double, (8000...192_000).contains(rate),
                  audioFrames[tab.id]?[token] != nil else { return nil }
            for capture in captures.values where capture.session.source === tab && capture.audioLive {
                capture.sendAudio(source: token, rate: Int(rate), base64: data)
            }
        default: break
        }
        return nil
    }

    private static func armed(_ tab: Tab) -> Bool {
        captures.values.contains { $0.session.source === tab && $0.audioLive }
    }

    /// Start or stop every audio tap in the tab to match whether anyone is listening.
    static func updateArming(_ tab: Tab) {
        guard let web = tab.existingWeb, let frames = audioFrames[tab.id] else { return }
        let on = armed(tab)
        for (token, frame) in frames {
            web.evaluateJavaScript("window['__vaneTabAudio_\(token)'](\(on)); 0", in: frame, in: .page, completionHandler: nil)
        }
    }

    // MARK: - The capture

    /// One share's picture and sound, from the source page to the asking one.
    @MainActor final class Capture {
        let session: TabShares.Session
        /// The asking page's web view and its script's entry point.
        let web: WKWebView
        let key: String
        let fps: Int
        /// The most the site asked for, in pixels, if it said.
        private let maxWidth: Int, maxHeight: Int
        private(set) var size: (width: Int, height: Int) = (1280, 720)
        fileprivate(set) var audioLive = false
        var forceKeyFrame = true
        private var timer: Timer?
        private var started = false
        private var inFlight = 0, snapping = false
        private var frame: Int64 = 0
        private var encoder: Encoder?
        private var audioInFlight = 0
        private var readyTimeout: Task<Void, Never>?

        init(session: TabShares.Session, web: WKWebView, key: String, video: [String: Any]?) {
            self.session = session; self.web = web; self.key = key
            func number(_ name: String) -> Double? {
                if let n = video?[name] as? Double { return n }
                guard let c = video?[name] as? [String: Any] else { return nil }
                return [c["max"], c["ideal"]].compactMap { $0 as? Double }.min()
            }
            fps = Int(min(60, max(1, number("frameRate") ?? 30)))
            maxWidth = Int(min(3840, max(16, number("width") ?? 3840)))
            maxHeight = Int(min(2160, max(16, number("height") ?? 2160)))
            if let target = targetSize() { size = target }
        }

        /// A page that never builds its tracks never gets frames.
        func armTimeout() {
            readyTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, !started else { return }
                TabShareService.end(self, tellPage: true)
            }
        }

        func start(audio: Bool) {
            guard !started else { return }
            started = true
            readyTimeout?.cancel()
            audioLive = audio && session.audio
            if let source = session.source { TabShareService.updateArming(source) }
            let timer = Timer(timeInterval: 1 / Double(fps), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            tick()
        }

        func stop() {
            readyTimeout?.cancel()
            timer?.invalidate(); timer = nil
            audioLive = false
            encoder?.invalidate(); encoder = nil
        }

        /// The source page's size in pixels, inside what the site asked for, even.
        private func targetSize() -> (width: Int, height: Int)? {
            guard let page = session.source?.existingWeb, page.bounds.width >= 2, page.bounds.height >= 2 else { return nil }
            let scale = page.window?.backingScaleFactor ?? 2
            var width = Double(page.bounds.width * scale), height = Double(page.bounds.height * scale)
            let fit = min(1, Double(maxWidth) / width, Double(maxHeight) / height)
            width *= fit; height *= fit
            return (max(2, Int(width) & ~1), max(2, Int(height) & ~1))
        }

        /// One frame: a snapshot, unless the asking page is still busy with the last ones —
        /// then this tick is skipped rather than encoded and dropped, which would break
        /// the chain of frames the decoder needs.
        private func tick() {
            guard !snapping, inFlight < 2, let page = session.source?.existingWeb, page.window != nil,
                  let target = targetSize() else { return }
            snapping = true
            let config = WKSnapshotConfiguration()
            config.snapshotWidth = NSNumber(value: Double(target.width) / Double(page.window?.backingScaleFactor ?? 2))
            page.takeSnapshot(with: config) { [weak self] image, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.snapping = false
                    guard self.timer != nil, let image,
                          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                    self.encode(cg, size: target)
                }
            }
        }

        private func encode(_ image: CGImage, size target: (width: Int, height: Int)) {
            if encoder == nil || encoder!.width != target.width || encoder!.height != target.height {
                encoder?.invalidate()
                encoder = Encoder(width: target.width, height: target.height, fps: fps) { [weak self] chunk in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.send(chunk) } }
                }
                size = target
                forceKeyFrame = true
            }
            let key = forceKeyFrame
            forceKeyFrame = false
            frame += 1
            encoder?.encode(image, frame: frame, fps: fps, keyFrame: key)
        }

        private func send(_ chunk: Encoder.Chunk) {
            guard timer != nil else { return }
            let description = chunk.description.map { "'\($0.base64EncodedString())'" } ?? "null"
            let js = "window['\(key)'].v('\(session.id.uuidString)','\(chunk.data.base64EncodedString())',"
                + "\(chunk.key ? 1 : 0),\(chunk.timestamp),\(description),'\(chunk.codec)',\(chunk.width),\(chunk.height)); 0"
            inFlight += 1
            web.evaluateJavaScript(js, in: nil, in: .page) { [weak self] _ in
                MainActor.assumeIsolated { if let self { self.inFlight = max(0, self.inFlight - 1) } }
            }
        }

        fileprivate func sendAudio(source: String, rate: Int, base64: String) {
            // ponytail: a page that falls behind loses audio rather than queueing it. The
            // mixer would only skip ahead over a backlog anyway.
            guard audioInFlight < 25 else { return }
            audioInFlight += 1
            web.evaluateJavaScript("window['\(key)'].a('\(session.id.uuidString)','\(source)',\(rate),'\(base64)'); 0",
                                   in: nil, in: .page) { [weak self] _ in
                MainActor.assumeIsolated { if let self { self.audioInFlight = max(0, self.audioInFlight - 1) } }
            }
        }
    }

    // MARK: - Encoding

    /// Realtime H.264 on the hardware encoder: no reordering, a key frame at least every two
    /// seconds, and the `avcC` record with every key frame, which is what WebCodecs takes as
    /// its decoder description.
    final class Encoder: @unchecked Sendable {
        struct Chunk: Sendable {
            let data: Data
            let key: Bool
            let timestamp: Int64
            let description: Data?
            let codec: String
            let width: Int, height: Int
        }
        let width: Int, height: Int
        private let session: VTCompressionSession?
        /// Only read and written on `queue`.
        private var valid = true
        private let output: @Sendable (Chunk) -> Void
        private let queue = DispatchQueue(label: "com.vane.tabshare.encode", qos: .userInteractive)

        init(width: Int, height: Int, fps: Int, output: @escaping @Sendable (Chunk) -> Void) {
            self.width = width; self.height = height; self.output = output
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
                if let session { VTCompressionSessionInvalidate(session) }
            }
        }

        /// Drawn and encoded off the main thread; the chunk comes back through `output`.
        func encode(_ image: CGImage, frame: Int64, fps: Int, keyFrame: Bool) {
            let (width, height, output) = (self.width, self.height, self.output)
            queue.async { [self] in
                guard valid, let session, let pool = VTCompressionSessionGetPixelBufferPool(session) else { return }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { return }
                CVPixelBufferLockBaseAddress(buffer, [])
                let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                context?.interpolationQuality = .medium
                context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                let timestamp = frame * 1_000_000 / Int64(fps)
                let properties = keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
                VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                                                presentationTimeStamp: CMTime(value: timestamp, timescale: 1_000_000),
                                                duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { status, _, sample in
                    guard status == noErr, let sample, let block = sample.dataBuffer else { return }
                    var length = 0
                    var pointer: UnsafeMutablePointer<CChar>?
                    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                                      dataPointerOut: &pointer) == noErr, let pointer else { return }
                    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                    let isKey = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
                    var description: Data?
                    var codec = "avc1.640028"
                    if let format = sample.formatDescription,
                       let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                       let avcC = atoms["avcC"] as? Data, avcC.count > 3 {
                        codec = String(format: "avc1.%02x%02x%02x", avcC[avcC.startIndex + 1], avcC[avcC.startIndex + 2], avcC[avcC.startIndex + 3])
                        if isKey { description = avcC }
                    }
                    output(Chunk(data: Data(bytes: pointer, count: length), key: isKey, timestamp: timestamp,
                                 description: description, codec: codec, width: width, height: height))
                }
            }
        }
    }
}
