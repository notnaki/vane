import vane
import VaneReader
import AppKit

extension Reader {
    // MARK: - check

    /// Offline only. Everything asserted here is the Swift half: the DOM walk itself needs a
    /// browser and is exercised by loading real pages, not by this.
    package static func check() -> [(String, Bool)] {
        let base = URL(string: "https://example.com/news/2026/story.html")!
        func n(_ tag: String, _ kids: [Node]) -> Node { Node(e: tag, c: kids) }
        func t(_ s: String) -> Node { Node(x: s) }

        // Escaping.
        let nasty = render([n("p", [t("5 < 6 & \"seven\" <script>alert(1)</script>")])], base: base)
        let hostileTag = render([Node(e: "script", c: [t("boom")])], base: base)
        let quotedAlt = render([Node(e: "img", a: ["src": "/a.png", "alt": "he said \"hi\""])], base: base)

        // Link resolution.
        let root = render([Node(e: "a", a: ["href": "/other"], c: [t("x")])], base: base)
        let rel = render([Node(e: "a", a: ["href": "next.html"], c: [t("x")])], base: base)
        let proto = render([Node(e: "img", a: ["src": "//cdn.example/p.jpg"])], base: base)
        let abs = render([Node(e: "a", a: ["href": "https://other.test/z"], c: [t("x")])], base: base)
        let js = render([Node(e: "a", a: ["href": "javascript:alert(1)"], c: [t("keep me")])], base: base)
        let dataImg = render([Node(e: "img", a: ["src": "data:image/gif;base64,R0lGOD"])], base: base)

        // Preferences round-trip. Restored so `check()` leaves no footprint.
        let (oldSize, oldSerif) = (UserDefaults.vane.object(forKey: "readerFontSize"),
                                   UserDefaults.vane.object(forKey: "readerSerif"))
        defer {
            UserDefaults.vane.set(oldSize, forKey: "readerFontSize")
            UserDefaults.vane.set(oldSerif, forKey: "readerSerif")
        }
        UserDefaults.vane.removeObject(forKey: "readerFontSize")
        let defaultSize = fontSize
        fontSize = 24
        let roundTrippedSize = fontSize
        fontSize = 400
        let clampedHigh = fontSize
        fontSize = 2
        let clampedLow = fontSize
        fontSize = 24
        serif = false
        let sansDoc = html(for: Extraction(title: "T", nodes: [n("p", [t("body")])], words: 900), url: base)
        serif = true
        let serifDoc = html(for: Extraction(title: "T", nodes: [n("p", [t("body")])], words: 900), url: base)

        // A whole document.
        let article = Extraction(
            title: "Ampersands & <angles>", byline: "Ada Lovelace",
            lead: "/img/lead.jpg",
            nodes: [n("p", [t("one two three")]), n("p", [t("four five")])], words: 900)
        let doc = html(for: article, url: base)
        let anon = html(for: Extraction(title: "T", nodes: [n("p", [t("x")])], words: 900), url: base)

        return [
            // escaping
            ("markup in page text is escaped, not emitted",
             nasty.contains("&lt;script&gt;") && !nasty.contains("<script")),
            ("ampersands and quotes in text are escaped",
             nasty.contains("5 &lt; 6 &amp; &quot;seven&quot;")),
            ("a tag the page invented is unwrapped and its text kept",
             hostileTag == "boom"),
            ("quotes inside an attribute value are escaped",
             quotedAlt.contains("alt=\"he said &quot;hi&quot;\"")),
            ("the title is escaped in both the head and the header",
             doc.contains("<title>Ampersands &amp; &lt;angles&gt;</title>")
             && doc.contains("<h1>Ampersands &amp; &lt;angles&gt;</h1>")),

            // link resolution
            ("a root-relative link resolves against the origin",
             root.contains("href=\"https://example.com/other\"")),
            ("a document-relative link resolves against the directory",
             rel.contains("href=\"https://example.com/news/2026/next.html\"")),
            ("a protocol-relative src takes the page's scheme",
             proto.contains("src=\"https://cdn.example/p.jpg\"")),
            ("an already-absolute link is left alone",
             abs.contains("href=\"https://other.test/z\"")),
            ("a javascript: link is dropped but its words survive",
             js == "keep me"),
            ("a data: image is dropped entirely", dataImg.isEmpty),
            ("with no base url a relative link is dropped, not half-written",
             render([Node(e: "a", a: ["href": "/x"], c: [t("w")])], base: nil) == "w"),

            // preferences
            ("font size defaults to something readable", defaultSize == 19),
            ("font size round-trips through UserDefaults", roundTrippedSize == 24),
            ("font size clamps at both ends", clampedHigh == 32 && clampedLow == 13),
            ("the persisted font size reaches the document", doc.contains("--r-size: 24px")),
            ("the typeface toggle round-trips and reaches the document",
             sansDoc.contains("--r-font: -apple-system") && serifDoc.contains("--r-font: \"Iowan Old Style\"")),

            // the threshold
            ("a stub of a page is not enough for reader mode", isEnough(words: 60) == false),
            ("one word short of the threshold is still not enough",
             isEnough(words: minimumWords - 1) == false),
            ("exactly the threshold is enough", isEnough(words: minimumWords)),
            ("a real article is enough", isEnough(words: 800)),
            ("a synthetic extraction that yields only a stub is refused",
             isEnough(words: build(decode(
                 "{\"nodes\":[{\"e\":\"p\",\"c\":[{\"x\":\"only a handful of words here\"}]}]}"
                 )).words) == false),
            ("a synthetic extraction that yields an article is accepted",
             isEnough(words: build(decode(
                 "{\"nodes\":[{\"e\":\"p\",\"c\":[{\"x\":\""
                 + String(repeating: "word ", count: 200) + "\"}]}]}")).words)),
            ("word count comes from the text, not the markup",
             build(decode("{\"title\":\"T\",\"nodes\":[{\"e\":\"p\",\"c\":[{\"x\":\"one two three\"}]},"
                          + "{\"e\":\"p\",\"c\":[{\"x\":\"four\"}]}]}")).words == 4),
            ("a repeated headline is dropped from the body",
             build(decode("{\"title\":\"Hello\",\"nodes\":[{\"e\":\"h1\",\"c\":[{\"x\":\"Hello\"}]},"
                          + "{\"e\":\"p\",\"c\":[{\"x\":\"body\"}]}]}")).nodes.count == 1),

            // the document
            ("the document adapts to dark mode", doc.contains("prefers-color-scheme: dark")),
            ("the reading column has a measure", doc.contains("max-width: var(--r-width)")),
            ("the byline is shown when there is one", doc.contains("Ada Lovelace")),
            ("no byline means no empty byline line", !anon.contains("class=\"by\"")),
            ("the source host is shown", doc.contains(">example.com<")),
            ("the lead image is resolved against the page url",
             doc.contains("src=\"https://example.com/img/lead.jpg\"")),
            ("the body survives into the document", doc.contains("<p>one two three</p>")),
        ]
    }
}
