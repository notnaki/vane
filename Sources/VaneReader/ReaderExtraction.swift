// Reader extraction and rendering: the DOM walk, its bounds, and the reader document.
// Page load and user actions only, reached from vane through `ReaderHooks`.
import AppKit
import WebKit
import vane
import VaneCore

extension Reader {
    private static let payloadLimit = 4 * 1024 * 1024
    private static let textLimit = 2 * 1024 * 1024
    private static let nodeLimit = 50_000
    private static let depthLimit = 64

    /// Cheap enough to call on every didFinish: it is the same single DOM pass the real
    /// extraction does, so availability can never disagree with what entering would show —
    /// but only the word count comes back over the wire. See `extractJS(probe:)`.
    package static func isAvailable(in web: WKWebView) async -> Bool {
        guard web.url?.scheme?.hasPrefix("http") == true else { return false }
        guard let json = await evaluate(extractJS(probe: true), in: web, as: String.self),
              let data = boundedJSON(json, limit: 256),
              let p = try? JSONDecoder().decode(Probe.self, from: data), p.words >= 0 else { return false }
        return isEnough(words: p.words)
    }

    package static func enter(_ tab: vane.Tab) {
        guard !isOn(tab), entering[tab.id] == nil else { return }
        guard tab.easelID == nil, let web = tab.existingWeb, let source = web.url, !web.isLoading else {
            NSSound.beep()              // still loading, or no page at all: the shortcut was heard
            return
        }
        let id = tab.id, token = UUID()
        let generation = tab.readingDocumentGeneration
        entering[id] = token
        Task {
            defer { if entering[id] == token { entering[id] = nil } }
            guard web.url == source, !web.isLoading else { return }
            guard let e = await extract(from: web, documentToken: token.uuidString), isEnough(words: e.words) else {
                NSSound.beep()          // nothing to read here; say so rather than blank the page
                return
            }
            guard entering[id] == token, generation == tab.readingDocumentGeneration,
                  tab.existingWeb === web, web.url == source, !web.isLoading, !isOn(tab) else { return }
            let doc = html(for: e, url: source)
            // Swapping the body is *not* a navigation, which is the whole reason to do it this
            // way: the back/forward list is never touched, so no forward entries get truncated
            // the way loadHTMLString or loadSimulatedRequest would truncate them, and nothing
            // lands in history. It is also the page itself that is set aside, not a copy:
            // putting its nodes back runs no script again, and what was typed or opened in them
            // is as it was (a frame loads again, and what played is paused). Its head stays, only
            // its styles are off: a style sheet put back into a page is loaded again, and the
            // page is bare until it is there.
            // Fragment parsing with <html> as the context element starts in "before head", so
            // head/body parse. The token alone says it is the document the article was read
            // from: its address as the page writes it is not always the one `URL` does.
            let replaced = await evaluate("""
                (() => {
                  const root = document.documentElement, head = document.head;
                  if (document.readyState !== 'complete' || root.__vaneReaderToken !== \(jsString(token.uuidString))) return false;
                  const x = scrollX, y = scrollY, undirected = !root.dir, off = [], adopted = [...document.adoptedStyleSheets];
                  const scrolled = [...root.querySelectorAll('*')].filter(e => e.scrollTop || e.scrollLeft)
                    .map(e => [e, e.scrollLeft, e.scrollTop]);
                  const reader = document.createElement('html'), sheet = new CSSStyleSheet();
                  reader.innerHTML = \(jsString(doc));
                  sheet.replaceSync(reader.querySelector('style').textContent);
                  const article = reader.querySelector('body'), own = new Set(article.childNodes);
                  article.translate = \(!PageTranslation.isDone(tab));  // already in the user's language
                  // What says so (the page's body, its article) is set aside; the text may start with a Latin name.
                  if (getComputedStyle(document.querySelector('article') || document.body || root).direction === 'rtl') article.dir = 'rtl';
                  // The site's own router would show its next page inside this one.
                  article.addEventListener('click', event => event.stopPropagation());
                  const page = [...root.childNodes].filter(n => n !== head && n.dataset?.vaneZap === undefined);
                  const quiet = () => { for (const s of document.styleSheets) if (!s.disabled) { s.disabled = true; off.push(s); } };
                  const added = new MutationObserver(quiet);
                  if (head) {
                    added.observe(head, { childList: true, subtree: true, characterData: true });
                    head.addEventListener('load', quiet, true);
                  }
                  for (const n of page) n.remove();
                  root.append(article);
                  quiet();
                  document.adoptedStyleSheets = [sheet];
                  if (undirected) root.dir = 'auto';
                  scrollTo({ left: 0, top: 0, behavior: 'instant' });
                  // False once the site has put another page of its own there: that one stays,
                  // with its styles, and Reader is over.
                  const standing = () => document.documentElement === root && article.isConnected &&
                    [...own].some(n => n.nodeType === 1 && article.contains(n));
                  const swapped = new MutationObserver(() => {
                    if (standing()) return;
                    back();
                    webkit.messageHandlers.\(messageName).postMessage(0);
                  });
                  for (const n of [document, root, article]) swapped.observe(n, { childList: true });
                  const back = window.__vaneReaderBack = () => {
                    delete window.__vaneReaderBack;
                    removeEventListener('pagehide', back);
                    added.disconnect(); swapped.disconnect();
                    head?.removeEventListener('load', quiet, true);
                    const mine = standing();
                    if (mine) {
                      const since = [...article.childNodes].filter(n => ![...own].some(o => n.contains(o)));  // the page's, meanwhile
                      article.replaceWith(...page);
                      document.body?.append(...since);
                    }
                    for (const s of off) s.disabled = false;
                    document.adoptedStyleSheets = [...adopted, ...[...document.adoptedStyleSheets].filter(s => s !== sheet)];
                    for (const p of ['--r-size', '--r-font', '--r-spacing', '--r-width']) root.style.removeProperty(p);
                    if (undirected) root.removeAttribute('dir');
                    for (const [e, left, top] of scrolled) { e.scrollLeft = left; e.scrollTop = top; }
                    if (mine) scrollTo({ left: x, top: y, behavior: 'instant' });
                  };
                  // Going back to a page kept in memory finds the page, as its commit says.
                  addEventListener('pagehide', back);
                  return true;
                })()
                """, in: web, as: Bool.self)
            guard replaced == true else { return }
            guard entering[id] == token, generation == tab.readingDocumentGeneration, web.url == source else {
                web.evaluateJavaScript("window.__vaneReaderBack?.()", in: nil, in: world) { _ in }
                return
            }

            ReaderState.shared.tabs.insert(id)
            retained[id] = e
            Find.pageChanged(in: tab)
            // The reader document dies with any real navigation — a link the user clicked
            // inside it, a redirect, back/forward — whose commit drops the flag. When the
            // page's own script moves it, the article stays on screen, but is another address's.
            watch[id] = tab.web.observe(\.url, options: [.new]) { [weak tab] _, _ in
                MainActor.assumeIsolated {
                    guard tab?.leftPage(source) != false else { return }
                    watch[id] = nil
                    retained[id] = nil
                }
            }
        }
    }

