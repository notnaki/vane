import AppKit
import AVFoundation
import WebKit
import vane

/// `vane browse cookies|storage|network|record`: the tab's site's data, its requests, and a
/// video of it. Each touches only the tab's own site, and nothing a page's script couldn't
/// see itself: an HttpOnly cookie's value stays hidden.
extension PageDriver {
    static let extras: [Method] = [
        Method(name: "browse.cookies", summary: "[name]: the tab's site's cookies", .reads) { r in
            let (web, _) = try page(r)
            return try await siteCookies(web, named: try optional(r, "name")).map { c in
                var row: [String: Any] = ["name": c.name, "value": c.isHTTPOnly ? "" : c.value, "domain": c.domain,
                                          "path": c.path, "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
                if let expires = c.expiresDate { row["expires"] = ISO8601DateFormatter().string(from: expires) }
                return row
            }
        },
        Method(name: "browse.cookies.set", summary: "name, value: a cookie for the tab's site", .acts) { r in
            let (web, _) = try page(r)
            guard let url = web.url, let host = url.host(), ["http", "https"].contains(url.scheme ?? "") else {
                throw ControlError.refused("the tab isn't showing a website")
            }
            let name = try r.require("name")
            // Page script can't replace an HttpOnly cookie, so an agent can't either.
            guard try await siteCookies(web, named: name).allSatisfy({ !$0.isHTTPOnly }) else {
                throw ControlError.refused("\(name) is an HttpOnly cookie; it can't be set from here")
            }
            // Still the same site: the tab may have moved on during the wait.
            guard web.url?.host() == host else { throw ControlError.refused("the tab left \(host) while the cookie was being set") }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: r.string("value") ?? "",
                                                            .domain: host, .path: "/"]
            if url.scheme == "https" { properties[.secure] = "TRUE" }
            guard let cookie = HTTPCookie(properties: properties) else { throw ControlError.bad("not a valid cookie") }
            await web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            return nil
        },
        Method(name: "browse.cookies.clear", summary: "[name]: the tab's site's cookies", .acts) { r in
            let (web, _) = try page(r)
            let store = web.configuration.websiteDataStore.httpCookieStore
            // HttpOnly ones stay, as they would for page script: an agent can't sign you out of the site this way.
            let host = web.url?.host()
            let found = try await siteCookies(web, named: try optional(r, "name"))
            guard web.url?.host() == host else { throw ControlError.refused("the tab left \(host ?? "its site") during the clear") }
            let gone = found.filter { !$0.isHTTPOnly }
            for cookie in gone { await store.deleteCookie(cookie) }
            return "cleared \(gone.count)" + (found.count > gone.count ? " (\(found.count - gone.count) HttpOnly kept)" : "")
        },
        Method(name: "browse.storage", summary: "kind local|session, [key]", .reads) { r in
            try await storage(r, "return key ? s.getItem(key) : Object.fromEntries([...Array(s.length).keys()].map(i => [s.key(i), s.getItem(s.key(i))]))")
        },
        Method(name: "browse.storage.set", summary: "kind, key, value", .acts) { r in
            _ = try r.require("key")
            return try await storage(r, "s.setItem(key, value); return null")
        },
        Method(name: "browse.storage.clear", summary: "kind, [key]", .acts) { r in
            try await storage(r, "if (key) s.removeItem(key); else s.clear(); return null")
        },
        Method(name: "browse.network", summary: "[filter GLOB]: requests since `network.start`, else since the page loaded", .reads) { r in
            let (web, tab) = try page(r)
            let rows = try await js(web, """
                return [...performance.getEntriesByType('navigation'), ...performance.getEntriesByType('resource')]
                  .filter(e => performance.timeOrigin + e.startTime >= since)
                  .map(e => ({url: e.name, type: e.initiatorType || e.entryType,
                              ms: Math.round(e.duration), bytes: e.transferSize || 0}));
                """, ["since": networkSince[tab.id] ?? 0]) as? [[String: Any]] ?? []
            try onWeb(web)   // the tab may have moved on while it was read
            guard let glob = r.string("filter") else { return rows }
            return rows.filter { fnmatch(glob, $0["url"] as? String ?? "", 0) == 0 }
        },
        Method(name: "browse.network.start", summary: "`network` lists only requests from now on", .reads) { r in
            let (web, tab) = try page(r)
            // The page keeps 250 entries by default; a busy page fills that in seconds.
            networkSince[tab.id] = try await js(web, "performance.setResourceTimingBufferSize(5000); return performance.timeOrigin + performance.now()") as? Double
            try onWeb(web)
            return nil
        },
        Method(name: "browse.network.stop", summary: "`network` lists everything since the page loaded again", .reads) { r in
            networkSince[try target(r).0.id] = nil
            return nil
        },
        Method(name: "browse.record.start", summary: "[fps]: a video of the tab until `record.stop` (at most 10 minutes)", .reads) { r in
            let (web, tab) = try page(r)
            guard ControlRecorder.running[tab.id] == nil else { throw ControlError.refused("this tab is already being recorded") }
            ControlRecorder.running[tab.id] = try ControlRecorder(web: web, tab: tab, fps: r.number("fps", in: 1...15) ?? 10)
            return nil
        },
        Method(name: "browse.record.stop", summary: "writes the .mov into the file the client passes open", .reads) { r in
            let (tab, _) = try target(r)
            // The sandboxed app never opens an agent's path: the client opens the file and passes it.
            var info = stat()
            guard let out = r.descriptors.first, fstat(out, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ControlError.bad("pass the output file open: `vane browse record stop -o FILE`")
            }
            guard let recorder = ControlRecorder.running[tab.id] else {
                throw ControlError.refused("this tab isn't being recorded; `vane browse record start` first")
            }
            // Kept until the copy is through: a full disk or a dropped client doesn't lose the video.
            let result: [String: Any]
            do { result = try await recorder.finish(into: out) } catch {
                // A video that was never written can't be asked for again.
                if !recorder.written, ControlRecorder.running[tab.id] === recorder { ControlRecorder.running[tab.id] = nil; recorder.discard() }
                throw error
            }
            if ControlRecorder.running[tab.id] === recorder { ControlRecorder.running[tab.id] = nil }
            recorder.discard()
            return result
        },
    ]

