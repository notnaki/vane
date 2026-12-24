import AppKit
import CoreText
import WebKit
import vane

/// The two APIs drawing and design sites look for that system WebKit lacks: `EyeDropper`, a
/// color from anywhere on screen, and `queryLocalFonts`, the fonts installed on this Mac.
///
/// The page script is the page's own and is trusted with nothing: only a main-frame document in
/// a secure context is answered, clicks are the ones Vane saw, and the permission is read here on
/// every call. A page hears of a color only once the person has picked it.
@MainActor enum DesignTools {
    static let messageName = "vaneDesignTools"

    /// Definitions only: nothing runs, listens or posts until the page uses one of them.
    static let script = """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(messageName);
      if (!isSecureContext || !/^https?:$/.test(location.protocol) || !handler) return;
      \(DeviceAccess.pagePrelude(unavailable: "'OperationError', 'Not available to this page.'"))

      if (!('EyeDropper' in window)) {
        let picks = 0;
        class EyeDropper {
          async open(options = {}) {
            const signal = options ? options.signal : undefined;
            if (signal !== undefined && Object.prototype.toString.call(signal) !== '[object AbortSignal]') {
              throw new TypeError("Failed to execute 'open' on 'EyeDropper': member signal is not of type AbortSignal.");
            }
            if (signal && signal.aborted) throw signal.reason;
            const id = ++picks;
            const picked = call('pick', { id }).then(sRGBHex => ({ sRGBHex }));
            if (!signal) return picked;
            let abort;
            const aborted = new Promise((_, reject) => {
              abort = () => { call('cancel', { id }).catch(() => {}); reject(signal.reason); };
              signal.addEventListener('abort', abort);
            });
            try { return await Promise.race([picked, aborted]); } finally { signal.removeEventListener('abort', abort); }
          }
        }
        expose([[EyeDropper, 'EyeDropper']]);
      }

      if ('queryLocalFonts' in window) return;
      // One at a time: a second click waits for the first one's answer, and a page that asks for
      // every font file at once gets them in turn.
      const queue = () => {
        let last = Promise.resolve();
        return work => {
          const result = last.then(work);
          last = result.then(() => {}, () => {});
          return result;
        };
      };
      const queries = queue(), reads = queue();
      const faces = new WeakMap();
      const face = font => {
        const names = faces.get(font);
        if (!names) throw new TypeError('Illegal invocation');
        return names;
      };
      class FontData {
        constructor() { throw new TypeError('Illegal constructor'); }
        get postscriptName() { return face(this)[0]; }
        get fullName() { return face(this)[1]; }
        get family() { return face(this)[2]; }
        get style() { return face(this)[3]; }
        async blob() {
          const [name] = face(this);
          return reads(async () => {
            const parts = [];
            for (let at = 0, size = 1; at < size;) {
              const part = await call('blob', { name, at });
              const bytes = fromBase64.call(Uint8Array, part.data);
              parts.push(bytes);
              at += bytes.length;
              size = part.size;
            }
            return new Blob(parts, { type: 'application/octet-stream' });
          });
        }
      }
      expose([[FontData, 'FontData']]);

      // `navigator.permissions` for "local-fonts", a name WebKit doesn't know. It follows this page's
      // own question; an answer changed in Site Controls shows when the page asks again.
      const permissions = navigator.permissions, native = permissions && permissions.query;
      let state = 'prompt', status = null;
      const settle = value => {
        if (value === state) return;
        state = value;
        if (status) status.dispatchEvent(new Event('change'));
      };
      if (typeof native === 'function' && typeof PermissionStatus === 'function') {
        class LocalFontsStatus extends EventTarget {
          get name() { return 'local-fonts'; }
          get state() { return state; }
        }
        handlerAttribute(LocalFontsStatus, 'change');
        Object.setPrototypeOf(LocalFontsStatus.prototype, PermissionStatus.prototype);
        Object.defineProperty(permissions, 'query', { configurable: true, writable: true, value: async function query(descriptor) {
          if (!descriptor || descriptor.name !== 'local-fonts') return native.apply(this, arguments);
          settle(await call('state'));
          return status = status || new LocalFontsStatus();
        } });
      }

      Object.defineProperty(window, 'queryLocalFonts', { configurable: true, enumerable: true, writable: true,
        value: async function queryLocalFonts(options = {}) {
          let names = options ? options.postscriptNames : undefined;
          if (names !== undefined) {
            if (!names || typeof names !== 'object' || typeof names[Symbol.iterator] !== 'function') {
              throw new TypeError("Failed to execute 'queryLocalFonts' on 'Window': postscriptNames is not a sequence.");
            }
            names = Array.from(names, String);
          }
          return queries(async () => {
            const reply = await call('fonts', { names });
            settle(reply.state);
            return reply.fonts.map(names => {
              const font = Object.create(FontData.prototype);
              faces.set(font, names);
              return font;
            });
          });
        } });
    })();
    """

