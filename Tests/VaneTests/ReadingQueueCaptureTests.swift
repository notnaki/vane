import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneReader

actor HeldReadingImages: ReadingQueueImageLoading {
    var started = false
    private var continuation: CheckedContinuation<ReadingQueueImageResult, Never>?
    func collect(urls: [URL]) async -> ReadingQueueImageResult {
        started = true
        return await withCheckedContinuation { continuation = $0 }
    }
    func resume() { continuation?.resume(returning: .init()); continuation = nil }
}

actor CountingReadingImages: ReadingQueueImageLoading {
    var calls = 0, asked: [URL] = []
    func collect(urls: [URL]) async -> ReadingQueueImageResult { calls += 1; asked = urls; return .init() }
}

@MainActor final class ReadingQueueCaptureTests: XCTestCase {
    func testPrivateSaveHasNoRepositoryOrImageWork() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        let capture = ReadingQueueCapture()
        XCTAssertFalse(ReadingQueueCapture.canSave(tab: store.active, in: store))
        if let tab = store.active { await capture.save(tab: tab, in: store) }
        XCTAssertTrue(capture.capturing.isEmpty)
    }
    func testColdQueueReportsDuplicateAndPreservesSavedCopyWithoutImageWork() async throws {
        TestEnvironment.prepare(); NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try CompatibilityServer(); defer { server.stop() }
        server.pages["/article"] = "<title>Changed live title</title><article><p>" + String(repeating: "Readable live article words. ", count: 100) + "</p></article>"
        try await compatibilityWait { server.port != nil }
        let url = try server.url("/article"), store = TabStore(profileID: ProfileManager.defaultID)
        store.newTab(url); let tab = try XCTUnwrap(store.active)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        try await compatibilityWait { !tab.web.isLoading && tab.web.url == url }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var article = makeReadingArticle(); article.sourceURL = url.absoluteString
        article.title = "Original saved title"; article.isRead = true; article.capturedAt = Date(timeIntervalSince1970: 1_000)
        let folder = ReadingQueueFiles.articleURL(profileID: article.profileID, articleID: article.id, in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ReadingArticleCodec.encode(article).write(to: folder.appendingPathComponent("article.json"))
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let repository = try ReadingQueueStore(profileID: article.profileID, directory: root, scanCheckpoint: { gate.wait() })
        let loader = CountingReadingImages()
        XCTAssertTrue(repository.loading)
        var duplicate = false
        let pending = Task { try await ReadingQueueCapture.capture(tab: tab, in: store, repository: repository, images: loader, onAlreadySaved: { duplicate = true }) }
        await Task.yield(); gate.signal()
        let saved = try await pending.value, calls = await loader.calls
        XCTAssertTrue(duplicate); XCTAssertEqual(saved, article); XCTAssertEqual(calls, 0)
        XCTAssertEqual(repository.articles.count, 1)
    }
    func testPicturesAreAskedForInReadingOrder() async throws {
        TestEnvironment.prepare(); NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try CompatibilityServer(); defer { server.stop() }
        let prose = "<p>" + String(repeating: "Readable live article words. ", count: 100) + "</p>"
        server.pages["/pictures"] = "<title>Pictures</title><article><img src='/1.png'>\(prose)<figure><img src='/2.png'><img src='/3.png'></figure>\(prose)<img src='/4.png'></article>"
        try await compatibilityWait { server.port != nil }
        let url = try server.url("/pictures"), store = TabStore(profileID: ProfileManager.defaultID)
        store.newTab(url); let tab = try XCTUnwrap(store.active)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        try await compatibilityWait { !tab.web.isLoading && tab.web.url == url }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ReadingQueueStore(profileID: tab.profileID, directory: root)
        let loader = CountingReadingImages()
        _ = try await ReadingQueueCapture.capture(tab: tab, in: store, repository: repository, images: loader)
        let asked = await loader.asked
        XCTAssertEqual(asked.map(\.lastPathComponent), ["1.png", "2.png", "3.png", "4.png"])
    }
    func testACopyKeepsListNumbersMergedCellsAndFormulas() async throws {
        TestEnvironment.prepare(); NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try CompatibilityServer(); defer { server.stop() }
        server.pages["/formula"] = "<title>Formula</title><article><p>" + String(repeating: "Readable live article words. ", count: 100) + """
            </p><ol start=4><li>The fourth step</li></ol>
            <table><caption>Results</caption><tr><th colspan=2>Both</th></tr><tr><td>One</td><td>Two</td></tr></table>
            <p>Energy is <math><msup><mi>c</mi><mn>2</mn></msup></math> here.</p></article>
            """
        try await compatibilityWait { server.port != nil }
        let url = try server.url("/formula"), store = TabStore(profileID: ProfileManager.defaultID)
        store.newTab(url); let tab = try XCTUnwrap(store.active)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        try await compatibilityWait { !tab.web.isLoading && tab.web.url == url }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ReadingQueueStore(profileID: tab.profileID, directory: root)
        let saved = try await ReadingQueueCapture.capture(tab: tab, in: store, repository: repository, images: CountingReadingImages())
        let read = try ReadingArticleCodec.decode(ReadingArticleCodec.encode(saved), profileID: saved.profileID, articleID: saved.id)
        let html = SavedReaderDocument.html(article: read)
        for part in ["<ol start=\"4\">", "<th colspan=\"2\">", "<caption>Results</caption>", "<math><msup><mi>c</mi><mn>2</mn></msup></math>"] {
            XCTAssertTrue(html.contains(part), part)
        }
        // What an earlier version reads of it: only elements and attributes it knows.
        var stack = saved.nodes
        while let node = stack.popLast() {
            XCTAssertTrue(node.x != nil || ReadingArticleCodec.tags.contains(node.e ?? ""))
            XCTAssertTrue(node.a == nil || node.e == "a" || node.e == "img")
            stack += node.c ?? []
        }
    }
    func testALinkThatLeadsNowhereDoesNotKeepAnArticleFromBeingSaved() async throws {
        TestEnvironment.prepare(); NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try CompatibilityServer(); defer { server.stop() }
        server.pages["/links"] = "<title>Links</title><article><p>" + String(repeating: "Readable live article words. ", count: 100) + """
            </p><p><a href="http://">Forgotten</a>, <a href="https://name:word@docs.test/">signed in</a> and <a href="https://docs.test/">whole</a>.</p></article>
            """
        try await compatibilityWait { server.port != nil }
        let url = try server.url("/links"), store = TabStore(profileID: ProfileManager.defaultID)
        store.newTab(url); let tab = try XCTUnwrap(store.active)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        try await compatibilityWait { !tab.web.isLoading && tab.web.url == url }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ReadingQueueStore(profileID: tab.profileID, directory: root)
        let saved = try await ReadingQueueCapture.capture(tab: tab, in: store, repository: repository, images: CountingReadingImages())
        var links: [String] = [], stack = saved.nodes
        while let node = stack.popLast() {
            if let link = node.a?["href"] { links.append(link) }
            stack += node.c ?? []
        }
        XCTAssertEqual(links, ["https://docs.test/"])
        XCTAssertTrue(ReadingArticleCodec.plainText(saved).contains("Forgotten, signed in and whole."))
    }
    func testSameURLDocumentChangeCancelsPublication() async throws {
        TestEnvironment.prepare()
        NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try CompatibilityServer()
        defer { server.stop() }
        server.pages["/article"] = "<title>Article</title><article><h1>Article</h1><p>" + String(repeating: "An offline article has readable words and thoughtful sentences. ", count: 100) + "</p></article>"
        try await compatibilityWait { server.port != nil }
        let store = TabStore(profileID: ProfileManager.defaultID)
        store.newTab(try server.url("/article"))
        let tab = try XCTUnwrap(store.active)
        defer { store.tabs.forEach { $0.tearDown() }; TabStore.all.removeAll { $0 === store } }
        try await compatibilityWait { !tab.web.isLoading && tab.web.url?.path == "/article" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ReadingQueueStore(profileID: tab.profileID, directory: root)
        let loader = HeldReadingImages()
        let pending = Task { try await ReadingQueueCapture.capture(tab: tab, in: store, repository: repository, images: loader) }
        try await compatibilityWait { await loader.started }
        tab.readingDocumentGeneration = UUID()
        await loader.resume()
        do { _ = try await pending.value; XCTFail("A changed document must not save") }
        catch { XCTAssertTrue(error is ReadingQueueFailure) }
        XCTAssertTrue(repository.articles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}

final class ReadingQueueImageTests: XCTestCase {
    func testRejectsActiveAndOversizedRasterInputs() throws {
        XCTAssertNil(ReadingQueueImages.raster(Data("<svg onload='bad()'/>".utf8)))
        XCTAssertNil(ReadingQueueImages.raster(Data(repeating: 0, count: ReadingArticleCodec.imageLimit + 1)))
        XCTAssertFalse(ReadingQueueImages.allowedRedirect(URL(string: "file:///etc/passwd")!, count: 1))
        XCTAssertFalse(ReadingQueueImages.allowedRedirect(URL(string: "https://example.test")!, count: 6))
        XCTAssertTrue(ReadingQueueImages.allowedRedirect(URL(string: "https://example.test")!, count: 5))
    }
    func testImagesStayOnThePagesSecurityLevelAndOffTheLocalNetwork() {
        let page = URL(string: "https://news.example/story")!, url = { URL(string: $0)! }
        XCTAssertEqual(ReadingQueueImages.fetchable(url("http://cdn.example/a.png"), article: page), url("https://cdn.example/a.png"))
        XCTAssertNil(ReadingQueueImages.fetchable(url("http://192.168.1.1/admin.png"), article: page))
        XCTAssertNil(ReadingQueueImages.fetchable(url("https://localhost/a.png"), article: page))
        for host in ["0.0.0.0", "localhost.", "[::ffff:127.0.0.1]"] {
            XCTAssertNil(ReadingQueueImages.fetchable(url("https://\(host)/a.png"), article: page), host)
        }
        XCTAssertEqual(ReadingQueueImages.fetchable(url("http://nas.local/a.png"), article: url("http://nas.local/post")),
                       url("http://nas.local/a.png"), "a page on the LAN keeps its own images")
        XCTAssertFalse(ReadingQueueImages.allowedRedirect(url("http://cdn.example/a.png"), from: url("https://cdn.example/b.png"), count: 1))
        XCTAssertFalse(ReadingQueueImages.allowedRedirect(url("https://10.0.0.2/a.png"), from: url("https://cdn.example/b.png"), count: 1))
        XCTAssertTrue(ReadingQueueImages.allowedRedirect(url("https://img.example/a.png"), from: url("https://cdn.example/b.png"), count: 1))
    }
    func testRotatedPhotosAreSavedUpright() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let raster = try XCTUnwrap(ReadingQueueImages.raster(data as Data))
        XCTAssertEqual([raster.resource.pixelWidth, raster.resource.pixelHeight], [20, 40])
        XCTAssertTrue(raster.resource.name.hasSuffix(".jpg"), "a photo saved as a PNG is soon over the limits")
        XCTAssertEqual(CGImageSourceCreateWithData(raster.data as CFData, nil).flatMap { CGImageSourceGetType($0) } as String?, "public.jpeg")
    }
    func testRasterRoundTrip() throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let raster = try XCTUnwrap(ReadingQueueImages.raster(png))
        XCTAssertEqual(raster.resource.pixelWidth, 1)
        XCTAssertEqual(raster.resource.pixelHeight, 1)
        XCTAssertEqual(ReadingArticleCodec.digest(raster.data), raster.resource.digest)
    }
}