    /// All `extractJS(probe: true)` sends back.
    private struct Probe: Decodable { var words = 0 }

    // internal, not private: the throwaway real-page harness drives this directly.
    package static func extract(from web: WKWebView, documentToken: String? = nil) async -> Extraction? {
        let mark = documentToken.map { "document.documentElement.__vaneReaderToken = \(jsString($0));\n" } ?? ""
        guard let json = await evaluate(mark + extractJS(), in: web, as: String.self),
              let data = boundedJSON(json, limit: payloadLimit),
              let p = try? JSONDecoder().decode(Payload.self, from: data), boundedTree(p.nodes ?? []) else { return nil }
        return build(p)
    }

    private static func evaluate<T: Sendable>(_ source: String, in web: WKWebView, as type: T.Type) async -> T? {
        await withCheckedContinuation { continuation in
            web.evaluateJavaScript(source, in: nil, in: world) { result in
                continuation.resume(returning: (try? result.get()) as? T)
            }
        }
    }

    /// Bound work before a recursive decoder or native tree traversal sees page data.
    private static func boundedJSON(_ json: String, limit: Int) -> Data? {
        guard json.utf8.prefix(limit + 1).count <= limit else { return nil }
        var depth = 0, quoted = false, escaped = false
        for byte in json.utf8 {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte == 34 { quoted = true }
            else if byte == 123 || byte == 91 {
                depth += 1
                // Each tree level has an object and a children array, plus its envelope.
                if depth > depthLimit * 2 + 4 { return nil }
            } else if byte == 125 || byte == 93 { depth -= 1 }
        }
        return json.data(using: .utf8)
    }

    private static func boundedTree(_ nodes: [Node]) -> Bool {
        var stack = nodes.map { ($0, 1) }, count = 0, textBytes = 0
        while let (node, depth) = stack.popLast() {
            count += 1
            guard depth <= depthLimit, count <= nodeLimit else { return false }
            textBytes += node.x?.utf8.count ?? 0
            guard textBytes <= textLimit else { return false }
            stack += (node.c ?? []).map { ($0, depth + 1) }
        }
        return true
    }