    /// Main frame only, like the device APIs: `WKFrameInfo` cannot say whether a parent's
    /// Permissions Policy let a child frame have local fonts.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        web.configuration.userContentController.addScriptMessageHandler(Bridge(tab), contentWorld: .page, name: messageName)
    }

    static func detach(from web: WKWebView) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: messageName, contentWorld: .page)
    }

    /// What the page's promise is rejected with.
    private struct Refusal: Error { let name: String, message: String }

    /// The reply-handler form, not `async`, so messages are handled in the order the page sent them.
    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        private weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            MainActor.assumeIsolated {
                _ = Task { @MainActor [tab] in
                    do throws(Refusal) { replyHandler(["value": try await DesignTools.handle(message, tab: tab) ?? NSNull()], nil) }
                    catch { replyHandler(["error": [error.name, error.message]], nil) }
                }
            }
        }
    }

    private static func handle(_ message: WKScriptMessage, tab: Tab?) async throws(Refusal) -> Any? {
        guard let tab, !tab.tornDown, let web = tab.existingWeb, message.webView === web,
              let scope = DeviceAccess.scope(of: message, tab: tab),
              let body = message.body as? [String: Any], let op = body["op"] as? String
        else { throw Refusal(name: "OperationError", message: "Not available to this page.") }
        var allowed: Bool? { SitePermissions.effective(scope: scope, type: .localFonts, tabID: tab.id) }
        var state: String { allowed.map { $0 ? "granted" : "denied" } ?? "prompt" }

        switch op {
        case "pick":
            return try await color(id: body["id"] as? Int ?? 0, tab: tab, web: web)
        case "cancel":
            if let pick, pick.tabID == tab.id, pick.id == body["id"] as? Int { finish(pick, nil) }
            return nil
        case "state":
            return state
        case "fonts":
            // As in Chrome, only the question needs a click, and a no is an empty list.
            if allowed == nil {
                guard takeClick(tab) else { throw Refusal(name: "SecurityError", message: "User activation is required.") }
                _ = await withCheckedContinuation { continuation in
                    SitePermissions.handle(origin: message.frameInfo.securityOrigin, frame: message.frameInfo, type: .localFonts,
                                           tab: tab, web: web) { continuation.resume(returning: $0) }
                }
            }
            guard allowed == true else { return ["state": state, "fonts": [[String]]()] }
            let names = (body["names"] as? [String]).map { Set($0) }
            let query = "\(tab.id) \(tab.permissionGeneration) fonts"
            guard readers.insert(query).inserted else { throw Refusal(name: "OperationError", message: "Already listing.") }
            defer { readers.remove(query) }
            let fonts = await Task.detached(priority: .userInitiated) { installedFonts(named: names) }.value
            return ["state": state, "fonts": fonts]
        case "blob":
            let name = body["name"] as? String ?? ""
            guard allowed == true, let at = body["at"] as? Int, let part = await part(of: name, at: at, tab: tab)
            else { throw Refusal(name: "TypeError", message: "The font \(name) could not be accessed.") }
            return ["data": part.data, "size": part.size]
        default:
            throw Refusal(name: "TypeError", message: "Unknown operation.")
        }
    }

    /// The person's own click or key in this page, spent: as in Chrome, one opens one
    /// eyedropper or one question.
    private static func takeClick(_ tab: Tab) -> Bool {
        defer { tab.userInputAt = nil }
        return tab.hasRecentUserInput
    }

    /// A new document, a navigation that has only started, or none: what the page had open ends.
    static func endDocument(tabID: UUID) {
        if let pick, pick.tabID == tabID { finish(pick, nil) }
        if reading?.tabID == tabID { reading = nil }
    }

    // MARK: - EyeDropper

    /// One `open()` that waits for the person.
    @MainActor private final class Pick {
        let tabID: UUID, id: Int
        let since = ContinuousClock.now
        var continuation: CheckedContinuation<NSColor?, Never>?
        lazy var sampler = NSColorSampler()
        init(tabID: UUID, id: Int) { self.tabID = tabID; self.id = id }
    }
    /// One for the whole app: macOS joins a second sampler to the one on screen, and two pages
    /// would hear the same click.
    private static var pick: Pick?
    /// A click sooner than this was on its way before the magnifier came up, and chose nothing.
    static var armDelay = SitePermissionPrompt.armDelay

    #if DEBUG
    /// Fixtures pick the color themselves: nothing is shown.
    static var samplerForTesting: ((@escaping @MainActor (NSColor?) -> Void) -> Void)?
    #endif

    private static func color(id: Int, tab: Tab, web: WKWebView) async throws(Refusal) -> String {
        guard pick?.tabID != tab.id else { throw Refusal(name: "InvalidStateError", message: "EyeDropper is already open.") }
        guard takeClick(tab) else { throw Refusal(name: "NotAllowedError", message: "EyeDropper::open() requires user gesture.") }
        guard pick == nil, canShow(tab, web) else { throw Refusal(name: "OperationError", message: "EyeDropper is not available.") }
        let mine = Pick(tabID: tab.id, id: id)
        pick = mine
        let color = await withCheckedContinuation { continuation in
            mine.continuation = continuation
            show(mine)
        }
        guard let color, !web.isOutOfSight, let hex = hex(color) else {
            throw Refusal(name: "AbortError", message: "The user canceled the selection.")
        }
        return hex
    }

    /// Only for the page in use: the one in the window in front, with a person at it.
    private static func canShow(_ tab: Tab, _ web: WKWebView) -> Bool {
        if AgentControlActivity.shared.drives(tab.id) {
            AgentControlActivity.shared.note(tab.id, "the page's EyeDropper did not open: it waits for a person to pick a color")
            return false
        }
        #if DEBUG
        if samplerForTesting != nil { return true }
        #endif
        return web.window?.isKeyWindow == true && !web.isOutOfSight
    }

    /// macOS's own magnifier. It works on every display, needs no Screen Recording permission
    /// and tells Vane nothing but the color picked.
    // ponytail: macOS has no way to take it down, so after an abort or a navigation it stays until
    // the next click or Escape, which then tells no one. Chrome has the same limit on a Mac.
    private static func show(_ mine: Pick) {
        #if DEBUG
        if let samplerForTesting { samplerForTesting { finish(mine, $0) }; return }
        #endif
        // On a later turn, still holding the sampler: letting go of it inside its own handler
        // leaves macOS 26's stuck (crbug.com/509627745).
        mine.sampler.show { color in Task { @MainActor in finish(mine, color) } }
    }

    private static func finish(_ mine: Pick, _ color: NSColor?) {
        guard pick === mine else { return }
        pick = nil
        mine.continuation?.resume(returning: ContinuousClock.now - mine.since < armDelay ? nil : color)
    }

    /// `#rrggbb` in sRGB, whatever the display's own colors; one sRGB cannot show gets the nearest it can.
    nonisolated static func hex(_ color: NSColor) -> String? {
        guard let color = color.usingColorSpace(.sRGB) else { return nil }
        return "#" + [color.redComponent, color.greenComponent, color.blueComponent]
            .map { String(format: "%02x", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
    }

    // MARK: - Local fonts

    /// PostScript name, full name, family and style of each installed font, by PostScript name.
    /// CoreText knows these without opening the files.
    nonisolated static func installedFonts(named names: Set<String>?) -> [[String]] {
        let all = CTFontCollectionCreateFromAvailableFonts([kCTFontCollectionRemoveDuplicatesOption: true] as CFDictionary)
        var seen: Set<String> = []
        return (CTFontCollectionCreateMatchingFontDescriptors(all) as? [CTFontDescriptor] ?? []).compactMap { font -> [String]? in
            guard let name = CTFontDescriptorCopyAttribute(font, kCTFontNameAttribute) as? String, names?.contains(name) != false,
                  let full = CTFontDescriptorCopyLocalizedAttribute(font, kCTFontDisplayNameAttribute, nil) as? String,
                  let family = CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String,
                  let style = CTFontDescriptorCopyAttribute(font, kCTFontStyleNameAttribute) as? String,
                  isInstalled(font), seen.insert(name).inserted else { return nil }
            return [name, full, family, style]
        }.sorted { $0[0] < $1[0] }
    }

    /// Not one only Vane has: the Easel's own fonts are registered for this process.
    nonisolated private static func isInstalled(_ font: CTFontDescriptor) -> Bool {
        let path = (CTFontDescriptorCopyAttribute(font, kCTFontURLAttribute) as? URL)?.path ?? ""
        // Most fonts are in these two; asking for the scope is far slower.
        if path.hasPrefix("/System/") || path.hasPrefix("/Library/") { return true }
        return (CTFontDescriptorCopyAttribute(font, kCTFontRegistrationScopeAttribute) as? NSNumber)?.uint32Value
            != CTFontManagerScope.process.rawValue
    }

    /// The font a page is part-way through reading, so one that takes several messages is put
    /// together once. Gone after its last part, or with the page.
    private static var reading: (tabID: UUID, name: String, file: Data)?
    /// Documents with a read or a listing under way. The page script waits for each, so a second
    /// is forged, and a font can be 200 MB.
    private static var readers: Set<String> = []

    private static func part(of name: String, at: Int, tab: Tab) async -> (data: String, size: Int)? {
        let held = reading?.name == name ? reading?.file : nil, generation = tab.permissionGeneration
        let reader = "\(tab.id) \(generation)"
        guard readers.insert(reader).inserted else { return nil }
        defer { readers.remove(reader) }
        let part = await Task.detached(priority: .userInitiated) { () -> (data: String, file: Data)? in
            guard let file = held ?? fontFile(name), (0..<file.count).contains(at) else { return nil }
            return (file[at..<min(at + FileSystemAccess.chunk, file.count)].base64EncodedString(), file)
        }.value
        guard let part else { return nil }
        if at + FileSystemAccess.chunk < part.file.count {
            if tab.permissionGeneration == generation { reading = (tab.id, name, part.file) }
        } else if reading?.name == name { reading = nil }
        return (part.data, part.file.count)
    }

    /// One face as a font file of its own, put together from its tables as Chrome does on a Mac.
    /// For a face in a `.ttc` that is a file with only that face. Nil when CoreText can't read it.
    nonisolated static func fontFile(_ name: String) -> Data? {
        let wanted = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: name] as CFDictionary)
        guard let found = CTFontDescriptorCreateMatchingFontDescriptor(wanted, [kCTFontNameAttribute] as NSSet as CFSet),
              CTFontDescriptorCopyAttribute(found, kCTFontNameAttribute) as? String == name, isInstalled(found) else { return nil }
        let font = CTFontCreateWithFontDescriptor(found, 0, nil)
        // For a file the sandbox keeps Vane from, CoreText hands over another font's tables under this name.
        guard let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL, (try? FileHandle(forReadingFrom: url)) != nil,
              let tags = CTFontCopyAvailableTables(font, []) else { return nil }
        // The array holds the tags themselves, not objects.
        let tables = (0..<CFArrayGetCount(tags))
            .map { CTFontTableTag(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(tags, $0))) }.sorted()
            .compactMap { tag in (CTFontCopyTable(font, tag, []) as Data?).map { (tag: tag, data: $0) } }
        let size = tables.reduce(12 + 16 * tables.count) { $0 + padded($1.data.count) }
        guard !tables.isEmpty, tables.count == CFArrayGetCount(tags), size <= UInt32.max else { return nil }

        var file = Data(capacity: size), sum: UInt32 = 0, head: Int?
        func word(_ value: Int) { withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).bigEndian) { file.append(contentsOf: $0) } }
        let power = Int.bitWidth - 1 - tables.count.leadingZeroBitCount, range = 16 << power
        // 'OTTO' for PostScript outlines ('CFF ' or 'CFF2').
        word(tables.contains { $0.tag == 0x4346_4620 || $0.tag == 0x4346_4632 } ? 0x4F54_544F : 0x0001_0000)
        word(tables.count << 16 | range)
        word(power << 16 | (16 * tables.count - range))
        var offset = 12 + 16 * tables.count
        for (tag, data) in tables {
            var data = data
            // 'head' holds a checksum of the whole file, counted as zero until it is known.
            if tag == 0x6865_6164, data.count >= 12 { head = offset + 8; data.replaceSubrange(8..<12, with: Data(count: 4)) }
            let checksum = checksum(data)
            sum &+= checksum
            word(Int(tag)); word(Int(checksum)); word(offset); word(data.count)
            offset += padded(data.count)
        }
        sum &+= checksum(file)
        for (_, data) in tables {
            file.append(data)
            file.append(Data(count: padded(data.count) - data.count))
        }
        if let head { file.replaceSubrange(head..<head + 4, with: withUnsafeBytes(of: (0xB1B0_AFBA &- sum).bigEndian) { Data($0) }) }
        return file
    }

    nonisolated private static func padded(_ count: Int) -> Int { (count + 3) & ~3 }

    /// The sum of big-endian words, the last one filled up with zeros.
    nonisolated static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            let whole = bytes.count & ~3
            var sum: UInt32 = 0
            for at in stride(from: 0, to: whole, by: 4) { sum &+= bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self).bigEndian }
            for at in whole..<bytes.count { sum &+= UInt32(bytes[at]) << (24 - 8 * (at - whole)) }
            return sum
        }
    }
}
