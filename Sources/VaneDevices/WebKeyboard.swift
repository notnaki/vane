import AppKit
import Carbon.HIToolbox
import WebKit
import vane

/// `navigator.keyboard` for system WebKit, which has none: `getLayoutMap()`, what each key
/// types on this Mac's layout, and `lock()`/`unlock()`, which give a page in full screen the
/// keys Vane would act on itself, for games and remote desktops.
///
/// A locked key only skips Vane's own shortcuts: WebKit gives it to the page as a real event,
/// and one the page leaves alone still reaches the menu, as in Chrome. Escape is different.
/// WebKit ends full screen on it before the page hears anything, so Vane takes it, tells the
/// page, and ends full screen itself once it has been held. The page can do nothing about
/// that part: it runs here, on the event the keyboard sent.
///
/// macOS keeps its own shortcuts (⌘⇥, Mission Control, Spotlight), which never get to an app.
@MainActor enum WebKeyboard {
    typealias Reply = @MainActor @Sendable (Any?, String?) -> Void
    static let messageName = "vaneKeyboard"

    /// Definitions only: no listener, timer or message until the page uses the API.
    static let script = """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(messageName);
      if (!isSecureContext || !handler || 'keyboard' in Navigator.prototype) return;
      \(DeviceAccess.pagePrelude(unavailable: "'InvalidStateError', 'lock() request could not be registered.'"))
      let building = false, keyboard = null, latest = 0, generation = 0;
      const maps = new WeakMap();
      const map = object => {
        const m = maps.get(object);
        if (!m) throw new TypeError('Illegal invocation');
        return m;
      };
      const make = Class => {
        building = true;
        try { return new Class(); } finally { building = false; }
      };
      class KeyboardLayoutMap {
        constructor() { if (!building) throw new TypeError('Illegal constructor'); }
        get size() { return map(this).size; }
        get(key) { return map(this).get(String(key)); }
        has(key) { return map(this).has(String(key)); }
        entries() { return map(this).entries(); }
        keys() { return map(this).keys(); }
        values() { return map(this).values(); }
        forEach(callback, thisArg) { map(this).forEach((value, key) => callback.call(thisArg, value, key, this)); }
      }
      KeyboardLayoutMap.prototype[Symbol.iterator] = KeyboardLayoutMap.prototype.entries;

      // Escape, which WebKit would end full screen on. `isTrusted` is false: only WebKit can say otherwise.
      const press = ({ type, ...init }) => {
        let target = document.activeElement || document.documentElement;
        while (target.shadowRoot && target.shadowRoot.activeElement) target = target.shadowRoot.activeElement;
        target.dispatchEvent(new KeyboardEvent(type, { key: 'Escape', code: 'Escape', keyCode: 27, which: 27, view: window,
                                                       bubbles: true, cancelable: true, composed: true, ...init }));
      };
      // One request is held by Vane until there is a key; its answer is no user gesture, and nor is Escape.
      const listen = async () => {
        const mine = ++generation;
        try {
          for (;;) {
            const keys = await call('keys');
            if (mine !== generation || !keys) return;
            for (const key of keys) press(key);
          }
        } catch {}
      };
      class Keyboard {
        constructor() { if (!building) throw new TypeError('Illegal constructor'); }
        async getLayoutMap() {
          const labels = new Map(await call('layout')), object = make(KeyboardLayoutMap);
          maps.set(object, labels);
          return object;
        }
        async lock(keyCodes = []) {
          if (keyCodes === null || typeof keyCodes !== 'object' || typeof keyCodes[Symbol.iterator] !== 'function') {
            throw new TypeError("Failed to execute 'lock' on 'Keyboard': The provided value cannot be converted to a sequence.");
          }
          const codes = Array.from(keyCodes, String), mine = ++latest;
          let failure = null;
          try { await call('lock', { codes }); } catch (e) { failure = e; }
          if (mine !== latest) throw fail('AbortError', 'This request has been superseded by a subsequent lock() method call.');
          if (failure) throw failure;
          listen();
        }
        unlock() { call('unlock').catch(() => {}); }
      }
      expose([[Keyboard, 'Keyboard'], [KeyboardLayoutMap, 'KeyboardLayoutMap']]);
      Object.defineProperty(Navigator.prototype, 'keyboard', { configurable: true, enumerable: true,
        get() { return keyboard || (keyboard = make(Keyboard)); } });
    })();
    """

