import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneReader

@MainActor final class ReaderTests: XCTestCase {
    private let prose = String(repeating: "Readable prose, with detail and evidence for the reader. ", count: 24)
    private func fixture(_ html: String) async throws -> WKWebView {
        TestEnvironment.prepare()
        WebKitStartup.prepare()
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://reader.test/news/story")!),
                                 responseHTML: "<!doctype html><html><body>" + html + "</body></html>")
        let deadline = Date().addingTimeInterval(10)
        while web.isLoading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(web.isLoading)
        addTeardownBlock { @MainActor in web.stopLoading() }
        return web
    }
    private func extraction(_ html: String) async throws -> Reader.Extraction {
        let web = try await fixture(html)
        let extracted = await Reader.extract(from: web)
        let result = try XCTUnwrap(extracted)
        let probeJSON: String = await withCheckedContinuation { continuation in
            web.evaluateJavaScript(Reader.extractJS(probe: true), in: nil, in: Reader.world) { result in
                continuation.resume(returning: (try? result.get()) as? String ?? "{}")
            }
        }
        let probe = try JSONSerialization.jsonObject(with: Data(probeJSON.utf8)) as! [String: Int]
        XCTAssertEqual(probe["words"], result.words)
        return result
    }
    /// Ask on Page reads the article where there is one, and what a dashboard shows where not.
    func testAskReadsThePageWhereThereIsNoArticle() async throws {
        let hook = ReaderHooks.extract
        ReaderHooks.extract = { await Reader.extract(from: $0) }
        defer { ReaderHooks.extract = hook }
        let article = try await fixture("<nav>Menu entry</nav><article><p>\(prose)</p><p>\(prose)</p></article>")
        let read = await AskOnPage.text(of: article)
        XCTAssertTrue(read.contains("Readable prose") && !read.contains("Menu entry"), read)
        let dashboard = try await fixture("<header>Orders <b>42</b></header><form><label>Refunds: 3</label></form><script>var hidden = 1</script>")
        let shown = await AskOnPage.text(of: dashboard)
        XCTAssertTrue(shown.contains("Orders 42") && shown.contains("Refunds: 3") && !shown.contains("hidden"), shown)
    }

    func testSpacesUnspacedLanguagesAndLazyImagesSurvive() async throws {
        let headed = try await extraction("<article>\n<!-- entry --> <header>x</header> <h1>My long headline</h1><p>\(prose)</p><p>\(prose)</p></article>")
        XCTAssertFalse(Reader.plainText(headed.nodes).contains("My long headline"), "the title above the article already says it")
        let anchored = try await extraction("<article><a name='top'></a> <h1>My long headline</h1><p>\(prose)</p><p>\(prose) <a href='#top'>Up</a></p></article>")
        XCTAssertFalse(Reader.plainText(anchored.nodes).contains("My long headline"))
        XCTAssertTrue(Reader.render(anchored.nodes, base: nil).contains("top"), "and the link still has its place")

        let joined = try await extraction("<article><p><em>Hello</em> <strong>world</strong> by <a href='/a'>Ada</a> <a href='/b'>Bob</a></p><p>\(prose)</p><p>\(prose)</p></article>")
        XCTAssertTrue(Reader.plainText(joined.nodes).contains("Hello world by Ada Bob"))

        let japanese = String(repeating: "これは読みやすい記事の本文です、詳細と根拠があります。", count: 40)
        let article = try await extraction("<article><p>\(japanese)</p><p>\(japanese)</p></article>")
        XCTAssertTrue(Reader.isEnough(words: article.words))

        let pixel = "data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=="
        let lazy = try await extraction("<article><p>\(prose)</p><p>\(prose)</p><img src='\(pixel)' data-srcset='/big.jpg 1x, /bigger.jpg 2x'><img src='\(pixel)' data-src='/other.jpg'><img src='\(pixel)' data-lazy-src='/rocket.jpg'><p>\(prose)</p></article>")
        let html = Reader.render(lazy.nodes, base: nil)
        XCTAssertTrue(html.contains("https://reader.test/rocket.jpg"), html)
        XCTAssertTrue(html.contains("https://reader.test/big.jpg") && html.contains("https://reader.test/other.jpg"), html)
    }
    func testPageJSONSerializerCannotForgeReaderExtraction() async throws {
        let web = try await fixture("""
            <article><h1>Original article</h1><p>ORIGINAL \(prose)</p></article>
            <script>
              JSON.stringify = function () {
                return '{"title":"FORGED TITLE","nodes":[{"x":"FORGED BODY"}]}';
              };
            </script>
            """)
        let extracted = await Reader.extract(from: web)
        let result = try XCTUnwrap(extracted)
        XCTAssertEqual(result.title, "Original article")
        XCTAssertTrue(Reader.plainText(result.nodes).contains("ORIGINAL"))
        XCTAssertFalse(Reader.plainText(result.nodes).contains("FORGED BODY"))
    }
    func testPageJSONSerializerCannotForgeReaderAvailability() async throws {
        let web = try await fixture("""
            <article><p>A short page with too little text for Reader.</p></article>
            <script>JSON.stringify = function () { return '{"words":1000000}'; };</script>
            """)
        let available = await Reader.isAvailable(in: web)
        XCTAssertFalse(available, "A page serializer must not make a short page qualify as an article")
    }
    func testPageDOMPrototypeOverridesCannotForgeReaderText() async throws {
        let web = try await fixture("""
            <article><h1>Original article</h1><p>ORIGINAL \(prose)</p></article>
            <script>
              Object.defineProperty(Node.prototype, 'textContent', {
                configurable: true, get: function () { return 'FORGED PROTOTYPE TEXT'; }
              });
              Object.defineProperty(Node.prototype, 'nodeValue', {
                configurable: true, get: function () { return 'FORGED PROTOTYPE TEXT'; }
              });
            </script>
            """)
        let extracted = await Reader.extract(from: web)
        let result = try XCTUnwrap(extracted)
        XCTAssertEqual(result.title, "Original article")
        XCTAssertTrue(Reader.plainText(result.nodes).contains("ORIGINAL"))
        XCTAssertFalse(Reader.plainText(result.nodes).contains("FORGED PROTOTYPE TEXT"))
        let available = await Reader.isAvailable(in: web)
        XCTAssertTrue(available, "Page prototype overrides must not suppress a readable article")
    }
    func testReaderExtractionDocumentTokenIsNotExposedToPageScripts() async throws {
        let web = try await fixture("<article><p>ORIGINAL \(prose)</p></article>")
        let extracted = await Reader.extract(from: web, documentToken: "native-document-token")
        let result = try XCTUnwrap(extracted)
        XCTAssertTrue(Reader.plainText(result.nodes).contains("ORIGINAL"))
        let exposed = try await web.evaluateJavaScript("typeof document.documentElement.__vaneReaderToken !== 'undefined'") as? Bool
        XCTAssertEqual(exposed, false, "The page must not observe or replace Reader's document identity token")
    }
    func testReaderRejectsExcessivelyNestedArticleBeforeNativeTreeUse() async throws {
        let nested = String(repeating: "<span>", count: 80) + prose + String(repeating: "</span>", count: 80)
        let web = try await fixture("<article><p>\(nested)</p></article>")
        let extracted = await Reader.extract(from: web)
        XCTAssertTrue(extracted == nil, "Deep page markup must not reach recursive native Reader processing")
        let available = await Reader.isAvailable(in: web)
        XCTAssertFalse(available)
    }
    func testReaderRejectsOversizedArticleText() async throws {
        let text = String(repeating: "article ", count: 300_000)
        let web = try await fixture("<article><p>\(text)</p></article>")
        let extracted = await Reader.extract(from: web)
        XCTAssertTrue(extracted == nil, "An article exceeding the text budget must not cross into native tree processing")
        let available = await Reader.isAvailable(in: web)
        XCTAssertFalse(available)
    }
    func testSavedReadingMeasureAndSpacingReachDocumentWithClickableSource() {
        TestEnvironment.prepare()
        let keys = ["readerLineSpacing", "readerWidth"]
        let old = keys.map { UserDefaults.vane.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { UserDefaults.vane.set(value, forKey: key) } }
        UserDefaults.vane.set(1.9, forKey: keys[0]); UserDefaults.vane.set(82, forKey: keys[1])
        let html = Reader.html(for: Reader.Extraction(title: "Article"), url: URL(string: "https://reader.test/news/story?a=1&b=2"))
        XCTAssertTrue(html.contains("--r-spacing: 1.9")); XCTAssertTrue(html.contains("--r-width: 82ch"))
        XCTAssertTrue(html.contains("href=\"https://reader.test/news/story?a=1&amp;b=2\""))
    }
    func testTextSizeKeepsTheReadingPlace() async throws {
        TestEnvironment.prepare()
        let size = Reader.fontSize
        defer { Reader.fontSize = size }
        Reader.fontSize = 19
        let nodes = (0..<60).map { Reader.Node(e: "p", c: [Reader.Node(x: "Part \($0). \(prose)")]) }
        let web = try await fixture(Reader.html(for: Reader.Extraction(title: "Long", nodes: nodes), url: nil))
        let top = "[...document.querySelectorAll('article p')].findIndex(p => p.getBoundingClientRect().bottom > 0)"
        _ = try await web.evaluateJavaScript("scrollTo(0, 9000)")
        let before = try await web.evaluateJavaScript(top) as? Int
        Reader.fontSize = 28
        _ = try await web.evaluateJavaScript(Reader.preferenceScript.replacingOccurrences(of: "120ms ease-out", with: "0s") + "true")
        let after = try await web.evaluateJavaScript(top) as? Int
        XCTAssertGreaterThan(before ?? 0, 3)
        XCTAssertEqual(after, before)
    }
    func testPreferenceBoundsAndPersistence() {
        TestEnvironment.prepare()
        let keys = ["readerFontSize", "readerSerif", "readerLineSpacing", "readerWidth"]
        let old = keys.map { UserDefaults.vane.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { UserDefaults.vane.set(value, forKey: key) } }
        for key in keys { UserDefaults.vane.removeObject(forKey: key) }
        XCTAssertEqual(Reader.lineSpacing, 1.65); XCTAssertEqual(Reader.readingWidth, 68)
        Reader.setLineSpacing(1.9, in: nil); Reader.setReadingWidth(82, in: nil)
        XCTAssertEqual(UserDefaults.vane.double(forKey: keys[2]), 1.9)
        XCTAssertEqual(UserDefaults.vane.integer(forKey: keys[3]), 82)
        Reader.setLineSpacing(999, in: nil); Reader.setReadingWidth(-3, in: nil)
        XCTAssertEqual(Reader.lineSpacing, 2.1); XCTAssertEqual(Reader.readingWidth, 44)
        Reader.setLineSpacing(.nan, in: nil); XCTAssertEqual(Reader.lineSpacing, 1.65)
    }
    func testDocumentBasePreservesRelativeArticleLinksAndImages() async throws {
        let result = try await extraction("<base href='https://cdn.reader.test/articles/'><article><p>\(prose)<a href='next'>Next article</a></p><img data-src='photo.jpg' width='600'></article>")
        let html = Reader.render(result.nodes, base: URL(string: "https://reader.test/news/story"))
        XCTAssertTrue(html.contains("https://cdn.reader.test/articles/next"))
        XCTAssertTrue(html.contains("https://cdn.reader.test/articles/photo.jpg"))
    }
    func testSemanticMainInsideSidebarLayoutIsNotDiscarded() async throws {
        let result = try await extraction("<div class='layout__2-sidebars-inline'><aside><p>SIDEBAR \(prose)</p></aside><main id='content'><section class='content-section'><p>GUIDE \(prose)</p></section><section class='content-section'><p>EXAMPLE \(prose)</p></section></main></div>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("GUIDE")); XCTAssertTrue(text.contains("EXAMPLE")); XCTAssertFalse(text.contains("SIDEBAR"))
    }
    /// WIRED and The New Yorker as they are today: all but the first paragraphs have the class.
    func testParagraphsMarkedForSearchEnginesAsPaidStay() async throws {
        let result = try await extraction("<article><div class='body__inner-container'><p>FIRST \(prose)</p><p class='paywall'>SECOND \(prose)</p><p class='paywall'>THIRD \(prose)</p></div></article>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("FIRST") && text.contains("SECOND") && text.contains("THIRD"), text)
        // Also under a cookie notice that stops the page scrolling, and beside a wall nobody sees.
        let read = try await extraction("<style>html{overflow:hidden;height:100%}</style><main><div class='article-content has-ads'><p>FIRST \(prose)</p><p class='paywall'>SECOND \(prose)</p></div></main><div class='paywall-overlay' style='position:fixed;inset:0;opacity:0'>Subscribe</div>")
        XCTAssertTrue(Reader.plainText(read.nodes).contains("SECOND"))
        // Those a site keeps from you are not shown here either.
        for (box, over) in [("style='height:60px;overflow:hidden'", ""), ("style='filter:blur(8px)'", ""),
                            ("", "<div class='paywall-modal' style='position:fixed;inset:0'>Subscribe</div>"),
                            // Further down than what is on screen when Reader opens.
                            ("", "<div class='paywall-overlay' style='position:absolute;top:3000px;height:2000px;left:0;right:0'>Subscribe</div>")] {
            let kept = try await extraction("<article><div class='body'><p>FIRST \(prose)</p><p>\(prose)</p><div class='paywall' \(box)><p>SECOND \(prose)</p><p>\(prose)</p></div></div></article>\(over)")
            let text = Reader.plainText(kept.nodes)
            XCTAssertTrue(text.contains("FIRST") && !text.contains("SECOND") && !text.contains("Subscribe"), box + over)
        }
    }
    func testOtherStoriesNeverStandInForTheStory() async throws {
        let teasers = (0..<10).map { "<article-teaser><p>TEASER \($0) \(prose)</p></article-teaser>" }.joined()
        let story = try await extraction("<main><div class='story'><p>STORY \(prose)</p><p>\(prose)</p></div><section class='related'>\(teasers)</section></main>")
        let text = Reader.plainText(story.nodes)
        XCTAssertTrue(text.contains("STORY") && !text.contains("TEASER"), text)
        let parts = try await extraction("<main><section><div class='container'><p>STORY \(prose)</p><p>\(prose)</p><p>\(prose)</p></div></section><section><div class='container'><p>JOIN \(prose)</p></div></section></main>")
        XCTAssertFalse(Reader.plainText(parts.nodes).contains("JOIN"))
    }
    /// Substack, Ghost's `tag-newsletter`, France 24 and Business Insider as they are today.
    func testAStoryInABoxNamedLikeFurnitureStays() async throws {
        for box in ["article class='newsletter-post post'", "div class='content__beside-sidebar'", "div class='image-modal'"] {
            let name = box.prefix { $0 != " " }
            let result = try await extraction("<main><\(box)><p>STORY \(prose)</p><p>\(prose)</p></\(name)><div class='related'><p>OTHER \(prose)</p></div><div id='comments'><p>COMMENT \(prose)\(prose)\(prose)</p></div></main>")
            let text = Reader.plainText(result.nodes)
            XCTAssertTrue(text.contains("STORY"), box)
            XCTAssertFalse(text.contains("OTHER") || text.contains("COMMENT"), box)
        }
    }
    func testAHeadingLinkedToByItsWordsStays() async throws {
        let result = try await extraction("<article><p>\(prose)</p><h2 id='social-media-plan'>Plan</h2><p>\(prose)</p><h3 class='related'>Related</h3></article>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("Plan") && !text.contains("Related"), text)
    }
    /// A Project Gutenberg book: its paragraphs stand in the page itself, its letters in boxes.
    func testAPageWithNoBoxAroundItsTextIsReadWhole() async throws {
        let result = try await extraction("<p>START \(prose)</p><p>\(prose)</p><div class='letter'><p>LETTER \(prose)</p></div><p>END \(prose)</p>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("START") && text.contains("LETTER") && text.contains("END"), text)
    }
    func testAPictureInAButtonThatEnlargesItStays() async throws {
        let result = try await extraction("<article><p>\(prose)</p><figure><button aria-label='Expand'>+<img src='/lime.jpg'></button></figure><p>\(prose)</p></article>")
        XCTAssertTrue(Reader.render(result.nodes, base: nil).contains("https://reader.test/lime.jpg"))
    }
    func testFormulasKeepTheirShapeAndLoseTheirSource() async throws {
        let formula = "<math display='inline'><semantics><mfrac><mn>1</mn><msup><mi>d</mi><mn>2</mn></msup></mfrac><annotation encoding='application/x-tex'>\\frac{1}{d^2}</annotation></semantics></math>"
        let result = try await extraction("<article><p>The variance is \(formula) here. \(prose)</p><p>\(prose)</p></article>")
        let html = Reader.render(result.nodes, base: nil)
        XCTAssertTrue(html.contains("<math display=\"inline\"><mfrac><mn>1</mn><msup><mi>d</mi><mn>2</mn></msup></mfrac></math>"), html)
        XCTAssertFalse(html.contains("frac{"), "the TeX it was written in")
    }
    /// BBC News, DER SPIEGEL, NBC News and WIRED as they are today: pictures and adverts cut the text in pieces.
    func testAnArticleInPiecesIsReadFromTheFirstToTheLast() async throws {
        func piece(_ inner: String) -> String { "<div class='row'><div><div><div class='rich-text'>\(inner)</div></div></div></div>" }
        let result = try await extraction("<main><article><h1>Headline</h1>\(piece("<p>FIRST \(prose)</p>"))<div class='row'><figure><img src='/a.jpg'><figcaption>CAPTION</figcaption></figure></div><div class='newsletter-signup'><p>SIGNUP \(prose)</p></div>\(piece("<p>SECOND \(prose)</p><p>\(prose)</p><p>\(prose)</p>"))<h2>MIDDLE</h2>\(piece("<p>LAST words of the story, short ones.</p>"))<div class='row'><p>AFTER \(prose)</p></div></article></main>")
        let text = Reader.plainText(result.nodes)
        for word in ["FIRST", "CAPTION", "SECOND", "MIDDLE", "LAST"] { XCTAssertTrue(text.contains(word), word) }
        XCTAssertFalse(text.contains("SIGNUP") || text.contains("AFTER"), text)
        // The opening and the ending in boxes of another kind.
        let framed = try await extraction("<article><div><div><div class='intro'><p>OPENING \(prose)</p></div><div class='body-text'><p>\(prose)</p></div><figure><img src='/a.jpg'></figure><div class='body-text'><p>\(prose)</p></div><div class='outro'><p>ENDING \(prose)</p></div></div></div></article>")
        let whole = Reader.plainText(framed.nodes)
        XCTAssertTrue(whole.contains("OPENING") && whole.contains("ENDING"), whole)
        // TIME: so many boxes around each paragraph that no box above them gets its votes.
        let boxed = (0..<12).map { "<div class='a\($0)'><div><div><div><p>Part \($0). \(prose)</p></div></div></div></div>" }.joined()
        let deep = try await extraction("<main><article>\(boxed)</article></main>")
        XCTAssertTrue((0..<12).allSatisfy { Reader.plainText(deep.nodes).contains("Part \($0).") })
    }
    func testNavigationDuringReaderEntryDoesNotReplaceDestination() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let tab = Tab(isPrivate: true)
        defer { if Reader.isOn(tab) { Reader.exit(tab) }; tab.tearDown() }
        let source = URL(string: "https://reader.test/source")!
        let target = URL(string: "https://reader.test/destination")!
        tab.web.loadSimulatedRequest(URLRequest(url: source), responseHTML: "<!doctype html><article><p>Source \(prose)</p></article>")
        var deadline = Date().addingTimeInterval(10)
        while tab.web.isLoading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        Reader.enter(tab)
        tab.web.loadSimulatedRequest(URLRequest(url: target), responseHTML: "<!doctype html><article><p>Destination \(prose)</p></article>")
        deadline = Date().addingTimeInterval(10)
        while tab.web.isLoading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(Reader.isOn(tab))
        let rewritten = try await tab.web.evaluateJavaScript("!!document.querySelector('.src')") as? Bool
        XCTAssertEqual(rewritten, false)
    }
    func testLayoutClassDoesNotDiscardSemanticArticleProse() async throws {
        let result = try await extraction("<article><div class='scroll-content'><p>SCROLL \(prose)</p></div></article>")
        XCTAssertTrue(Reader.plainText(result.nodes).contains("SCROLL"))
    }
    func testSyntaxHighlightedCodeKeepsWhitespaceOnlyNewlineNodes() async throws {
        let result = try await extraction("<article><p>\(prose)</p><pre><code><span>alpha</span>\n<span>  beta</span>\n<span>    gamma</span></code></pre></article>")
        XCTAssertTrue(Reader.render(result.nodes, base: nil).contains("alpha\n  beta\n    gamma"))
    }
    func testCodeWithAnElementForEachLineKeepsItsLines() async throws {
        let result = try await extraction("<article><p>\(prose)</p><pre><code><div><div>alpha</div></div><div><div>  beta</div></div></code></pre>"
            + "<pre><span style='display:block'>one</span><span style='display:block'>two</span></pre>"
            + "<pre style='display:grid'><span>red</span>\n<span>blue</span></pre></article>")
        let html = Reader.render(result.nodes, base: nil)
        XCTAssertTrue(html.contains("<pre><code>alpha\n  beta</code></pre>"), html)
        XCTAssertTrue(Reader.plainText(result.nodes).contains("alpha\nbeta"))
        XCTAssertTrue(html.contains("<pre>one\ntwo</pre>"), html)
        XCTAssertTrue(html.contains("<pre>red\nblue</pre>"), html)
    }
    func testSameURLDocumentNavigationClearsReaderState() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let tab = Tab(isPrivate: true)
        defer { if Reader.isOn(tab) { Reader.exit(tab) }; tab.tearDown() }
        let url = URL(string: "https://reader.test/article")!
        let html = "<!doctype html><article><p>\(prose)</p></article>"
        tab.web.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        var deadline = Date().addingTimeInterval(10)
        while tab.web.isLoading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        Reader.enter(tab)
        while !Reader.isOn(tab), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(Reader.isOn(tab))
        tab.web.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        deadline = Date().addingTimeInterval(10)
        while tab.web.isLoading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(Reader.isOn(tab))
    }
    func testRightToLeftArticleStaysRightToLeft() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let tab = Tab(isPrivate: true)
        defer { Reader.forget(tab: tab); tab.tearDown() }
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://reader.test/rtl")!), responseHTML:
            "<!doctype html><title>BBC</title><body dir=rtl><article><p>\(prose)</p><blockquote>\(prose)</blockquote></article>")
        try await compatibilityWait { !tab.web.isLoading && tab.web.url != nil }
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        let shown = try await tab.web.evaluateJavaScript("""
            [getComputedStyle(document.querySelector('article p')).direction, getComputedStyle(document.querySelector('blockquote')).borderRightWidth].join()
            """) as? String
        XCTAssertEqual(shown, "rtl,3px")
    }
    func testBackFromAFootnoteStaysInReader() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.pages["/story"] = "<title>Story</title><article><p>\(prose)<a id=note href='#one'>1</a></p><p>\(prose)</p><ol><li id=one>Source</li></ol></article>"
        let tab = Tab(isPrivate: true)
        defer { Reader.forget(tab: tab); tab.tearDown() }
        let story = try server.url("/story")
        tab.go(story)
        try await compatibilityWait { tab.web.url == story && !tab.loading && !tab.web.isLoading }
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        (tab.web as? LinkContextWebView)?.steps.input()    // the user clicked for it: Back passes over what a page does alone
        _ = try await tab.web.evaluateJavaScript("document.querySelector('article a').click()")
        try await compatibilityWait { tab.web.url?.fragment() == "one" }
        _ = tab.web.goBack()
        try await compatibilityWait { tab.web.url == story }
        XCTAssertTrue(Reader.isOn(tab))
    }
    func testAnArticleTheSiteOpensWithoutALoadCanBeRead() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.pages["/home"] = "<title>Home</title><p>Headlines</p>"
        let tab = Tab(isPrivate: true)
        defer { tab.tearDown() }
        let home = try server.url("/home")
        tab.go(home)
        try await compatibilityWait { tab.web.url == home && !tab.loading && !tab.web.isLoading }
        XCTAssertFalse(tab.readerAvailable)
        _ = try await tab.web.evaluateJavaScript("history.pushState(null, '', '/story'); document.body.innerHTML = '<article><p>\(prose)</p></article>'")
        try await compatibilityWait { tab.readerAvailable }
    }
    /// Reader sets the page aside rather than replacing it: leaving it loads nothing again.
    func testLeavingReaderPutsThePageItselfBack() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.contentTypes["/site.css"] = "text/css"
        server.pages["/site.css"] = "#note { color: rgb(1, 2, 3); }"
        server.pages["/next"] = "<title>Next</title>"
        server.pages["/story"] = """
            <!doctype html><title>Story</title><link rel=stylesheet href="/site.css">
            <style id=own>p { color: rgb(4, 5, 6) !important; }</style>
            <div id=box style="height: 100px; overflow: auto"><div style="height: 500px"></div></div>
            <input id=note><article>\((0..<6).map { "<p>Part \($0). \(prose)</p>" }.joined())</article>
            <div style="height: 3000px"></div>
            <script>window.runs = (window.runs || 0) + 1; note.oninput = () => { window.heard = true; };</script>
            """
        let tab = Tab(isPrivate: true)
        defer { Reader.forget(tab: tab); tab.tearDown() }
        tab.web.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        let story = try server.url("/story")
        tab.go(story)
        try await compatibilityWait { tab.web.url == story && !tab.loading && !tab.web.isLoading }
        _ = try await tab.web.evaluateJavaScript("note.value = 'typed'; box.scrollTop = 40; scrollTo(0, 300)")
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        // The page's own scripts go on, and may style it: not the article.
        _ = try await tab.web.evaluateJavaScript("""
            own.append(' p { font-size: 99px !important; }');
            document.body.append(Object.assign(document.createElement('i'), { id: 'toast' }));
            """)
        let gone = try await tab.web.evaluateJavaScript("""
            [!document.getElementById('note'), scrollY,
             getComputedStyle(document.querySelector('article p')).color === 'rgb(4, 5, 6)',
             getComputedStyle(document.querySelector('article p')).fontSize === '99px'].join('|')
            """) as? String
        XCTAssertEqual(gone, "true|0|false|false")
        _ = try await tab.web.evaluateJavaScript("history.replaceState(null, '', '/story?part=2')")
        try await compatibilityWait { tab.web.url?.query() == "part=2" }
        XCTAssertTrue(Reader.isOn(tab), "the article is still what is on screen")

        Reader.toggle(tab)
        XCTAssertFalse(Reader.isOn(tab))
        // Asked in the turn after: nothing is loading, and the page is all there.
        let page = try await tab.web.evaluateJavaScript("""
            note.dispatchEvent(new Event('input'));
            [runs, note.value, box.scrollTop, scrollY, getComputedStyle(note).color, heard, !!toast.isConnected, document.title,
             document.documentElement.outerHTML.slice(0, 6), document.querySelectorAll('.src').length].join('|')
            """) as? String
        XCTAssertEqual(page, "1|typed|40|300|rgb(1, 2, 3)|true|true|Story|<html>|0")
        XCTAssertFalse(tab.web.isLoading)
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /story") }.count, 1)

        // Going back within the page's own document leaves Reader first.
        (tab.web as? LinkContextWebView)?.steps.input()    // the user clicked for it: Back passes over what a page does alone
        _ = try await tab.web.evaluateJavaScript("history.pushState(null, '', '/story?part=3')")
        try await compatibilityWait { tab.web.url?.query() == "part=3" }
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        _ = tab.web.goBack()
        XCTAssertFalse(Reader.isOn(tab))
        try await compatibilityWait { tab.web.url?.query() == "part=2" }
        let within = try await tab.web.evaluateJavaScript("[runs, note.value].join()") as? String
        XCTAssertEqual(within, "1,typed")

        // Leaving from Reader and coming back finds the page too.
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        let next = try server.url("/next")
        tab.go(next)
        try await compatibilityWait { tab.web.url == next && !tab.loading && !tab.web.isLoading }
        tab.back()
        try await compatibilityWait { tab.web.url?.path() == "/story" && !tab.loading && !tab.web.isLoading }
        let back = try await tab.web.evaluateJavaScript("[window.heard, note.value].join()") as? String
        XCTAssertEqual(back, "true,typed", "the page kept in memory, not one loaded again")
        XCTAssertFalse(Reader.isOn(tab))

        // A link in the article is not the site's own router's to take. A page the site puts
        // there by itself ends Reader, and has its styles.
        Reader.enter(tab)
        try await compatibilityWait { Reader.isOn(tab) }
        let routed = try await tab.web.evaluateJavaScript("""
            document.addEventListener('click', event => { event.preventDefault(); window.routed = true; });
            document.querySelector('article p').click();
            for (const each of [...document.body.children]) each.remove();
            document.body.insertAdjacentHTML('beforeend', '<p id=note>Another page</p>');
            !!window.routed
            """) as? Bool
        XCTAssertEqual(routed, false)
        try await compatibilityWait { !Reader.isOn(tab) }
        let other = try await tab.web.evaluateJavaScript("[note.textContent, getComputedStyle(note).color].join('|')") as? String
        XCTAssertEqual(other, "Another page|rgb(4, 5, 6)")
    }
    func testSplitArticleKeepsSiblingSectionsAndRejectsLongFurniture() async throws {
        let result = try await extraction("<main><div class='article-body'><p>FIRST \(prose)</p></div><div class='article-body'><h2>Continuation</h2><p>LAST \(prose)</p></div><div class='related'><p>RELATED \(prose)</p></div></main>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("FIRST")); XCTAssertTrue(text.contains("LAST")); XCTAssertFalse(text.contains("RELATED"))
    }
    func testLegacyTableLayoutRetainsEssayButNotNavigation() async throws {
        let result = try await extraction("<table><tr><td><nav>MENU</nav></td><td><font>ESSAY \(prose)<br><br>ENDING \(prose)</font></td></tr></table>")
        let text = Reader.plainText(result.nodes)
        XCTAssertTrue(text.contains("ESSAY")); XCTAssertTrue(text.contains("ENDING")); XCTAssertFalse(text.contains("MENU"))
        XCTAssertTrue(Reader.isEnough(words: result.words))
    }
    func testArticleRetainsDataTableAndPreformattedCodeWithoutHiddenText() async throws {
        let result = try await extraction("<article><h1>Technical article</h1><p>\(prose)</p><table><caption>Results</caption><tr><th>Model</th><th>Score</th></tr><tr><td>A</td><td>42</td></tr></table><pre><code>one\n  two\n    three</code></pre><div hidden>HIDDEN \(prose)</div><p style='display:none'>SECRET \(prose)</p></article>")
        let html = Reader.render(result.nodes, base: URL(string: "https://reader.test"))
        XCTAssertTrue(html.contains("<table>")); XCTAssertTrue(html.contains("<th>Score</th>")); XCTAssertTrue(html.contains("one\n  two\n    three"))
        XCTAssertFalse(html.contains("HIDDEN")); XCTAssertFalse(html.contains("SECRET"))
    }
    func testTablesKeepTheirColumnsAndListsTheirNumbers() async throws {
        let result = try await extraction("<article><p>\(prose)</p><table><tr><th></th><th colspan='2'>2026</th></tr><tr><td rowspan='2'>A</td><td>1</td><td></td></tr></table>"
            + "<ol reversed start='9'><li>nine</li><li value='4'>four</li></ol><ol type='a'><li>first</li></ol></article>")
        let html = Reader.render(result.nodes, base: nil)
        XCTAssertTrue(html.contains("<tr><th></th><th colspan=\"2\">2026</th></tr><tr><td rowspan=\"2\">A</td><td>1</td><td></td></tr>"), html)
        XCTAssertTrue(html.contains("<ol start=\"9\" reversed><li>nine</li><li value=\"4\">four</li></ol><ol type=\"a\"><li>first</li></ol>"), html)
    }
    func testFootnotesLeadThereAndBack() async throws {
        let result = try await extraction("<article><h2 id='unlinked'>Notes</h2><p>\(prose)<sup id='ref:1'><a href='#fn%3A1'>1</a></sup></p><p>\(prose)</p>"
            + "<ol><li id='fn:1'>The source. <a href='/news/story#ref:1'>Back</a></li></ol><a name='end'></a><p><a href='#end'>End</a></p></article>")
        let html = Reader.render(result.nodes, base: nil)
        XCTAssertTrue(html.contains("<sup><span id=\"ref:1\"></span><a href=\"https://reader.test/news/story#fn%3A1\">1</a></sup>"), html)
        XCTAssertTrue(html.contains("<li><span id=\"fn:1\"></span>The source."), html)
        XCTAssertTrue(html.contains("<span id=\"end\"></span>") && !html.contains("unlinked"), html)
    }
    func testLazyFigureUsesRealImageAndKeepsCaptionAndLinks() async throws {
        // The one image here that is asked for, so not from reader.test: that waits for DNS.
        let result = try await extraction("<article><p>\(prose)</p><figure><img src='https://127.0.0.1:2/placeholder.gif' data-src='/full.jpg' width='600'><figcaption>Caption <a href='../credit'>credit</a></figcaption></figure></article>")
        let html = Reader.render(result.nodes, base: URL(string: "https://reader.test/news/story"))
        XCTAssertTrue(html.contains("https://reader.test/full.jpg")); XCTAssertTrue(html.contains("<figcaption>")); XCTAssertTrue(html.contains("https://reader.test/credit"))
    }
}