    package static func build(_ p: Payload) -> Extraction {
        var e = Extraction()
        e.title = (p.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        e.byline = (p.byline ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        e.lead = (p.lead ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        e.nodes = p.nodes ?? []
        // Nearly every article repeats its own headline as the first h1 inside the body.
        // A place a link leads to can stand before it.
        if let at = e.nodes.firstIndex(where: { !($0.e == "" && $0.c == nil) && $0.x != " " }), let tag = e.nodes[at].e, tag == "h1" || tag == "h2",
           plainText([e.nodes[at]]).caseInsensitiveCompare(e.title) == .orderedSame {
            e.nodes.remove(at: at)
        }
        e.words = words(in: plainText(e.nodes))
        return e
    }

    /// Chinese, Japanese, Thai, Lao and Khmer put no spaces between words: two characters
    /// there stand for one. `extractJS`'s probe counts the same way.
    package static func words(in text: String) -> Int {
        let unspaced = text.unicodeScalars.count {
            switch $0.value {
            case 0x0E00...0x0EFF, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x9FFF, 0xF900...0xFAFF: true
            default: false
            }
        }
        return text.split(whereSeparator: \.isWhitespace).count + unspaced / 2
    }

    // MARK: - Rendering (all of this is offline-testable)

    /// The only tags that reach the reader document. Extraction reads an untrusted DOM,
    /// so tag names are re-checked here; anything else is unwrapped and its text kept.
    package static let allowed: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "code",
        "ul", "ol", "li", "figure", "figcaption", "img", "a", "em", "strong",
        "b", "i", "br", "hr", "sup", "sub", "dl", "dt", "dd",
        "table", "thead", "tbody", "tfoot", "tr", "th", "td", "caption",
        // Formulas: a fraction or a power written out as plain letters says something else.
        "math", "mrow", "mi", "mn", "mo", "ms", "mtext", "mspace", "mstyle", "mpadded", "mfrac", "msqrt", "mroot",
        "msub", "msup", "msubsup", "munder", "mover", "munderover", "mmultiscripts", "mprescripts", "none", "mtable", "mtr", "mtd",
    ]

    /// Enough for element content and for a double-quoted attribute value.
    package static func esc(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 8)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    /// The page's links are relative to the page, and the reader document replaces the page
    /// in place — so they would still resolve. They are made absolute anyway because that
    /// costs nothing and is the difference between this document being portable and not.
    /// Nil for anything we refuse to emit: javascript:, data:, and whatever else a page
    /// invents. ponytail: dropping data: also drops legitimately inlined images.
    package static func resolve(_ raw: String, base: URL?) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, let u = URL(page: s, relativeTo: base),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return nil }
        return u.absoluteString
    }

    package static func render(_ nodes: [Node], base: URL?, localImages: [String: String] = [:]) -> String {
        var out = ""
        render(nodes, base: base, localImages: localImages, into: &out)
        return out
    }

    private static func render(_ nodes: [Node], base: URL?, localImages: [String: String], into out: inout String) {
        for n in nodes {
            if let t = n.x { out += esc(t); continue }
            guard let tag = n.e?.lowercased(), allowed.contains(tag) else {
                if let place = n.a?["id"] { out += "<span id=\"\(esc(place))\"></span>" }
                render(n.c ?? [], base: base, localImages: localImages, into: &out)   // unknown wrapper: keep the words
                continue
            }
            switch tag {
            case "br", "hr":
                out += "<\(tag)>"
            case "img":
                let raw = n.a?["src"] ?? ""
                guard let src = localImages[raw] ?? resolve(raw, base: base) else { continue }
                var dimensions = ""
                if let width = n.a?["width"].flatMap(Int.init), let height = n.a?["height"].flatMap(Int.init),
                   width > 0, height > 0, width <= 40_000_000 / height {
                    dimensions = " width=\"\(width)\" height=\"\(height)\""
                }
                out += "<img src=\"\(esc(src))\" alt=\"\(esc(n.a?["alt"] ?? ""))\"\(dimensions) loading=\"lazy\">"
            case "a":
                guard let href = resolve(n.a?["href"] ?? "", base: base) else {
                    render(n.c ?? [], base: base, localImages: localImages, into: &out)   // dead link, live words
                    continue
                }
                out += "<a href=\"\(esc(href))\">"
                render(n.c ?? [], base: base, localImages: localImages, into: &out)
                out += "</a>"
            default:
                out += "<\(tag)\(layout(n))>"
                render(n.c ?? [], base: base, localImages: localImages, into: &out)
                out += "</\(tag)>"
            }
        }
    }

    /// How a list is numbered, a table's cells spread and a formula is set, the only other attributes kept.
    private static func layout(_ n: Node) -> String {
        var out = ""
        for key in ["start", "value", "colspan", "rowspan"] {
            if let number = n.a?[key].flatMap({ Int($0) }) { out += " \(key)=\"\(number)\"" }
        }
        if n.a?["reversed"] != nil { out += " reversed" }
        if let type = n.a?["type"], ["a", "A", "i", "I"].contains(type) { out += " type=\"\(type)\"" }
        for key in ["display", "mathvariant", "linethickness", "stretchy"] {
            if let value = n.a?[key] { out += " \(key)=\"\(esc(value))\"" }
        }
        return out
    }