    /// When `network.start` was called per tab, in ms since the epoch, as the page counts them.
    private static var networkSince: [UUID: Double] = [:]
    static func forgetNetwork(tab: UUID) { networkSince[tab] = nil }

    /// The cookies the tab's site would be sent: its host's and its parent domains'.
    private static func siteCookies(_ web: WKWebView, named name: String?) async throws -> [HTTPCookie] {
        try onWeb(web)
        guard let host = web.url?.host()?.lowercased() else { throw ControlError.refused("the tab isn't showing a website") }
        let all = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
        // Answered only while the tab still shows a web page.
        try onWeb(web)
        return all.filter { cookie in
            // A parent domain's cookie only if it was set for subdomains too (a leading dot), as the page gets it.
            let domain = cookie.domain.lowercased()
            let sent = host == domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                || (domain.hasPrefix(".") && host.hasSuffix(domain))
            return sent && (name == nil || cookie.name == name)
        }
    }

    private static func storage(_ r: ControlRequest, _ body: String) async throws -> Any? {
        let (web, _) = try page(r)
        let kind = r.string("kind") ?? "local"
        guard kind == "local" || kind == "session" else { throw ControlError.bad("storage is local or session") }
        let value = try await js(web, "const s = kind === 'session' ? sessionStorage : localStorage;\n" + body,
                                 ["kind": kind, "key": try optional(r, "key") ?? NSNull(), "value": r.string("value") ?? ""])
        try onWeb(web)   // the tab may have moved on while it was read
        return value
    }

    /// Absent means all; present must name something. An empty or non-text value is refused,
    /// so `clear "$KEY"` with KEY unset can't wipe the whole site.
    private static func optional(_ r: ControlRequest, _ key: String) throws -> String? {
        guard let value = r.params[key] else { return nil }
        guard let text = value as? String, !text.isEmpty else { throw ControlError.bad("\(key) must be non-empty text, or left out for all") }
        return text
    }
}

/// `vane browse record`: the tab's web view, snapshotted `fps` times a second into an H.264
/// .mov in Vane's tmp, handed back whole by `finish`. The control pill stays up while it runs,
/// and Stop or closing the tab ends it.
@MainActor final class ControlRecorder {
    static var running: [UUID: ControlRecorder] = [:]
    static let longest: TimeInterval = 600

