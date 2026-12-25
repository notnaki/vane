import AppKit
import WebKit
import vane

/// The Window Management API for system WebKit, which has none: `screen.isExtended`,
/// `getScreenDetails()` with its change events, and `requestFullscreen({ screen })`, so a
/// slide show can go to the projector while its notes stay on the laptop. Placing a pop-up
/// is `Tab.popupSpot` in Popups.swift.
///
/// Any page on HTTPS or localhost learns whether there is a second display, as in Chrome.
/// Everything else is behind the "windowManagement" site permission and checked here on
/// every message: the page script is the page's own and is trusted with nothing.
@MainActor enum WindowManagement {
    typealias Reply = @MainActor @Sendable (Any?, String?) -> Void
    static let messageName = "vaneScreens"

    /// Definitions only: no listener, timer or message until the page asks for the displays.
    static func script(extended: Bool) -> String { """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(messageName);
      if (!isSecureContext || !handler || 'getScreenDetails' in window) {
        // Vane calls this name in every page; it is never the page's to fill. Here already after `document.open()`.
        if (!('\(messageName)' in window)) Object.defineProperty(window, '\(messageName)', { value() {} });
        return;
      }
      \(DeviceAccess.pagePrelude(unavailable: "'NotAllowedError', 'Permission denied.'"))
      let extended = \(extended), building = false, details = null, seen = '', watching = false, generation = 0;
      const waiting = new Set(), slots = new WeakMap();
      const slot = object => {
        const s = slots.get(object);
        if (!s) throw new TypeError('Illegal invocation');
        return s;
      };
      const make = (Class, data) => {
        building = true;
        let object;
        try { object = new Class(); } finally { building = false; }
        slots.set(object, data);
        return object;
      };
      const define = (target, methods) => Object.defineProperties(target, Object.getOwnPropertyDescriptors(methods));
      const attribute = (target, name, read) => Object.defineProperty(target.prototype, name,
        { configurable: true, enumerable: true, get() { return read(slot(this)); } });

      class ScreenDetailed extends EventTarget {
        constructor() { if (!building) throw new TypeError('Illegal constructor'); super(); }
      }
      // A Screen, as in Chrome; WebKit's own Screen takes no listeners, so these bring their own.
      Object.setPrototypeOf(ScreenDetailed.prototype, Screen.prototype);
      for (const name of ['addEventListener', 'removeEventListener', 'dispatchEvent']) {
        Object.defineProperty(ScreenDetailed.prototype, name, Object.getOwnPropertyDescriptor(EventTarget.prototype, name));
      }
      for (const name of ['left', 'top', 'isPrimary', 'isInternal', 'devicePixelRatio', 'label', 'width', 'height',
                          'availLeft', 'availTop', 'availWidth', 'availHeight', 'colorDepth', 'orientation']) {
        attribute(ScreenDetailed, name, s => s[name]);
      }
      attribute(ScreenDetailed, 'pixelDepth', s => s.colorDepth);
      class ScreenDetails extends EventTarget {
        constructor() { if (!building) throw new TypeError('Illegal constructor'); super(); }
      }
      attribute(ScreenDetails, 'screens', s => s.screens);
      attribute(ScreenDetails, 'currentScreen', s => s.current);
      handlerAttribute(ScreenDetailed, 'change');
      handlerAttribute(ScreenDetails, 'screenschange');
      handlerAttribute(ScreenDetails, 'currentscreenchange');
      expose([[ScreenDetails, 'ScreenDetails'], [ScreenDetailed, 'ScreenDetailed']]);

      // Everything is up to date before the first event, and the events come in Chrome's order.
      const update = text => {
        const news = JSON.parse(text), changed = [];
        const known = details ? slot(details) : { screens: [], current: null };
        const screens = news.screens.map(info => {
          Object.freeze(info.orientation);
          const screen = known.screens.find(s => slot(s).id === info.id);
          if (!screen) return make(ScreenDetailed, info);
          if (JSON.stringify(info) !== JSON.stringify(slot(screen))) { slots.set(screen, info); changed.push(screen); }
          return screen;
        });
        const current = screens.find(s => slot(s).id === news.current) || null, before = known.current;
        const swapped = screens.length !== known.screens.length || screens.some(s => !known.screens.includes(s));
        if (screens.length !== known.screens.length || screens.some((s, i) => s !== known.screens[i])) known.screens = Object.freeze(screens);
        known.current = current;
        seen = text;
        if (!details) { details = make(ScreenDetails, known); return; }
        if (current !== before || changed.includes(current)) details.dispatchEvent(new Event('currentscreenchange'));
        if (swapped) details.dispatchEvent(new Event('screenschange'));
        for (const screen of changed) screen.dispatchEvent(new Event('change'));
      };
      // One request is held by Vane until something differs from what this page was last told.
      const watch = async () => {
        const mine = ++generation;
        watching = true;
        try {
          while (mine === generation) {
            const text = await call('watch', { seen });
            if (mine !== generation || !text) return;
            update(text);
          }
        } catch {} finally { if (mine === generation) watching = false; }
      };

      // Vane runs the real call, so a pop-up opened in the same click does not use the click up,
      // and WebKit, which ends full screen when a page opens a window, has it opened first.
      const wrapFullscreen = () => {
        const native = Element.prototype.requestFullscreen;
        if (!native) return;
        define(Element.prototype, { requestFullscreen(options) {
          const screen = options && slots.get(options.screen);
          if (!screen || !screen.id || !activation.isActive) return native.apply(this, arguments);
          return new Promise((resolve, reject) => {
            const go = () => {
              if (waiting.delete(go)) new Promise(done => done(native.call(this, options))).then(resolve, reject);
            };
            waiting.add(go);
            call('fullscreen', { screen: screen.id }).then(placed => { if (!placed) go(); }, go);
          });
        } });
      };

      define(Screen.prototype, { get isExtended() { return extended; } });
      define(window, { async getScreenDetails() {
        const text = await call('details', { ask: activation.isActive });
        if (!details) {
          wrapFullscreen();
          addEventListener('pageshow', e => { if (e.persisted) watch(); });
        }
        update(text);
        if (!watching) watch();
        return details;
      } });

      const query = window.Permissions && Permissions.prototype.query;
      if (query) define(Permissions.prototype, { query(descriptor) {
        if (!descriptor || descriptor.name !== 'window-management') return query.apply(this, arguments);
        return call('state').then(state => {
          // The answer as it is now: `change` never fires, as for the camera.
          const status = define(new EventTarget(), { name: 'window-management', state, onchange: null });
          return Object.setPrototypeOf(status, PermissionStatus.prototype);
        });
      } });

      // Vane's way back in: a display came or went, or the next full screen may start. A plain name on
      // `window`, which nothing in the page can put something else in front of.
      Object.defineProperty(window, '\(messageName)', { value: now => {
        if (typeof now === 'boolean') extended = now; else for (const go of waiting) return go();
      } });
    })();
    """ }

