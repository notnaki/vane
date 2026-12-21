import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// WebKit keeps a content script's `runtime.onMessage` listener, and through it the whole
/// page, after the tab moves on. Claude in Chrome's indicator does this on every site, which
/// grew one GitHub tab past 4 GB. Vane's content-script prelude drops the listeners with the page.
@MainActor final class ExtensionContentScriptLeakTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-content-leak-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            {"manifest_version": 3, "name": "Content Leak Fixture", "version": "1.0", "permissions": ["storage"],
             "host_permissions": ["https://example.test/*"], "background": {"service_worker": "worker.js"},
             "content_scripts": [{"matches": ["https://example.test/*"], "js": ["content.js"]}]}
            """.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("chrome.runtime.onMessage.addListener(() => {});".utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("""
            chrome.runtime.onMessage.addListener(() => {});
            chrome.runtime.onConnect.addListener(() => {});
            chrome.storage.onChanged.addListener(() => {});
            document.title += ' ran';
            """.utf8).write(to: folder.appendingPathComponent("content.js"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    func testLeftPagesAreFreed() async throws {
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        let store = TabStore(profileID: profile, session: [])
        let window = NSWindow(contentRect: NSRect(x: -12_000, y: -12_000, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        var failure: (any Error)?
        do {
            let host = ExtensionHost.host(for: profile)
            _ = try await host.load(folder, installing: true) { _ in true }
            let tab = store.newBlankTab()
            window.contentView = tab.web
            window.orderBack(nil)
            host.sync()
            let pages = 8
            // Large pages, as WebKit keeps small ones in its back-forward cache.
            let body = String(repeating: "<div>A page the tab has moved on from</div>", count: 60_000)
            for page in 0..<pages {
                tab.web.loadHTMLString("<title>p\(page)</title><body>\(body)</body>", baseURL: URL(string: "https://example.test/p\(page)"))
                // The content script marks the title, so it ran, or nothing here is tested.
                try await wait("page \(page)") { tab.web.title == "p\(page) ran" }
                try await Task.sleep(for: .milliseconds(800))
            }
            try await Task.sleep(for: .milliseconds(500))
            let collect = NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting")
            guard tab.web.configuration.processPool.responds(to: collect) else { throw XCTSkip("No JavaScript collection to wait for") }
            tab.web.configuration.processPool.perform(collect)
            try await Task.sleep(for: .seconds(2))
            let pid = try XCTUnwrap(tab.web.value(forKey: "_webProcessIdentifier") as? Int32)
            let documents = try Self.documentCount(pid)
            // The shown page and at most one not yet torn down.
            XCTAssertGreaterThanOrEqual(documents, 1, "heap listed no documents, so it counted nothing")
            XCTAssertLessThanOrEqual(documents, 2, "\(documents) documents alive after \(pages) pages")
            store.everyTab.forEach { $0.tearDown() }
        } catch { failure = error }
        window.close()
        do { try await loop.close() }
        catch { if failure == nil { failure = error } else { XCTFail("AppKit cleanup also failed: \(error)") } }
        if let failure { throw failure }
    }

    /// `WebCore::HTMLDocument`s in the web process, from `heap`'s class census.
    private static func documentCount(_ pid: Int32) throws -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/heap")
        process.arguments = ["\(pid)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard output.contains("All zones") else { throw XCTSkip("heap cannot read the web process here") }
        let line = output.split(separator: "\n").first { $0.contains("WebCore::HTMLDocument ") }
        return line.flatMap { Int($0.split(separator: " ").first ?? "") } ?? 0
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done() {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