    private let url: URL
    private let writer: AVAssetWriter
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var loop: Task<Void, Never>?
    private var frames = 0

    init(web: WKWebView, tab: Tab, fps: Double) throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("VaneControl-\(getpid())-\(UUID().uuidString).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let tabID = tab.id
        loop = Task { [weak self, weak web] in
            let start = Date.now
            var touched = Date.distantPast
            while !Task.isCancelled, let web, Date.now.timeIntervalSince(start) < Self.longest {
                let configuration = WKSnapshotConfiguration()
                configuration.afterScreenUpdates = false
                // Given up at Stop, and while a page dialog is up, when WebKit never answers: `finish` waits for this loop.
                let image = try? await PageDriver.rendered(timeout: 5) { try await web.takeSnapshot(configuration: configuration) }
                // Nothing after Stop may run, least of all the pill.
                guard !Task.isCancelled else { break }
                let mine = ControlMethods.everyTab().filter { $0.tab.id == tabID }
                // A frame of a page that isn't on the web (it went to file: or an extension page), or of a tab
                // `vane` can't reach any more, is left out.
                if !mine.isEmpty, let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil), (try? PageDriver.onWeb(web)) != nil {
                    self?.append(cg, at: Date.now.timeIntervalSince(start))
                }
                // The person sees the agent is watching for as long as it is.
                if Date.now.timeIntervalSince(touched) > 1, let found = mine.first {
                    // In a window a person can see, as for any request: the tab's own may be parked or minimised.
                    let showing = mine.first { $0.store.window?.isVisible == true && !$0.store.isParked } ?? found
                    ControlServer.showPill(.reads, tab: (showing.tab, showing.store))
                    AgentControlActivity.shared.mark(found.tab, acting: false)
                    touched = .now
                }
                try? await Task.sleep(for: .seconds(1 / fps))
            }
        }
    }

    private func append(_ image: CGImage, at seconds: TimeInterval) {
        if input == nil {
            // H.264 wants even sides; very large pages are scaled down to 1920 wide.
            let scale = min(1, 1920 / Double(image.width))
            let width = Int(Double(image.width) * scale) & ~1, height = Int(Double(image.height) * scale) & ~1
            guard width >= 2, height >= 2 else { return }
            // About 15 MB a minute, so even the longest recording stays a file an agent can handle.
            // ponytail: frames are drawn on the main actor; move to a queue if 15 fps costs dropped frames.
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000]])
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
            guard writer.canAdd(input) else { return }
            writer.add(input)
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: .zero)
            self.input = input
            self.adaptor = adaptor
        }
        guard let input, let adaptor, input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        // A resized window's frames are stretched to the first frame's size.
        CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?
            .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if adaptor.append(buffer, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600)) { frames += 1 }
    }

    /// Ends the video and copies it into `fd`, the file the client opened.
    func finish(into fd: Int32) async throws -> [String: Any] {
        loop?.cancel()
        await loop?.value
        if writer.status == .writing {
            guard frames > 0, let input else { throw ControlError("failed", "no frames were recorded") }
            input.markAsFinished()
            await writer.finishWriting()
        }
        guard writer.status == .completed else {
            throw ControlError("failed", writer.error?.localizedDescription ?? "no frames were recorded")
        }
        // Stop during the wait: the video goes to no one.
        try Task.checkCancellation()
        let source = url
        let bytes = try await Task.detached {
            let input = try FileHandle(forReadingFrom: source), output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            defer { try? input.close() }
            var total = 0
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
                total += chunk.count
            }
            return total
        }.value
        return ["frames": frames, "bytes": bytes]
    }

    /// Videos a Vane that quit mid-recording left in tmp.
    static func removeLeftovers() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] where entry.hasSuffix(".mov") {
            let parts = entry.split(separator: "-")
            guard parts.count > 2, parts[0] == "VaneControl", let pid = Int32(parts[1]), pid != getpid(),
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(entry))
        }
    }

    func discard() { try? FileManager.default.removeItem(at: url) }
    /// The video is complete on disk, so a failed copy can be tried again.
    var written: Bool { writer.status == .completed }

    /// Stop, or the tab closing: the video is dropped.
    func cancel() {
        loop?.cancel()
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    static func cancel(tab: UUID? = nil) {
        for (id, recorder) in running where tab == nil || id == tab {
            recorder.cancel()
            running[id] = nil
        }
    }
}