    // MARK: - The displays

    /// One display as a page sees it: in points, from the main display's top left corner, y going down.
    struct Display: Encodable, Equatable {
        struct Orientation: Encodable, Equatable { var type = "landscape-primary", angle = 0 }
        var id: Int
        var label = ""
        var left = 0, top = 0, width = 0, height = 0
        var availLeft = 0, availTop = 0, availWidth = 0, availHeight = 0
        var devicePixelRatio = 1.0, colorDepth = 24
        var isPrimary = false, isInternal = false
        var orientation = Orientation()
    }

    private static func screenID(_ screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }

    /// Counted from 1 as they are seen: macOS's own ids stay with a monitor for good, which
    /// would let sites recognise it.
    private static var seenScreens: [CGDirectDisplayID] = []
    private static func number(_ screen: NSScreen) -> Int {
        let id = screenID(screen)
        if let index = seenScreens.firstIndex(of: id) { return index + 1 }
        seenScreens.append(id)
        return seenScreens.count
    }

    /// Replaced by the tests, which cannot plug one in.
    static var displays: () -> [Display] = {
        let screens = NSScreen.screens, main = screens.first?.frame.maxY ?? 0
        return screens.map { screen in
            let frame = screen.frame, free = screen.visibleFrame, id = screenID(screen)
            return Display(id: number(screen), label: screen.localizedName,
                           left: Int(frame.minX), top: Int(main - frame.maxY), width: Int(frame.width), height: Int(frame.height),
                           availLeft: Int(free.minX), availTop: Int(main - free.maxY), availWidth: Int(free.width), availHeight: Int(free.height),
                           devicePixelRatio: Double(screen.backingScaleFactor), colorDepth: screen.depth.bitsPerPixel,
                           isPrimary: screen == screens.first, isInternal: CGDisplayIsBuiltin(id) != 0,
                           orientation: .init(type: frame.height > frame.width ? "portrait-primary" : "landscape-primary",
                                              angle: Int(CGDisplayRotation(id))))
        }
    }

