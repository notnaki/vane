import WebKit
import XCTest
@testable import vane
@testable import VaneTranslation

/// The page half of Translate Page. The Translation session itself needs a language on the Mac.
@MainActor final class PageTranslationTests: XCTestCase {
    private func page(_ html: String) async throws -> WKWebView {
        TestEnvironment.prepare()
        WebKitStartup.prepare()
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://feed.test/")!), responseHTML: html)
        let deadline = ContinuousClock.now + .seconds(20)
        while web.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(web.isLoading)
        return web
    }

    private func run(_ js: String, _ arguments: [String: Any] = [:], in web: WKWebView) async throws -> Any? {
        try await web.callAsyncJavaScript(js, arguments: arguments, contentWorld: PageTranslation.world)
    }

    /// "Translates" by shouting, as a session would hand its batches over.
    private func apply(_ texts: [String], from first: Int, _ id: UUID, in web: WKWebView) async throws {
        let batch = Dictionary(uniqueKeysWithValues: texts.enumerated().map { (String(first + $0.offset), $0.element.uppercased()) })
        _ = try await run(PageTranslation.applyJS, ["batch": batch, "id": id.uuidString], in: web)
    }

    private func added(to web: WKWebView, _ id: UUID) async -> (first: Int, texts: [String])? {
        await PageTranslation.added(to: web, id: id, every: .milliseconds(20)) { true }
    }

    func testTextThePageAddsLaterIsTranslatedAndPutBack() async throws {
        let web = try await page("""
            <!doctype html><body><p id=a> uno </p><p id=menu style="display:none">dos</p><code>kein</code><div id=feed></div></body>
            """)
        let id = UUID()
        let result = try await run(PageTranslation.collectJS, ["id": id.uuidString], in: web) as? [String: Any]
        XCTAssertEqual(result?["texts"] as? [String], ["uno"])
        // Set aside meanwhile, as Reader does, a text has its translation when it is back.
        _ = try await run("globalThis.aside = a; a.remove()", in: web)
        try await apply(["uno"], from: 0, id, in: web)
        _ = try await run("document.body.prepend(aside)", in: web)

        // Everything the page did while that was being translated comes in one go.
        _ = try await run("feed.innerHTML = '<p>tres</p><code>vier</code>'; menu.style.display = 'block'", in: web)
        let more = await added(to: web, id)
        XCTAssertEqual(more?.first, 1)
        XCTAssertEqual(more?.texts, ["dos", "tres"])
        try await apply(more?.texts ?? [], from: 1, id, in: web)
        let shown = try await run("return document.body.innerText", in: web) as? String
        XCTAssertEqual(shown?.split(whereSeparator: \.isWhitespace), ["UNO", "DOS", "kein", "TRES", "vier"])

        // Nothing new, so it waits: for a line the page writes over, which counts as new, and
        // not for one it puts its own text back into, which has its translation already.
        async let next = PageTranslation.added(to: web, id: id, every: .milliseconds(20)) { true }
        try await Task.sleep(for: .milliseconds(50))
        _ = try await run("a.firstChild.data = ' uno '; feed.firstChild.firstChild.data = 'cuatro'", in: web)
        let written = await next
        XCTAssertEqual(written?.first, 3)
        XCTAssertEqual(written?.texts, ["cuatro"])
        let back = try await run("return a.textContent", in: web) as? String
        XCTAssertEqual(back, " UNO ")
        try await apply(["cuatro"], from: 3, id, in: web)

        // Show Original ends the wait and puts everything back, the page's later text included.
        async let last = PageTranslation.added(to: web, id: id, every: .milliseconds(20)) { true }
        try await Task.sleep(for: .milliseconds(50))
        _ = try await web.evaluateJavaScript(PageTranslation.restoreJS, in: nil, contentWorld: PageTranslation.world)
        let ended = await last
        XCTAssertNil(ended)
        let original = try await run("return document.body.innerText", in: web) as? String
        XCTAssertEqual(original?.split(whereSeparator: \.isWhitespace), ["uno", "dos", "kein", "cuatro", "vier"])
    }

    /// One walk takes 5,000 texts; the next takes the rest, and the page's own changes with it.
    func testALongPageIsTranslatedInTurns() async throws {
        let web = try await page("<!doctype html><body></body>")
        _ = try await run("document.body.innerHTML = Array.from({ length: 5200 }, (_, i) => `<p>uno ${i}</p>`).join('')", in: web)
        let id = UUID()
        let result = try await run(PageTranslation.collectJS, ["id": id.uuidString], in: web) as? [String: Any]
        XCTAssertEqual((result?["texts"] as? [String])?.count, 5000)
        let more = await added(to: web, id)
        XCTAssertEqual(more?.first, 5000)
        XCTAssertEqual(more?.texts.count, 200)
        XCTAssertEqual(more?.texts.last, "uno 5199")
    }

    func testAPageInALanguageTheUserReadsIsNotOffered() {
        let text = "Bugün hava çok güzeldi, arkadaşlarımla birlikte parkta uzun bir yürüyüş yaptık."
        let english = Locale.Language(identifier: "en-US"), turkish = Locale.Language(identifier: "tr-TR")
        XCTAssertNil(PageTranslation.offerLanguage(lang: "tr", sample: text, read: [english, turkish]))
        let offered = PageTranslation.offerLanguage(lang: "tr", sample: text, read: [english])
        XCTAssertEqual(offered?.languageCode?.identifier, "tr")
    }

    func testAWaitNobodyWantsAnyMoreEnds() async throws {
        let web = try await page("<!doctype html><body><p>uno</p></body>")
        let id = UUID()
        _ = try await run(PageTranslation.collectJS, ["id": id.uuidString], in: web)
        var asked = 0
        let over = await PageTranslation.added(to: web, id: id, every: .milliseconds(10)) { asked += 1; return asked < 3 ? false : nil }
        XCTAssertNil(over)
        XCTAssertEqual(asked, 3)
    }

    func testACancelledWaitLetsThePageGo() async throws {
        let web = try await page("<!doctype html><body><p>uno</p></body>")
        let id = UUID()
        _ = try await run(PageTranslation.collectJS, ["id": id.uuidString], in: web)
        let wait = Task { await added(to: web, id)?.texts }
        try await Task.sleep(for: .milliseconds(100))
        wait.cancel()
        let texts = await wait.value        // an unanswered wait would hang here
        XCTAssertNil(texts)
    }
}
