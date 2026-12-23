import AppKit
import WebKit
import VaneCore

/// Follows a page that changes its icon after loading, such as a chat site swapping in an
/// unread badge and back. `Favicons.load` reads a page's icons once per navigation; this
/// watches the document's `<link rel=icon>` and shows whichever one the page names now.
/// The live icon is shown only: it is not saved, so a row's saved icon stays the site's own.
enum LiveFavicon {
    static let messageName = "vaneicon"
    /// Isolated, so a page cannot see the handler or post on its behalf.
    @MainActor static let world = WKContentWorld.vane

    /// Posts the last `rel=icon` href whenever the page changes its icon links, after
    /// load. Watches `<head>` only, where icons live, so a busy page body costs nothing.
    /// Idempotent: WebKit re-runs user scripts on back/forward cache restores.
    static let script = """
    (function () {
      if (window.__vaneLiveIcon) return; window.__vaneLiveIcon = true;
      var head = document.head; if (!head) return;
      function current() {
        var links = head.querySelectorAll("link[rel~='icon' i]"), href = '';
        for (var i = 0; i < links.length; i++) if (links[i].href) href = links[i].href;
        return href;
      }
      var last = current(), timer = 0;
      function check() {
        timer = 0;
        var href = current();
        if (href === last || href.length > \(maxHrefLength)) return;
        last = href;
        // '' too: a page that clears its badge by removing the link gets its own icon back.
        window.webkit.messageHandlers.\(messageName).postMessage(href);
      }
      new MutationObserver(function () { if (!timer) timer = setTimeout(check, 100); })
        .observe(head, {childList: true, subtree: true, attributes: true, attributeFilter: ['href', 'rel']});
    })();
    """

    /// Enough for a data: URL of a 64px PNG badge; `Favicons.maxBytes` caps the decoded icon.
    static let maxHrefLength = 700_000

    /// Icons already decoded, by tab and href, so a badge that blinks on and off isn't refetched.
    @MainActor private static let decoded: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()
    /// The href each tab's page named last, so a slow fetch can't replace a newer icon.
    @MainActor private static var latest: [UUID: String] = [:]

    @MainActor static func receive(_ message: WKScriptMessage, tab: Tab) {
        guard message.frameInfo.isMainFrame, let href = message.body as? String else { return }
        // No icon link left: back to the site's own icon (from `Favicons`' memory).
        if href.isEmpty {
            guard !tab.loading else { return }
            latest[tab.id] = href
            tab.favicons.load(for: tab)
            return
        }
        guard let url = URL(page: href), let page = tab.currentURL else { return }
        // A page that swaps its icon while it loads (GitHub's colour-scheme icon) would
        // show that icon until didFinish's `Favicons.load` puts the row's own back: a
        // visible blink. Before load is `Favicons.load`'s job; this one follows after.
        // ponytail: the script has already advanced `last`, so a badge set mid-load waits
        // for the page's next icon change; replay the dropped href after didFinish if a
        // site's badge ever needs to show from the first load.
        guard !tab.loading else { return }
        latest[tab.id] = href
        let key = "\(tab.id.uuidString)|\(href)" as NSString
        if let image = decoded.object(forKey: key) {
            if tab.favicon !== image { tab.favicon = image }
            return
        }
        let session = tab.favicons.session
        Task { @MainActor [weak tab] in
            guard let data = await data(for: url, page: page, session: session),
                  let image = await Task.detached(operation: { Favicons.image(from: data) }).value,
                  let tab, latest[tab.id] == href, tab.currentURL == page else { return }
            decoded.setObject(image, forKey: key)
            tab.favicon = image
        }
    }

    /// The icon's bytes: decoded in place for a data: URL, fetched as `Favicons` fetches for
    /// http(s). Nothing else, and never a local address reached from a public page.
    static func data(for url: URL, page: URL, session: URLSession) async -> Data? {
        switch url.scheme?.lowercased() {
        case "data":
            guard url.absoluteString.lowercased().hasPrefix("data:image/"),
                  let data = try? Data(contentsOf: url), data.count <= Favicons.maxBytes else { return nil }
            return data
        case "http", "https":
            guard !HTTPSOnly.reachesLocal(url, from: page.host()) else { return nil }
            return await Favicons.fetch(url, session: session)
        default:
            return nil
        }
    }

    @MainActor static func forget(_ tab: Tab) { latest[tab.id] = nil }
}