    /// The reader document: head + body, no doctype. In a tab its body and styles take the
    /// place of the page's (`enter`), so the parse mode was already settled by that page.
    /// ponytail: a page served in quirks mode renders this in quirks mode too.
    package static func html(for e: Extraction, url: URL?, localImages: [String: String] = [:]) -> String {
        let body = render(e.nodes, base: url, localImages: localImages)
        let lead = e.lead.isEmpty ? nil : resolve(e.lead, base: url)
        // og:image is usually the same picture the article already opens with; only show it
        // when the body did not bring one of its own.
        let showLead = lead != nil && !body.contains("<img")
        let host = url?.host ?? ""
        return """
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(esc(e.title))</title>
        <style>
          :root {
            color-scheme: light dark;
            --r-size: \(fontSize)px;
            --r-spacing: \(lineSpacing);
            --r-width: \(readingWidth)ch;
            --r-font: \(serif ? serifStack : sansStack);
            --bg: #fbfaf7; --fg: #1b1b1d; --dim: #6d6d73;
            --line: #e2e0d9; --link: #0a56c2; --code: #f1efe9;
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #17181b; --fg: #dedfe4; --dim: #93949c;
              --line: #2d2e34; --link: #7fb0ff; --code: #1f2126;
            }
          }
          /* A cookie wall can have locked the page's scrolling on the element that stays. */
          html { background: var(--bg); overflow: auto !important; position: static !important; height: auto !important; }
          body {
            margin: 0 auto; max-width: var(--r-width); padding: 4.5rem 1.5rem 9rem;
            background: var(--bg); color: var(--fg);
            font: var(--r-size)/var(--r-spacing) var(--r-font);
            -webkit-font-smoothing: antialiased; text-rendering: optimizeLegibility;
            overflow-wrap: break-word;
          }
          header { margin: 0 0 2.5rem; }
          h1 { font-size: 1.9em; line-height: 1.15; letter-spacing: -.02em; margin: 0 0 .5rem; }
          .by, .src { font-size: .72em; color: var(--dim); font-family: \(sansStack); }
          .by { margin: 0 0 .2rem; }
          .src { letter-spacing: .04em; text-transform: uppercase; }
          article h1, article h2, article h3, article h4, article h5, article h6 {
            line-height: 1.25; margin: 2em 0 .5em; letter-spacing: -.01em;
          }
          article h1 { font-size: 1.45em; } article h2 { font-size: 1.3em; }
          article h3 { font-size: 1.12em; }
          p, ul, ol, dl { margin: 0 0 1.15em; }
          li { margin: 0 0 .35em; }
          a { color: var(--link); text-underline-offset: .15em; }
          img { max-width: 100%; height: auto; display: block; margin: 1.6em auto; border-radius: 4px; }
          figure { margin: 1.6em 0; }
          figcaption { font: .72em/1.5 \(sansStack); color: var(--dim); text-align: center; }
          blockquote {
            margin: 1.6em 0; padding: 0; padding-inline-start: 1.1em;
            border-inline-start: 3px solid var(--line); color: var(--dim); font-style: italic;
          }
          pre, code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: .82em; }
          pre { direction: ltr; background: var(--code); padding: .9em 1em; border-radius: 6px; overflow-x: auto; }
          code { background: var(--code); padding: .1em .3em; border-radius: 3px; }
          pre code { background: none; padding: 0; }
          table { border-collapse: collapse; display: block; overflow-x: auto; max-width: 100%; margin: 1.6em 0; }
          th, td { border: 1px solid var(--line); padding: .4em .65em; text-align: start; }
          caption { text-align: start; color: var(--dim); }
          hr { border: 0; border-top: 1px solid var(--line); margin: 2.5em 0; }
          @media print { pre { white-space: pre-wrap; } }  /* paper does not scroll */
        </style>
        </head>
        <body>
        <header>
          <h1>\(esc(e.title))</h1>
          \(e.byline.isEmpty ? "" : "<p class=\"by\">\(esc(e.byline))</p>")
          \(host.isEmpty ? "" : "<p class=\"src\"><a href=\"\(esc(resolve(url?.absoluteString ?? "", base: nil) ?? ""))\">\(esc(host))</a></p>")
        </header>
        <article>
        \(showLead ? "<img src=\"\(esc(lead!))\" alt=\"\">" : "")
        \(body)
        </article>
        </body>
        """
    }

    // MARK: - The DOM walk