    // MARK: - Keys

    /// macOS's key numbers and the web's names for the same places on the keyboard.
    static let codes: [UInt16: String] = [
        0: "KeyA", 1: "KeyS", 2: "KeyD", 3: "KeyF", 4: "KeyH", 5: "KeyG", 6: "KeyZ", 7: "KeyX", 8: "KeyC", 9: "KeyV",
        10: "IntlBackslash", 11: "KeyB", 12: "KeyQ", 13: "KeyW", 14: "KeyE", 15: "KeyR", 16: "KeyY", 17: "KeyT",
        18: "Digit1", 19: "Digit2", 20: "Digit3", 21: "Digit4", 22: "Digit6", 23: "Digit5", 24: "Equal", 25: "Digit9",
        26: "Digit7", 27: "Minus", 28: "Digit8", 29: "Digit0", 30: "BracketRight", 31: "KeyO", 32: "KeyU",
        33: "BracketLeft", 34: "KeyI", 35: "KeyP", 36: "Enter", 37: "KeyL", 38: "KeyJ", 39: "Quote", 40: "KeyK",
        41: "Semicolon", 42: "Backslash", 43: "Comma", 44: "Slash", 45: "KeyN", 46: "KeyM", 47: "Period", 48: "Tab",
        49: "Space", 50: "Backquote", 51: "Backspace", 53: "Escape", 54: "MetaRight", 55: "MetaLeft", 56: "ShiftLeft",
        57: "CapsLock", 58: "AltLeft", 59: "ControlLeft", 60: "ShiftRight", 61: "AltRight", 62: "ControlRight", 64: "F17",
        65: "NumpadDecimal", 67: "NumpadMultiply", 69: "NumpadAdd", 71: "NumLock", 72: "AudioVolumeUp",
        73: "AudioVolumeDown", 74: "AudioVolumeMute", 75: "NumpadDivide", 76: "NumpadEnter", 78: "NumpadSubtract",
        79: "F18", 80: "F19", 81: "NumpadEqual", 82: "Numpad0", 83: "Numpad1", 84: "Numpad2", 85: "Numpad3", 86: "Numpad4",
        87: "Numpad5", 88: "Numpad6", 89: "Numpad7", 90: "F20", 91: "Numpad8", 92: "Numpad9", 93: "IntlYen", 94: "IntlRo",
        95: "NumpadComma", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 102: "Lang2", 103: "F11",
        104: "Lang1", 105: "F13", 106: "F16", 107: "F14", 109: "F10", 110: "ContextMenu", 111: "F12", 113: "F15",
        114: "Insert", 115: "Home", 116: "PageUp", 117: "Delete", 118: "F4", 119: "End", 120: "F2", 121: "PageDown",
        122: "F1", 123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp",
    ]
    /// Those, and the names of keys no Mac keyboard has: locking one is not a mistake.
    private static let known = Set(codes.values).union("""
        Hyper Super FnLock Suspend Resume Turbo Sleep WakeUp Fn DisplayToggleIntExt PrintScreen ScrollLock Pause Power F21 F22 \
        F23 F24 Open Help Select Again Undo Cut Copy Paste Find KanaMode Convert NonConvert Lang3 Lang4 Lang5 Abort Props \
        NumpadParenLeft NumpadParenRight NumpadBackspace NumpadMemoryStore NumpadMemoryRecall NumpadMemoryClear \
        NumpadMemoryAdd NumpadMemorySubtract NumpadClear NumpadClearEntry BrightnessUp BrightnessDown MediaPlay MediaPause \
        MediaRecord MediaFastForward MediaRewind MediaTrackNext MediaTrackPrevious MediaStop Eject MediaPlayPause \
        MediaSelect LaunchMail LaunchApp2 LaunchApp1 LaunchControlPanel SelectTask LaunchScreenSaver LaunchAssistant \
        BrowserSearch BrowserHome BrowserBack BrowserForward BrowserStop BrowserRefresh BrowserFavorites ZoomToggle \
        MailReply MailForward MailSend KeyboardLayoutSelect ShowAllWindows
        """.split(separator: " ").map(String.init))
    /// The keys `getLayoutMap()` is about, besides letters and digits: the ones that write.
    private static let writing: Set<String> = [
        "Backquote", "Backslash", "BracketLeft", "BracketRight", "Comma", "Equal", "IntlBackslash", "IntlRo", "IntlYen",
        "Minus", "Period", "Quote", "Semicolon", "Slash",
    ]

