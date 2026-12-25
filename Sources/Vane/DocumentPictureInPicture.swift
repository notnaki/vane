import AppKit
import WebKit

/// Document Picture-in-Picture (`documentPictureInPicture`), which system WebKit lacks: a small
/// window above every app that a page fills with its own elements. Music, call and timer sites use it.
///
/// It is a blank pop-up the page opens with its own `window.open`, so it has the page's origin and
/// process and elements move freely between the two. The address asked for is the whole request, and
/// WebKit's own word on the click and the frame comes with it. A page that writes that address by
/// hand gets what `requestWindow` gives, so there is nothing to forge.
@MainActor package enum DocumentPictureInPicture {
    /// `?`, not `#`: macOS 26 hands over the `#` of a blank page's address as `%23`.
    nonisolated static let address = "about:blank?vane-picture-in-picture:"
    private static let readyEvent = "vane-picture-in-picture"

    /// Page world, main frame only: definitions, and nothing else until the page asks for its window.
    static let script = #"""
    (() => {
      // A call on Meet pops out whole, in a window Vane makes itself (CallPopout.swift).
      if (!isSecureContext || !/^https?:$/.test(location.protocol) || location.hostname === 'meet.google.com'
          || 'documentPictureInPicture' in window) return;
      const open = window.open.bind(window), later = setTimeout.bind(window);
      let building = false, api = null, last = null, handler = null;
      // [EnforceRange] unsigned long long
      const length = value => {
        const n = Math.trunc(Number(value ?? 0));
        if (!(n >= 0 && n <= Number.MAX_SAFE_INTEGER)) throw new TypeError("Value is outside the 'unsigned long long' value range.");
        return n;
      };

      // WebKit takes the window for a browser tab, so `display-mode` is answered here.
      const answered = text => String(text).replace(/\(\s*display-mode\s*:\s*([\w-]+)\s*\)/gi,
        (_, mode) => mode.toLowerCase() === 'picture-in-picture' ? '(min-width: 0px)' : '(max-width: 0px)');
      const answer = rules => {
        for (const rule of rules) {
          if (rule.media && rule.media.mediaText.includes('display-mode')) rule.media.mediaText = answered(rule.media.mediaText);
          if (rule.cssRules) answer(rule.cssRules);
        }
      };
      // ponytail: style and link elements only. Rules added by script and adopted sheets keep WebKit's answer.
      const answerSheet = node => {
        if (node.nodeName !== 'LINK' && !(node.nodeName === 'STYLE' && node.textContent.includes('display-mode'))) return;
        try { answer(node.sheet.cssRules); } catch (e) {}   // not loaded yet, or another site's, which cannot be read
      };
      const watch = made => {
        const matchMedia = made.matchMedia;
        made.matchMedia = query => matchMedia.call(made, answered(query));
        // A player left in the window stops with it, and nothing else says so. Vane's own script
        // calls count as clicks, so it is asked from here.
        const closed = () => later(() => window.__vaneMedia?.('report'));
        made.addEventListener('pagehide', closed);
        new MutationObserver(changes => {
          made.addEventListener('pagehide', closed);   // `document.write` drops it
          for (const { target, addedNodes } of changes) {
            answerSheet(target);
            for (const node of addedNodes) if (node.querySelectorAll) [node, ...node.querySelectorAll('style, link')].forEach(answerSheet);
          }
        }).observe(made.document, { childList: true, subtree: true });
        made.document.addEventListener('load', event => answerSheet(event.target), true);
      };

      class DocumentPictureInPictureEvent extends Event {
        #window;
        constructor(type, init) {
          super(type, init);
          if (!init || init.window === undefined) throw new TypeError('Member DocumentPictureInPictureEventInit.window is required.');
          this.#window = init.window;
        }
        get window() { return this.#window; }
      }
      class DocumentPictureInPicture extends EventTarget {
        constructor() {
          if (!building) throw new TypeError('Illegal constructor');
          super();
        }
        get window() { return last && !last.closed ? last : null; }
        get onenter() { return handler; }
        set onenter(value) {
          if (handler) this.removeEventListener('enter', handler);
          handler = typeof value === 'function' ? value : null;
          if (handler) this.addEventListener('enter', handler);
        }
        async requestWindow(options) {
          if (options != null && typeof options !== 'object') throw new TypeError("The provided value is not of type 'DocumentPictureInPictureOptions'.");
          const { width, height, disallowReturnToOpener, preferInitialWindowPlacement } = options ?? {};
          const w = length(width), h = length(height);
          if (!w !== !h) throw new RangeError(w ? 'Height must be specified if width is specified' : 'Width must be specified if height is specified');
          const made = open('\#(address)' + [w, h, disallowReturnToOpener ? 1 : 0, preferInitialWindowPlacement ? 1 : 0]);
          if (!made) throw new DOMException('Document PiP requires user activation', 'NotAllowedError');
          made.document.dispatchEvent(new Event('\#(readyEvent)'));
          watch(made);
          if (!last) {
            // From a click in the window, `focus()` brings the page's own tab forward.
            const focus = window.focus.bind(window);
            window.focus = () => { focus(); open('\#(address)focus'); };
          }
          last = made;
          later(() => this.dispatchEvent(new DocumentPictureInPictureEvent('enter', { bubbles: true, window: made })));
          return made;
        }
      }
      for (const type of [DocumentPictureInPicture, DocumentPictureInPictureEvent]) {
        Object.defineProperty(type.prototype, Symbol.toStringTag, { value: type.name, configurable: true });
        Object.defineProperty(window, type.name, { value: type, writable: true, configurable: true });
      }
      Object.defineProperty(window, 'documentPictureInPicture', { configurable: true, enumerable: true,
        get() {
          if (!api) { building = true; try { api = new DocumentPictureInPicture(); } finally { building = false; } }
          return api;
        } });
    })();
    """#

    /// In the new window: a blank page is laid out in quirks mode and this one takes its opener's
    /// mode, as in Chrome. From Vane's world, because a site's Trusted Types refuse `document.write`
    /// to the page's; and when `requestWindow` asks, before the page has put anything there.
    private static let windowScript = """
    document.addEventListener('\(readyEvent)', () => {
      const doctype = opener.document.compatMode === 'CSS1Compat' ? '<!DOCTYPE html>' : '';
      document.open(); document.write(doctype); document.close();
    }, { once: true });
    """

    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    // MARK: - What a page asks

    /// What follows `address` when a pop-up is really this.
    nonisolated static func ask(_ url: URL?) -> Substring? {
        guard let text = url?.absoluteString, text.hasPrefix(address) else { return nil }
        return text.dropFirst(address.count)
    }

    struct Request: Equatable {
        /// Nil when the page leaves it to the browser.
        let size: NSSize?
        let canReturn: Bool
        let initialPlacement: Bool

        /// `width,height,disallowReturnToOpener,preferInitialWindowPlacement`, in whole numbers.
        init?(_ ask: Substring) {
            let parts = ask.split(separator: ",").compactMap { UInt64($0) }
            guard parts.count == 4, (parts[0] == 0) == (parts[1] == 0) else { return nil }
            size = parts[0] == 0 ? nil : NSSize(width: Double(parts[0]), height: Double(parts[1]))
            canReturn = parts[2] == 0
            initialPlacement = parts[3] != 0
        }
    }

    /// Chrome's limits: 240 by 52 at least; a quarter of the display, and 80% of either side, at
    /// most; and a small square for a page that names no size.
    nonisolated static func contentSize(_ asked: NSSize?, display: NSSize) -> NSSize {
        let asked = asked ?? NSSize(width: display.width / 5, height: display.width / 5)
        let scale = min(1, (display.width * display.height / 4 / (asked.width * asked.height)).squareRoot())
        return NSSize(width: min(max(minimum.width, (asked.width * scale).rounded()), (display.width * 0.8).rounded()),
                      height: min(max(minimum.height, (asked.height * scale).rounded()), (display.height * 0.8).rounded()))
    }
    nonisolated static let minimum = NSSize(width: 240, height: 52)

    /// The window's page for WebKit to fill, or nil, which the page hears as `NotAllowedError`.
    static func answer(_ ask: Substring, _ configuration: WKWebViewConfiguration, from frame: WKFrameInfo,
                       gesture: Bool, opener: Tab) -> WKWebView? {
        guard frame.isMainFrame else { return nil }
        if ask == "focus" {
            // Only a click in the window counts, or a page could pull its tab forward at will.
            if let made = window(of: opener), made.tab.hasRecentUserInput {
                made.tab.userInputAt = nil   // one click, one time
                goBack(to: opener)
            }
            return nil
        }
        let origin = frame.securityOrigin
        guard let request = Request(ask), !opener.isPictureInPictureWindow,
              let scope = SitePermissions.Scope(scheme: origin.protocol, host: origin.host, port: origin.port, profileID: opener.profileID),
              scope.scheme == "https" || ["localhost", "127.0.0.1", "::1"].contains(scope.host),
              !MeetCall.supports(URL(string: scope.origin)),
              Popup.firstForInput(gesture || opener.hasRecentUserInput, input: AutoDownloads.lastInput, last: &opener.popupInput)
        else { return nil }
        opener.userInputAt = nil   // used up, as in Chrome: the page can't open it again as it closes
        window(of: opener)?.window?.close()   // one for each page

        let tab = Tab(popup: configuration, isPrivate: opener.isPrivate, profileID: opener.profileID)
        tab.web.configuration.userContentController.addUserScript(WKUserScript(
            source: windowScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .vane))
        tab.web.configuration.preferences.isElementFullscreenEnabled = false   // as in Chrome
        tab.web.setValue(true, forKey: "drawsBackground")   // nothing loads here that would turn it on

        let screen = opener.existingWeb?.window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        var size = contentSize(request.size, display: screen?.frame.size ?? visible.size)
        size.height += CallPopoutWindow.siteHeaderHeight
        var frame = NSRect(x: visible.maxX - size.width - 16, y: visible.minY + 16, width: size.width, height: size.height)
        // Where the user last had this page's window, unless the page wants it back where it began.
        if !request.initialPlacement, let last = opener.pictureInPicturePlacement, last.asked == request.size {
            frame = CustomPiPWindow.recoverFrame(last.frame, screens: NSScreen.screens.map(\.visibleFrame))
        }
        opener.pictureInPicturePlacement = (request.size, frame)

        let close: () -> Void = { [weak tab] in WebsitePopupWindow.live.first { $0.tab === tab }?.window?.close() }
        let panel = CallPopoutWindow(frame: frame, site: Files.pillLabel(URL(string: scope.origin)) ?? scope.host,
                                     canReturn: request.canReturn, back: { [weak opener] in
            if let opener { goBack(to: opener) }
            close()
        }, dismiss: close)
        _ = WebsitePopupWindow(pictureInPicture: tab, of: opener, in: panel)
        if TabAudio.isMuted(opener) { TabAudio.setMuted(tab, true) }
        show(panel)
        return tab.web
    }

    /// Tests keep the window off the screen.
    static var show: (CallPopoutWindow) -> Void = { $0.show() }

    // MARK: - The open window

    static func window(of opener: Tab) -> WebsitePopupWindow? {
        WebsitePopupWindow.live.first { $0.page === opener && !$0.tab.tornDown }
    }

    /// The page behind it runs what is in the window, so it stays loaded.
    package static func isOpen(from tab: Tab) -> Bool { window(of: tab) != nil }

    private static func goBack(to opener: Tab) {
        // The page may itself be a website's pop-up, which is in no browser window.
        if let own = WebsitePopupWindow.live.first(where: { $0.tab === opener })?.window {
            own.makeKeyAndOrderFront(nil)
            NSApp.activate()
        } else { PictureInPicture.returnToTab(opener) }
    }
}

extension Tab {
    /// This page is what a `DocumentPictureInPicture` window shows.
    var isPictureInPictureWindow: Bool { WebsitePopupWindow.live.contains { $0.tab === self && $0.isPictureInPicture } }
}