    /// A cut-down Readability. Score every paragraph-ish block by length, comma count and
    /// its own tag, push that score up to its parent, grandparent and great-grandparent
    /// (halved, then thirded), penalise class and id names that read like furniture, then
    /// discount each candidate by its link density and take the winner's subtree.
    ///
    /// Scored siblings preserve split stories; table headers/captions distinguish data
    /// tables from legacy layout wrappers. Hidden content never votes or survives.
    ///
    /// `probe: true` runs the identical walk and hands back only `{words: n}`. That is all
    /// availability needs, and an article's node tree is a few hundred kilobytes of JSON to
    /// stringify, ship across the process boundary and decode on the main actor — once per
    /// page load, for a button. The count is taken from the same nodes with the same rules
    /// `plainText` uses, so the two can never disagree about what entering would show.
    package static func extractJS(probe: Bool = false) -> String { #"""
    (function (PROBE) {
      var nodeCount = 0, textBytes = 0, encoder = new TextEncoder();
      function limitedJSON(value) {
        // Half an emoji in the text would make JSON that Swift refuses to read.
        var json = JSON.stringify(value, function (k, x) { return typeof x === 'string' ? x.toWellFormed() : x; });
        if (json.length > \#(payloadLimit) || encoder.encode(json).length > \#(payloadLimit)) throw new Error('Reader article is too large');
        return json;
      }
      var BAD = /combx|comment|com-|contact|foot|masthead|outbrain|promo|related|scroll|shoutbox|sidebar|sponsor|shopping|widget|nav|menu|share|social|banner|newsletter|subscribe|popup|modal|cookie|breadcrumb|advert|recirc|teaser|\bads?\b/i;
      // Broad layout words such as scroll/content are scoring signals, not deletion
      // rules. Hard deletion is reserved for clear furniture tokens and semantic tags.
      // Not `paywall`: search engines ask for that class on the article's own paragraphs, see `withheld`.
      var FURNITURE = /(^|[\s_-])(comments?|related|sidebar|share|social|newsletter|subscribe|popup|modal|cookie|breadcrumb|advert(?:isement)?|ads?|recirc|promo|sponsor|navigation|menu)(?=$|[\s_-])/i;
      // Never the story, however long.
      var OTHERS = /(^|[\s_-])(comments?|related|recirc|advert(?:isement)?)(?=$|[\s_-])/i;
      var GOOD = /article|body|content|entry|hentry|h-entry|main|page|post|text|blog|story|prose/i;
      // XHTML (and SVG inside HTML) report lowercase tagName; every check below is uppercase.
      function T(e) { return e && e.tagName ? e.tagName.toUpperCase() : ''; }
      var DROP = {SCRIPT:1,STYLE:1,NOSCRIPT:1,IFRAME:1,FORM:1,BUTTON:1,INPUT:1,SELECT:1,
                  TEXTAREA:1,SVG:1,CANVAS:1,VIDEO:1,AUDIO:1,NAV:1,ASIDE:1,FOOTER:1,HEADER:1,
                  OBJECT:1,EMBED:1,TEMPLATE:1,LABEL:1,ANNOTATION:1,'ANNOTATION-XML':1};
      var KEEP = {P:1,H1:1,H2:1,H3:1,H4:1,H5:1,H6:1,BLOCKQUOTE:1,PRE:1,CODE:1,UL:1,OL:1,LI:1,
                  FIGURE:1,FIGCAPTION:1,IMG:1,A:1,EM:1,STRONG:1,B:1,I:1,BR:1,HR:1,SUP:1,SUB:1,
                  DL:1,DT:1,DD:1,TABLE:1,THEAD:1,TBODY:1,TFOOT:1,TR:1,TH:1,TD:1,CAPTION:1};

      // A numbered list split by a picture goes on from 4, a countdown counts down, and a
      // heading over two columns stays over both.
      var MATH = /^(MATH|MROW|MI|MN|MO|MS|MTEXT|MSPACE|MSTYLE|MPADDED|MFRAC|MSQRT|MROOT|MSUB|MSUP|MSUBSUP|MUNDER|MOVER|MUNDEROVER|MMULTISCRIPTS|MPRESCRIPTS|NONE|MTABLE|MTR|MTD)$/;
      var LAYOUT = {OL:['start','reversed','type'],LI:['value'],TD:['colspan','rowspan'],TH:['colspan','rowspan']};

      function txt(e) { return (e.textContent || '').replace(/\s+/g, ' ').trim(); }
      function sig(e) {
        var c = e.getAttribute ? (e.getAttribute('class') || '') : '';
        return c + ' ' + (e.id || '') + ' ' + (e.getAttribute ? (e.getAttribute('role') || '') : '');
      }
      function density(e) {
        var t = txt(e).length; if (!t) { return 1; }
        var l = 0, a = e.getElementsByTagName('a');
        for (var i = 0; i < a.length; i++) { l += txt(a[i]).length; }
        return Math.min(l / t, 1);
      }

      // A layout class can mention sidebars while containing the page's actual main.
      // Semantic main's ancestors are layout, not furniture; its sidebars still drop.
      var semanticMain = document.querySelector('main,[role="main"]');
      // Nor is what holds most of the story, whatever the site calls it: `tag-newsletter` on an
      // article, `beside-sidebar` or `image-modal` around its text.
      var story = semanticMain || document.querySelector('article'), total, verdicts = new WeakMap();
      function prose(e) {
        return Array.from(e.querySelectorAll('p')).reduce(function (sum, p) {
          return hidden(p) || withheld(p) || p.closest('nav,aside,footer,form,dialog,[class*="comment" i],[id*="comment" i]') ? sum : sum + txt(p).length;
        }, 0);
      }
      function bad(e) {
        // A heading's id is its own words, for links to it: `cookie-attributes`, `form-navigation`.
        var name = /^H[1-6]$/.test(T(e)) ? e.className : sig(e);
        if (withheld(e)) { return true; }
        if (!FURNITURE.test(name) || (semanticMain && e.contains(semanticMain))) { return false; }
        if (!story || !story.contains(e) || OTHERS.test(name)) { return true; }
        if (!verdicts.has(e)) {
          total = total === undefined ? prose(story) : total;
          verdicts.set(e, prose(e) <= total / 2);
        }
        return verdicts.get(e);
      }
      // Text for subscribers that the site keeps from this reader: a box over the page, or it is
      // cut off, blurred or see-through. What a page does not show, Reader does not either.
      var walls = new WeakMap(), barrier;
      var paywalled = !!document.querySelector('body [class*="paywall" i],body [id*="paywall" i]');
      function withheld(e) {
        if (!paywalled) { return false; }
        var box = e.closest('body [class*="paywall" i],body [id*="paywall" i]');
        if (!box || !/(^|[\s_-])paywall(?=$|[\s_-])/i.test(sig(box)) || (semanticMain && box.contains(semanticMain))) { return false; }
        if (walls.has(box)) { return walls.get(box); }
        if (barrier === undefined) {
          barrier = Array.from(document.querySelectorAll('[class*="paywall" i],[id*="paywall" i],[class*="barrier" i],[id*="barrier" i]')).some(function (b) {
            var r = b.getBoundingClientRect(), style = getComputedStyle(b);
            // One that scrolls with the page counts wherever the reader has scrolled to.
            var height = style.position === 'fixed' ? Math.min(r.bottom, innerHeight) - Math.max(r.top, 0) : r.height;
            return !hidden(b) && /fixed|absolute|sticky/.test(style.position) && parseFloat(style.opacity) >= 0.2 && r.height > 0
              && height >= innerHeight / 2
              && Math.min(r.right, innerWidth) - Math.max(r.left, 0) >= innerWidth / 2;
          });
        }
        var value = barrier;
        // Not the page: a cookie notice cuts that off too, to stop it scrolling.
        for (var b = box; b !== document.body && !value; b = b.parentElement) {
          var style = getComputedStyle(b);
          value = parseFloat(style.opacity) < 0.2 || /blur/.test(style.filter)
            || (/hidden|clip/.test(style.overflowY) && b.scrollHeight > b.clientHeight + 40);
        }
        walls.set(box, value); return value;
      }
      var visibility = new WeakMap();
      function hidden(e) {
        if (!e || e === document.documentElement) { return false; }
        if (visibility.has(e)) { return visibility.get(e); }
        var style = getComputedStyle(e);
        var value = e.hidden || e.getAttribute('aria-hidden') === 'true'
          || style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse'
          || hidden(e.parentElement);
        visibility.set(e, value); return value;
      }
      function furniture(e) {
        for (; e && e !== document.body; e = e.parentElement) {
          if (DROP[T(e)] || bad(e)) { return true; }
        }
        return false;
      }
      var scores = new Map(), cands = [];
      function seed(e) {
        var b = 0, t = T(e);
        if (t === 'ARTICLE' || e.getAttribute('itemprop') === 'articleBody') { b += 40; }
        else if (t === 'MAIN') { b += 15; }
        else if (t === 'DIV' || t === 'SECTION') { b += 5; }
        else if (t === 'BLOCKQUOTE' || t === 'PRE' || t === 'TD') { b += 3; }
        var g = sig(e);
        if (GOOD.test(g)) { b += 25; }
        if (BAD.test(g)) { b -= 25; }
        var role = e.getAttribute('role');
        if (role === 'navigation' || role === 'complementary' || role === 'banner') { b -= 40; }
        return b;
      }
      // The page itself only for its own paragraphs: a plain page, or a Project Gutenberg book.
      function bump(e, s, own) {
        if (!e || e === document.documentElement || (e === document.body && !own)) { return; }
        if (!scores.has(e)) { scores.set(e, e === document.body ? 0 : seed(e)); cands.push(e); }
        scores.set(e, scores.get(e) + s);
      }

      // Only prose blocks seed the scores. Scoring <li> as well sounds harmless and is not:
      // on Wikipedia the reference list is hundreds of comma-heavy list items and it beats
      // the article outright. Lists still survive into the output, they just don't vote.
      var blocks = document.body ? document.body.querySelectorAll('p, pre, blockquote, td, div') : [];
      for (var i = 0; i < blocks.length; i++) {
        var block = blocks[i];
        if (hidden(block) || furniture(block)) { continue; }
        if ((T(block) === 'DIV' || T(block) === 'TD') && block.querySelector('p,pre,blockquote,div,table')) { continue; }
        var t = txt(block);
        if (t.length < 25) { continue; }
        var s = 1 + (t.split(/[,，、]/).length - 1) + Math.min(t.length / 100, 3);
        var p1 = (T(block) === 'TD' || T(block) === 'DIV') ? block : block.parentElement;
        var p2 = p1 && p1.parentElement, p3 = p2 && p2.parentElement;
        bump(p1, s, true); bump(p2, s / 2); bump(p3, s / 3);
      }

      var best = null, bestScore = 0;
      for (var i = 0; i < cands.length; i++) {
        var sc = scores.get(cands[i]) * (1 - density(cands[i]));
        if (sc > bestScore) { bestScore = sc; best = cands[i]; }
      }
      if (!best) { best = document.querySelector('article') || document.body; }
      if (!best) { return limitedJSON(PROBE ? { words: 0 } : { nodes: [] }); }

      var BLOCKS = /^(P|DIV|SECTION|ARTICLE|MAIN|UL|OL|LI|DL|DT|DD|BLOCKQUOTE|PRE|FIGURE|FIGCAPTION|H[1-6]|TABLE|THEAD|TBODY|TFOOT|TR|TH|TD|CAPTION|HR|BR)$/;
      function inline(e) { return e && !BLOCKS.test(T(e)); }
      function blank(k) { return k.x === ' '; }
      function first(set) { return (set || '').trim().split(/,?\s/)[0]; }
      var BLOCKY = 'p,div,ul,ol,blockquote,pre,figure,h1,h2,h3,h4,h5,h6,table';
      // Once for a table: looked for again at every cell, one of 40,000 rows held its page up for half a minute.
      var heads = new WeakMap();
      function headed(table) {
        if (!heads.has(table)) { heads.set(table, !!table.querySelector('th,caption')); }
        return heads.get(table);
      }
      // Code marked up as an element for each line, with no line break in the text.
      function endsLine(n, last) {
        var next = n.nextSibling;
        if (n.nodeType !== 1 || (KEEP[T(n)] && T(n) !== 'CODE') || !next
            || (next.nodeType === 3 && /^[ \t]*\r?\n/.test(next.nodeValue))) { return false; }
        while (last.c && last.c.length) { last = last.c[last.c.length - 1]; }
        if (last.e === 'br' || /\n$/.test(last.x || '')) { return false; }
        var box = getComputedStyle(n);
        return /^(block|flex|grid|list-item)$/.test(box.display) && box.float === 'none' && !/absolute|fixed/.test(box.position);
      }
      function ser(n, preformatted, depth) {
        if (depth > \#(depthLimit) || ++nodeCount > \#(nodeLimit)) throw new Error('Reader article is too large');
        if (n.nodeType === 3) {
          var v = preformatted ? n.nodeValue : n.nodeValue.replace(/\s+/g, ' ');
          if (v.length > \#(textLimit) || (textBytes += encoder.encode(v).length) > \#(textLimit)) throw new Error('Reader article is too large');
          if (preformatted ? v.length > 0 : /\S/.test(v)) { return { x: v }; }
          // The space between two links or two words in different styles.
          return v && inline(n.previousSibling) && inline(n.nextSibling) ? { x: ' ' } : null;
        }
        if (n.nodeType !== 1) { return null; }
        var tag = T(n), enlarged = tag === 'BUTTON' && n.closest('figure') && n.querySelector('img');
        if (enlarged) { n = enlarged; tag = 'IMG'; }  // a picture to click for a larger one
        if (DROP[tag] || hidden(n)) { return null; }
        if (tag === 'IMG') {
          // `src` holds a data: placeholder until a lazy image is scrolled to.
          var own = n.getAttribute('src') || '';
          var standIn = !own || /^data:/i.test(own) || (n.naturalWidth > 0 && n.naturalWidth < 10);
          var lazy = n.getAttribute('data-src') || (standIn ? n.getAttribute('data-lazy-src') || n.getAttribute('data-original')
            || first(n.getAttribute('data-srcset') || n.getAttribute('data-lazy-srcset')) : '');
          var src = lazy || (standIn ? first(n.getAttribute('srcset')) : '') || own;
          if (!src) { return null; }
          try { src = new URL(src, document.baseURI).href; } catch (_) { return null; }
          // A loaded image narrower than 100px is a spacer, an icon or a tracking pixel,
          // unless what loaded is only standing in for the real one.
          if (n.naturalWidth && n.naturalWidth < 100 && (!lazy || n.currentSrc === src)) { return null; }
          return { e: 'img', a: { src: src, alt: n.getAttribute('alt') || '' } };
        }
        if (tag === 'BR' || tag === 'HR') { return { e: tag.toLowerCase() }; }
        // Furniture nested inside the article body: share rails, related-story boxes.
        if (n !== best && bad(n)) { return null; }
        var kids = [], code = preformatted || tag === 'PRE';
        for (var i = 0; i < n.childNodes.length; i++) {
          var k = ser(n.childNodes[i], code, depth + 1);
          if (k) { kids.push(k); }
          if (k && code && endsLine(n.childNodes[i], k)) { kids.push({ x: '\n' }); }
        }
        // Layout tables retain prose without pretending their grid is article data.
        var table = /^(TABLE|THEAD|TBODY|TFOOT|TR|TH|TD)$/.test(tag) && n.closest('table');
        var data = table && headed(table);
        // An empty cell still holds its column, and an empty part of a formula its place in it.
        var math = MATH.test(tag), cell = math || (data && (tag === 'TH' || tag === 'TD'));
        var name = n.getAttribute('id') || (tag === 'A' && n.getAttribute('name'));
        var place = name && places.has(name) && roots.indexOf(n) < 0 ? { e: '', a: { id: name } } : null;
        if (!cell && (code ? !kids.length : kids.every(blank))) { return place; }
        if (place) { kids.unshift(place); }
        if (tag === 'A') {
          var href = n.getAttribute('href') || '';
          return href ? { e: 'a', a: { href: n.href }, c: kids } : { e: '', c: kids };
        }
        if (table && !data) { return { e: tag === 'TD' ? 'p' : '', c: kids }; }
        if (KEEP[tag] || math) {
          var a;
          (math ? ['display', 'mathvariant', 'linethickness', 'stretchy'] : LAYOUT[tag] || []).forEach(function (k) {
            var v = n.getAttribute(k), number = math ? NaN : parseInt(v, 10);
            if (v !== null) { (a = a || {})[k] = number === number ? String(number) : v; }
          });
          return { e: tag.toLowerCase(), a: a, c: kids };
        }
        // Sites that mark paragraphs up as divs would otherwise run together as one blob.
        if (!preformatted && (tag === 'DIV' || tag === 'SECTION') && !n.querySelector(BLOCKY)) {
          return { e: 'p', c: kids };
        }
        return { e: '', c: kids };
      }

      function meta(sel) { var e = document.querySelector(sel); return e ? (e.getAttribute('content') || '') : ''; }
      var h1 = document.querySelector('h1');
      var title = meta('meta[property="og:title"]') || meta('meta[name="twitter:title"]')
               || (h1 ? txt(h1) : '') || document.title || '';
      // "Headline - Site Name": when the page's own h1 is a prefix of the title, the rest
      // is the site's branding and belongs nowhere near a reading view.
      var head1 = h1 ? txt(h1) : '';
      if (head1.length >= 10 && title.indexOf(head1) === 0) { title = head1; }
      var who = document.querySelector('[rel=author],[itemprop=author],.byline,.author,.c-byline');
      // article:author is a profile *url* as often as it is a name; a url is not a byline.
      function name(v) { return /^https?:/i.test(v) ? '' : v; }
      var byline = name(meta('meta[name="author"]')) || name(meta('meta[property="article:author"]'))
               || (who ? txt(who).slice(0, 140) : '');
      var lead = meta('meta[property="og:image"]') || meta('meta[name="twitter:image"]');

      // Equal sibling sections commonly split a story. Add only scored prose siblings,
      // never all of main/body (which would bring back recommendations and navigation).
      var roots = [best];
      if (best.parentElement && T(best) !== 'TD') {
        var siblings = best.parentElement.children;
        roots = [];
        for (var i = 0; i < siblings.length; i++) {
          var sibling = siblings[i];
          var score = (scores.get(sibling) || 0) * (1 - density(sibling));
          if (sibling === best || (!hidden(sibling) && !furniture(sibling)
              && score >= Math.max(10, bestScore * 0.2))) { roots.push(sibling); }
        }
      }
      // An article cut into boxes of one kind by its pictures and adverts, each of them as
      // deep as `best`: all from the first of them to the last.
      var articles = document.querySelectorAll('article'), kind = best.classList[0];
      var article = best.closest('article') || (articles.length === 1 ? articles[0] : null);
      var parts = kind && article && article.contains(best) ? cands.filter(function (e) {
        return e === best || (e.classList[0] === kind && T(e) === T(best) && article.contains(e) && density(e) < 0.5);
      }) : [];
      if (parts.length > 1) { parts = parts.concat(roots); }
      var whole = best;
      while (parts.some(function (e) { return !whole.contains(e); })) { whole = whole.parentElement; }
      if (parts.length > 1 && parts.indexOf(whole) < 0) {
        var boxes = Array.from(whole.children).map(function (box) {
          return { box: box, part: parts.some(function (e) { return box.contains(e); }) };
        });
        while (!boxes[0].part) { boxes.shift(); }
        while (!boxes[boxes.length - 1].part) { boxes.pop(); }
        roots = boxes.filter(function (b) {
          return b.part || (!hidden(b.box) && !furniture(b.box) && (!txt(b.box) || density(b.box) < 0.5));
        }).map(function (b) { return b.box; });
      }
      // With a box for each paragraph none of them wins: then the smallest one that holds
      // most of the article.
      var most = article ? prose(article) / 2 : 0;
      if (roots.reduce(function (sum, e) { return sum + txt(e).length; }, 0) < most) {
        if (!article.contains(best)) { best = article; }
        while (best !== article && prose(best) <= most) { best = best.parentElement; }
        roots = [best];
      }
      // A footnote or a table of contents leads to a place in the article: keep the places.
      var here = location.href.split('#')[0], places = new Set();
      roots.forEach(function(e) {
        e.querySelectorAll('a[href*="#"]').forEach(function (a) {
          if (!a.hash || a.href.split('#')[0] !== here) { return; }
          try { places.add(decodeURIComponent(a.hash.slice(1))); } catch (_) {}
        });
      });
      var nodes = [];
      roots.forEach(function(e) {
        var root = ser(e, false, 1);
        if (root) { nodes = nodes.concat(root.e === '' && root.c ? root.c : [root]); }
      });
      while (nodes.length && blank(nodes[0])) { nodes.shift(); }     // so a headline is still first
      if (PROBE) {
        // `Reader.plainText` and `build`, in the two places they are allowed to be: the
        // same separators, the same headline de-duplication, the same whitespace split.
        function flat(ns) {
          var out = '';
          for (var i = 0; i < ns.length; i++) {
            var n = ns[i];
            if (n.x) { out += n.x; }
            if (n.c) { out += flat(n.c); }
            if (['p','br','li','pre','td','th','h1','h2','h3','h4','h5','h6'].indexOf(n.e) >= 0) { out += ' '; }
          }
          return out.trim();
        }
        var head = nodes.find(function (n) { return !(n.e === '' && !n.c) && !blank(n); });
        if (head && (head.e === 'h1' || head.e === 'h2')
            && flat([head]).toLowerCase() === title.trim().toLowerCase()) {
          nodes.splice(nodes.indexOf(head), 1);
        }
        var text = flat(nodes);
        var unspaced = (text.match(/[\u0E00-\u0EFF\u1780-\u17FF\u3040-\u30FF\u3400-\u9FFF\uF900-\uFAFF]/g) || []).length;
        return limitedJSON({ words: (text ? text.split(/\s+/).length : 0) + (unspaced >> 1) });
      }
      return limitedJSON({ title: title, byline: byline, lead: lead, nodes: nodes });
    })(\#(probe))
    """# }

    package static func decode(_ json: String) -> Payload {
        (try? JSONDecoder().decode(Payload.self, from: Data(json.utf8))) ?? Payload()
    }
}
