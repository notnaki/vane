import Network
import WebKit
import XCTest
@testable import Vane

/// Retry, against a server that drops the connection halfway.
@MainActor final class DownloadTests: XCTestCase {
    /// Sends one file, breaking off halfway the first `cuts` times. With `tag` it can be asked
    /// for the rest, unless it `refuses`. `renames`: it suggests another name from the second request on.
    /// `gone`: it has only an error page.
    private final class Server: @unchecked Sendable {
        let body = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let listener: NWListener, tag: Bool, refuses: Bool, renames: Bool, gone: Bool
        private let queue = DispatchQueue(label: "download-test")
        private var cuts: Int, ranges = 0, asked = 0
        var continued: Int { queue.sync { ranges } }
        init(cuts: Int, tag: Bool, refuses: Bool = false, renames: Bool = false, gone: Bool = false) throws {
            self.cuts = cuts; self.tag = tag; self.refuses = refuses; self.renames = renames; self.gone = gone
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                    self.answer(String(decoding: data ?? Data(), as: UTF8.self), on: connection)
                }
            }
            listener.start(queue: queue)
        }
        private func answer(_ request: String, on connection: NWConnection) {
            let from = request.lowercased().split(separator: "\r\n").first { $0.hasPrefix("range: bytes=") }
                .flatMap { Int($0.dropFirst(13).prefix(while: \.isNumber)) } ?? 0
            if from > 0 { ranges += 1 }
            asked += 1
            if gone {
                connection.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\nContent-Length: 4\r\nConnection: close\r\n\r\ngone".utf8), contentContext: .finalMessage, completion: .contentProcessed { _ in })
                return
            }
            guard from == 0 || !refuses, from < body.count else {
                connection.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), contentContext: .finalMessage, completion: .contentProcessed { _ in })
                return
            }
            var head = from > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" : "HTTP/1.1 200 OK\r\n"
            if tag { head += "ETag: \"one\"\r\nAccept-Ranges: bytes\r\n" }
            if renames, asked > 1 { head += "Content-Disposition: attachment; filename=\"other.command\"\r\n" }
            head += "Content-Type: application/octet-stream\r\nContent-Length: \(body.count - from)\r\nConnection: close\r\n\r\n"
            cuts -= 1
            let end = cuts >= 0 ? from + (body.count - from) / 2 : body.count
            connection.send(content: Data(head.utf8) + body[from..<end], contentContext: .finalMessage, completion: .contentProcessed { _ in })
        }
    }
    private func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done(), what)
    }
    /// A busy phone hears that a download started only once the server has answered.
    private func busy() { Thread.sleep(forTimeInterval: 0.5) }
    private func saved(_ stem: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Downloads.folder.path)) ?? []).filter { $0.hasPrefix(stem) }
    }
    /// What has arrived of one that isn't whole yet.
    private func partial(_ stem: String) -> [String] {
        (FileManager.default.subpaths(atPath: Downloads.partial.path) ?? []).map { ($0 as NSString).lastPathComponent }.filter { $0.hasPrefix(stem) }
    }
    /// A page to download from, once WebKit's network process is up for its store: a slow Mac can
    /// take so long to start it that WebKit kills it, and a download caught in that breaks off
    /// with nothing received, or never leaves. A killed one answers too, but without the cookie.
    private func page(_ store: WKWebsiteDataStore = .nonPersistent()) async throws -> WKWebView {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "up", .value: "1", .domain: "vane.test", .path: "/"]))
        var up = false
        for _ in 0..<100 where !up {
            await store.httpCookieStore.setCookie(cookie)
            up = await !store.httpCookieStore.allCookies().isEmpty
            if !up { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(up, "WebKit's network process")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        return WKWebView(frame: .zero, configuration: configuration)
    }
    /// Starts it as a tab that is gone by the time it fails would, and retries each time it breaks
    /// off. `kept`: whether what arrived is still there each time.
    private func download(cuts: Int, tag: Bool, refuses: Bool = false, renames: Bool = false, kept: [Bool]) async throws -> Server {
        let server = try Server(cuts: cuts, tag: tag, refuses: refuses, renames: renames), stem = UUID().uuidString, downloads = Downloads.shared
        try await wait("the server") { server.listener.port ?? 0 != 0 }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.listener.port!.rawValue)/\(stem).bin"))
        let store = WKWebsiteDataStore.nonPersistent()
        var web: WKWebView? = try await page(store)
        web?.startDownload(using: URLRequest(url: url)) { downloads.start($0, store: store) }
        try await wait("started") { downloads.current?.name.hasPrefix(stem) == true }
        web = nil
        for kept in kept {
            try await wait("broke off") { downloads.current?.failed == true }
            XCTAssertEqual(partial(stem), kept ? ["\(stem).bin"] : [])
            XCTAssertEqual(saved(stem), [], "a file cut short is not among the saved ones")
            let broken = downloads.current?.id
            try XCTUnwrap(downloads.current?.retry)()
            busy()
            try await wait("retried") { downloads.current?.id != broken }
        }
        try await wait("saved") { downloads.current.map { $0.progress >= 1 && $0.file != nil } == true }
        XCTAssertEqual(saved(stem), ["\(stem).bin"])
        XCTAssertEqual(partial(stem), [])
        let file = try XCTUnwrap(downloads.current?.file)
        try await wait("all of it") { (try? Data(contentsOf: file)) == server.body }
        try? FileManager.default.removeItem(at: file)
        downloads.current = nil
        server.listener.cancel()
        return server
    }

    /// A page whose process died out of view comes back to its place in the list, not as one more page after itself.
    func testAPageWhoseProcessDiedIsNotListedTwice() async throws {
        let server = try Server(cuts: 0, tag: false, gone: true)
        defer { server.listener.cancel() }
        try await wait("the server") { server.listener.port ?? 0 != 0 }
        let site = "http://127.0.0.1:\(server.listener.port!.rawValue)/"
        let first = try XCTUnwrap(URL(string: site + "1")), second = try XCTUnwrap(URL(string: site + "2"))
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: first, title: "Local"))
        let web = tab.webView
        // Shown, but for the moment its process dies: iOS puts it to sleep where nobody sees its page.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        window.isHidden = false
        window.addSubview(web)
        defer { web.removeFromSuperview(); window.isHidden = true }
        try await wait("the first page") { !web.isLoading && web.backForwardList.currentItem?.url == first }
        web.load(URLRequest(url: second))
        try await wait("the second page") { !web.isLoading && web.backForwardList.currentItem?.url == second }
        web.removeFromSuperview()
        web.perform(NSSelectorFromString("_killWebContentProcessAndResetState"))
        try await wait("its process is gone") { tab.recoverWhenShown && web.url == nil }
        window.addSubview(web)
        tab.recover()
        try await wait("the page is back") { !web.isLoading && web.url == second }
        XCTAssertEqual(web.backForwardList.backList.map { $0.url }, [first])
    }

    func testRetryGoesOnWhereItStoppedEachTime() async throws {
        let server = try await download(cuts: 3, tag: true, kept: [true, true, true])
        XCTAssertEqual(server.continued, 3)
    }

    func testRetryFromTheStartReplacesTheBrokenFile() async throws {
        let server = try await download(cuts: 1, tag: false, kept: [false])
        XCTAssertEqual(server.continued, 0)
    }

    func testRetryFromTheStartKeepsTheApprovedName() async throws {
        _ = try await download(cuts: 1, tag: false, renames: true, kept: [false])
    }

    /// It breaks off while its question is up: a yes shows that, with Retry; a no leaves nothing.
    func testAFailureDuringTheQuestionWaitsForTheAnswer() async throws {
        let server = try Server(cuts: 0, tag: false), downloads = Downloads.shared
        try await wait("the server") { server.listener.port ?? 0 != 0 }
        let web = try await page()
        for yes in [false, true] {
            let stem = UUID().uuidString, asked = expectation(description: "asked")
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.listener.port!.rawValue)/\(stem).bin"))
            downloads.current = nil
            web.startDownload(using: URLRequest(url: url)) { download in
                downloads.start(download, store: .nonPersistent()) { _ in
                    download.delegate?.download?(download, didFailWithError: URLError(.networkConnectionLost), resumeData: nil)
                    asked.fulfill()
                    return yes
                }
            }
            await fulfillment(of: [asked], timeout: 30)
            if yes {
                try await wait("shown as failed") { downloads.current?.failed == true }
                XCTAssertNotNil(downloads.current?.retry)
                XCTAssertEqual(downloads.current?.name, "\(stem).bin")
            } else {
                for _ in 0..<20 { await Task.yield() }
                XCTAssertNil(downloads.current)
            }
            XCTAssertEqual(saved(stem), [])
        }
        downloads.current = nil
        server.listener.cancel()
    }

    /// No answer at all, so nothing to ask about: a link you tapped still says it failed.
    func testATappedLinkWhoseServerIsGoneShowsAsFailed() async throws {
        let downloads = Downloads.shared, web = try await page()
        downloads.current = nil
        web.startDownload(using: URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:2/report.pdf")))) { download in
            downloads.start(download, store: .nonPersistent(), tapped: true) { _ in XCTFail("nothing to ask about"); return false }
        }
        try await wait("shown as failed") { downloads.current?.failed == true }
        XCTAssertEqual(downloads.current?.name, "report.pdf")
        XCTAssertNotNil(downloads.current?.retry)
        downloads.current = nil
    }

    /// The page a site sends with an error is not the file.
    func testAnErrorPageIsNotSavedAsTheFile() async throws {
        let server = try Server(cuts: 0, tag: false, gone: true), stem = UUID().uuidString, downloads = Downloads.shared
        try await wait("the server") { server.listener.port ?? 0 != 0 }
        let web = try await page()
        downloads.current = nil
        web.startDownload(using: URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.listener.port!.rawValue)/\(stem).pdf")))) { download in
            downloads.start(download, store: .nonPersistent(), tapped: true) { _ in XCTFail("nothing to ask about"); return false }
        }
        try await wait("shown as failed") { downloads.current?.failed == true }
        XCTAssertEqual(downloads.current?.name, "\(stem).pdf")
        XCTAssertNotNil(downloads.current?.retry)
        XCTAssertEqual(saved(stem), [])
        downloads.current = nil
        server.listener.cancel()
    }

    /// Its last progress is heard a turn after it ended, and mustn't put the pill back to "Downloading…".
    func testLateProgressDoesNotUndoTheEnd() async throws {
        let downloads = Downloads.shared, web = try await page(), ended = expectation(description: "ended")
        downloads.current = nil
        web.startDownload(using: URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:2/late.bin")))) { download in
            downloads.start(download, store: .nonPersistent())
            download.progress.totalUnitCount = 10
            download.progress.completedUnitCount = 5
            download.delegate?.downloadDidFinish?(download)
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 30)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(downloads.current?.progress, 1)
        downloads.current = nil
    }

    /// Linked, PassKit brings 540 more libraries to every launch (see `wallet`).
    func testWalletIsLoadedOnlyForAPass() {
        XCTAssertNil(DownloadPill.wallet(URL(filePath: "/ticket.pdf")))
        XCTAssertNil(NSClassFromString("PKPass"))
    }

    func testARefusalToGoOnIsNotTheFile() async throws {
        let server = try await download(cuts: 1, tag: true, refuses: true, kept: [true, false])
        XCTAssertEqual(server.continued, 1)
    }
}