    // MARK: - One tab's page

    @MainActor private final class Page {
        weak var web: WKWebView?
        /// What `screen.isExtended` says there.
        var extended: Bool
        /// A document here was told something else than its script says. It may come back from the
        /// back/forward cache with that, so from then on every document is told.
        var told = false
        var current = 0
        /// The held `watch`, what that page already knows, and who asked.
        var held: (reply: Reply, seen: String, scope: SitePermissions.Scope)?
        /// The input that already started a full screen: one each, as in Chrome.
        var spent: ContinuousClock.Instant?
        /// Where the next full screen goes. It starts at once or not at all.
        var target: (display: Int, until: ContinuousClock.Instant)?
        init(web: WKWebView, extended: Bool) { self.web = web; self.extended = extended }

        func release() { held?.reply(NSNull(), nil); held = nil }
    }
    private static var pages: [UUID: Page] = [:]
    /// What each controller's script was written with; a display may have come or gone since.
    private static let written = NSMapTable<WKUserContentController, NSNumber>.weakToStrongObjects()

    /// Displays come and go, and windows move between them: seldom, so one look at every page.
    private static let observing: Void = {
        for name in [NSApplication.didChangeScreenParametersNotification, NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { changed() }
            }
        }
    }()

    static func changed() {
        let extended = displays().count > 1
        for (tabID, page) in pages {
            tell(page, extended)
            refresh(page, tabID: tabID)
        }
    }

    /// A tab dragged to a window on another display changed its screen, and neither window did.
    static func windowChanged(_ web: WKWebView) {
        for (tabID, page) in pages where page.web === web { refresh(page, tabID: tabID) }
    }

    private static func tell(_ page: Page, _ extended: Bool, again: Bool = false) {
        guard page.extended != extended || page.told && again, let web = page.web else { return }
        page.extended = extended
        page.told = true
        web.evaluateJavaScript("window.\(messageName)?.(\(extended))", in: nil, in: .page)
    }

    private static func layout(_ page: Page) -> String {
        struct Layout: Encodable { let current: Int, screens: [Display] }
        // Out of sight a page has no window; it stays where it last was.
        if let screen = page.web?.window?.screen { page.current = number(screen) }
        let screens = displays().sorted { ($0.left, $0.top) < ($1.left, $1.top) }
        let current = screens.first { $0.id == page.current } ?? screens.first { $0.isPrimary }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(Layout(current: current?.id ?? 0, screens: screens))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Answers the held request once something differs, or for good when the site lost its Allow.
    private static func refresh(_ page: Page, tabID: UUID) {
        guard let held = page.held else { return }
        guard SitePermissions.effective(scope: held.scope, type: .windowManagement, tabID: tabID) == true else { return page.release() }
        let now = layout(page)
        guard now != held.seen else { return }
        page.held = nil
        held.reply(["value": now], nil)
    }

    // MARK: - The app's side

    /// Main frame only, as for the devices: `WKFrameInfo` cannot say whether a frame was delegated this.
    static func install(on controller: WKUserContentController) {
        _ = observing
        let extended = displays().count > 1
        written.setObject(NSNumber(value: extended), forKey: controller)
        controller.addUserScript(WKUserScript(source: script(extended: extended), injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        let controller = web.configuration.userContentController
        pages[tab.id] = Page(web: web, extended: written.object(forKey: controller)?.boolValue ?? false)
        controller.addScriptMessageHandler(Bridge(tab), contentWorld: .page, name: messageName)
    }

    static func detach(from web: WKWebView) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: messageName, contentWorld: .page)
        for (tabID, page) in pages where page.web === web || page.web == nil {
            page.release()
            pages[tabID] = nil
        }
    }

    static func endDocument(tabID: UUID) {
        guard let page = pages[tabID] else { return }
        page.release()
        page.spent = nil; page.target = nil
        // The new document started from its script, which may be older than the last change.
        if let web = page.web, let extended = written.object(forKey: web.configuration.userContentController)?.boolValue { page.extended = extended }
        tell(page, displays().count > 1, again: true)
    }

    /// WebKit always goes full screen on the display with the keyboard focus. Its window is
    /// made but not yet shown when it says so, so it is moved to the chosen display first and
    /// macOS then fills that one.
    static func fullscreenChanged(tab: Tab, web: WKWebView) {
        guard let page = pages[tab.id], page.web === web else { return }
        if web.fullscreenState == .enteringFullscreen, let target = page.target {
            page.target = nil
            // Never the browser's own window, should WebKit do this in another order one day.
            if target.until > .now, let window = web.window, !window.isVisible,
               let screen = NSScreen.screens.first(where: { number($0) == target.display }) {
                var frame = screen.frame
                frame.size.height -= screen.safeAreaInsets.top    // as WebKit does for the notch
                window.setFrame(frame, display: false)
            }
        }
        refresh(page, tabID: tab.id)
    }

    /// Where the tab's next full screen goes, for the tests: there is no second display to see it on.
    static func target(tabID: UUID) -> Int? { pages[tabID]?.target?.display }

    // MARK: - The bridge

    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        private weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping Reply) {
            MainActor.assumeIsolated { WindowManagement.handle(message, tab: tab, reply: replyHandler) }
        }
    }

    private static func handle(_ message: WKScriptMessage, tab: Tab?, reply: @escaping Reply) {
        let refuse: @MainActor (String) -> Void = { reply(["error": ["NotAllowedError", $0]], nil) }
        guard let tab, let web = tab.existingWeb, web === message.webView, let page = pages[tab.id], page.web === web,
              let scope = DeviceAccess.scope(of: message, tab: tab), let body = message.body as? [String: Any]
        else { return refuse("Permission denied.") }
        let answer = SitePermissions.effective(scope: scope, type: .windowManagement, tabID: tab.id)
        switch body["op"] as? String {
        case "state":
            reply(["value": answer.map { $0 ? "granted" : "denied" } ?? "prompt"], nil)
        case "details" where answer == true:
            reply(["value": layout(page)], nil)
        case "details" where answer == nil:
            guard body["ask"] as? Bool == true, tab.hasRecentUserInput else {
                return refuse("Transient activation is required to request permission.")
            }
            SitePermissions.handle(origin: message.frameInfo.securityOrigin, frame: message.frameInfo, type: .windowManagement,
                                   tab: tab, web: web) { decision in
                if decision == .grant { reply(["value": layout(page)], nil) } else { refuse("Permission denied.") }
            }
        case "watch" where answer == true:
            page.release()
            page.held = (reply, body["seen"] as? String ?? "", scope)
            refresh(page, tabID: tab.id)
        case "fullscreen" where answer == true:
            guard let display = body["screen"] as? Int, displays().contains(where: { $0.id == display }),
                  web.fullscreenState == .notInFullscreen, tab.hasRecentUserInput, page.spent != tab.userInputAt
            else { return reply(["value": false], nil) }
            page.spent = tab.userInputAt
            page.target = (display, .now + .seconds(5))
            reply(["value": true], nil)
            // Runs as a user gesture, in place of the click that was just checked.
            web.evaluateJavaScript("window.\(messageName)?.()", in: nil, in: .page)
        default:
            refuse("Permission denied.")
        }
    }
}