    /// What each writing key types on its own. A layout without Latin letters answers with the
    /// Latin one macOS uses for shortcuts, as in Chrome.
    static func layout(_ source: TISInputSource? = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()) -> [[String]] {
        guard let source, let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [] }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let table = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return [] }
            return codes.sorted { $0.value < $1.value }.compactMap { key, code -> [String]? in
                guard writing.contains(code) || code.hasPrefix("Key") || code.hasPrefix("Digit") else { return nil }
                var dead: UInt32 = 0, length = 0, text = [UniChar](repeating: 0, count: 4)
                guard UCKeyTranslate(table, key, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), 0,
                                     &dead, text.count, &length, &text) == noErr, length > 0 else { return nil }
                return [code, String(decoding: text.prefix(length), as: UTF16.self)]
            }
        }
    }

    // MARK: - One tab's lock

    /// Asked for at any time; it does something only while the page is in full screen.
    @MainActor private final class Lock {
        weak var tab: Tab?
        weak var web: WKWebView?
        /// Nil is every key.
        let codes: Set<String>?
        /// The held `keys` request, and what it has not been told yet.
        var held: Reply?
        var keys: [[String: Any]] = []
        init(tab: Tab, web: WKWebView, codes: Set<String>?) { self.tab = tab; self.web = web; self.codes = codes }

        func has(_ code: String) -> Bool { codes?.contains(code) ?? true }

        func send(_ type: String, _ event: NSEvent) {
            // A page that stopped listening does not get a backlog.
            guard keys.count < 100 else { return }
            let flags = event.modifierFlags
            keys.append(["type": type, "repeat": event.isARepeat, "shiftKey": flags.contains(.shift), "ctrlKey": flags.contains(.control),
                         "altKey": flags.contains(.option), "metaKey": flags.contains(.command)])
            flush()
        }

        func flush() {
            guard let held, !keys.isEmpty else { return }
            let news = keys
            self.held = nil; keys = []
            held(["value": news], nil)
        }

        /// Never over another app: a page can lock again at any time.
        func showNotice() { if let tab, let web, web.window?.isKeyWindow == true { FullscreenNotice.show(pageURL: tab.currentURL, over: web) } }
        func end() { held?(NSNull(), nil); held = nil }
    }
    private static var locks: [UUID: Lock] = [:]

    /// Replaced by the tests, which never go full screen.
    static var isFullScreen: (WKWebView) -> Bool = { $0.fullscreenState == .inFullscreen }

    /// WebKit's own way out. A page that no longer answers leaves its window up, and WebKit gives up
    /// on it a second later; closing what it presents before that does not need the page.
    static var leave: (WKWebView) -> Void = { web in
        web.window?.cancelOperation(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak web] in
            guard let web, isFullScreen(web) else { return }
            web.closeAllMediaPresentations {}
            // Until the page answers WebKit still says it is in full screen, and it would keep the keys.
            for (tabID, lock) in locks where lock.web === web { endDocument(tabID: tabID) }
        }
    }
    static var holdTime = 1.5    // Chrome's

    static func holdsEscape(_ web: WKWebView) -> Bool { locks.values.contains { $0.web === web && $0.has("Escape") } }

    /// Escape while it is down: how full screen ends however the page feels about it.
    private static var escape: (timer: DispatchWorkItem, monitor: Any?, left: Bool)?
    private static var taps: [TimeInterval] = []

    /// What the app's key monitor does with a key: nothing special (nil), hand it straight to
    /// the page, or drop it because it was dealt with here.
    static func key(_ event: NSEvent) -> NSEvent?? {
        let isEscape = codes[event.keyCode] == "Escape"
        // Still down after it ended full screen: not a new Escape for whatever is there now.
        if isEscape, event.isARepeat, escape?.left == true { return .some(nil) }
        guard let lock = locks.values.first(where: { lock in
                  lock.web.map { isFullScreen($0) && $0.window === event.window } == true
              }), let code = codes[event.keyCode], lock.has(code), !isReserved(event) else { return nil }
        guard isEscape else { return .some(event) }
        lock.send("keydown", event)
        if !event.isARepeat { startHold(event, lock) }
        return .some(nil)
    }

    /// Quit, Hide and full screen stay the user's, as in Chrome.
    private static func isReserved(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        // `chordCharacters` too: a layout without Latin letters types neither.
        let typed = [event.characters, event.charactersIgnoringModifiers, event.chordCharacters].map { $0?.lowercased() }
        return typed.contains("q") || typed.contains("h") || event.modifierFlags.contains(.control) && typed.contains("f")
    }

    private static func startHold(_ event: NSEvent, _ lock: Lock) {
        endHold()
        // Someone pressing Escape over and over is looking for the way out.
        taps = taps.filter { event.timestamp - $0 < 1 } + [event.timestamp]
        if taps.count == 3 { taps = []; lock.showNotice() }
        // macOS sends no key up while ⌘ is down, so this would count as held.
        guard !event.modifierFlags.contains(.command) else { return }
        let timer = DispatchWorkItem { [weak web = lock.web] in
            escape?.left = true
            if let web, isFullScreen(web) { leave(web) }
        }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { up in
            guard codes[up.keyCode] == "Escape" else { return up }
            lock.send("keyup", up)
            endHold()
            return nil
        }
        escape = (timer, monitor, false)
        DispatchQueue.main.asyncAfter(deadline: .now() + holdTime, execute: timer)
    }

    static func endHold() {
        escape?.timer.cancel()
        if let monitor = escape?.monitor { NSEvent.removeMonitor(monitor) }
        escape = nil
    }

    // MARK: - The app's side

    /// Main frame only: Chrome gives frames no `lock()` either, and the layout only where delegated.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        web.configuration.userContentController.addScriptMessageHandler(Bridge(tab), contentWorld: .page, name: messageName)
    }

    static func detach(from web: WKWebView) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: messageName, contentWorld: .page)
        for (tabID, lock) in locks where lock.web === web || lock.web == nil { endDocument(tabID: tabID) }
    }

    static func endDocument(tabID: UUID) { locks.removeValue(forKey: tabID)?.end() }

    // MARK: - The bridge

    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        private weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping Reply) {
            MainActor.assumeIsolated { WebKeyboard.handle(message, tab: tab, reply: replyHandler) }
        }
    }

    private static func handle(_ message: WKScriptMessage, tab: Tab?, reply: @escaping Reply) {
        guard let tab, let web = tab.existingWeb, web === message.webView, DeviceAccess.scope(of: message, tab: tab) != nil,
              let body = message.body as? [String: Any]
        else { return reply(["error": ["InvalidStateError", "lock() request could not be registered."]], nil) }
        switch body["op"] as? String {
        case "layout":
            reply(["value": layout()], nil)
        case "lock":
            let hadEscape = holdsEscape(web)
            // A request that fails ends the one before it too, as in Chrome.
            endDocument(tabID: tab.id)
            guard let codes = body["codes"] as? [String], codes.allSatisfy({ known.contains($0) }) else {
                return reply(["error": ["InvalidAccessError", "No valid key codes passed into lock()."]], nil)
            }
            let lock = Lock(tab: tab, web: web, codes: codes.isEmpty ? nil : Set(codes))
            locks[tab.id] = lock
            // Pages often lock once they are already in full screen, where the notice said "Press Esc".
            if isFullScreen(web), lock.has("Escape"), !hadEscape { lock.showNotice() }
            reply(["value": NSNull()], nil)
        case "keys":
            guard let lock = locks[tab.id] else { return reply(NSNull(), nil) }
            lock.held?(NSNull(), nil)
            lock.held = reply
            lock.flush()
        default:    // unlock
            endDocument(tabID: tab.id)
            reply(NSNull(), nil)
        }
    }
}
