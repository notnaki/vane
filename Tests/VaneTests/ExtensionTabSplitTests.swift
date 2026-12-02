import AppKit
import WebKit
import XCTest
@testable import vane

/// `tabs.createSplit` and `tabs.unsplit` over Vane's own Split View.
@MainActor final class ExtensionTabSplitTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var window: NSWindow?

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-tab-split-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Split Fixture","version":"1.0","permissions":["tabs"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data().write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        for store in TabStore.all.filter({ $0.profileID == profile }) {
            store.window = nil
            store.everyTab.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        window?.close()
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ script: String, in page: WKWebView) async throws -> String? {
        try await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    func testAnExtensionSplitsTwoAdjacentTabsAndUnsplitsThem() async throws {
        let store = TabStore(isPrivate: false, profileID: profile, session: [])
        let window = NSWindow(contentRect: NSRect(x: 120, y: 150, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        self.window = window
        let a = store.newBlankTab(), b = store.newBlankTab(), c = store.newBlankTab()
        let shown = store.current

        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        defer { page.stopLoading() }

        func index(_ tab: Tab) throws -> Int { try XCTUnwrap(store.accessibleTabs.firstIndex { $0 === tab }) }
        let (ia, ib, ic) = (try index(a), try index(b), try index(c))
        let answers = try await run("""
            const ids = (await chrome.tabs.query({})).sort((x, y) => x.index - y.index).map(tab => tab.id);
            const failure = promise => promise.then(value => 'resolved:' + value, error => error.message);
            const made = await chrome.tabs.createSplit([ids[\(ia)], ids[\(ib)]]);
            return [typeof made, chrome.tabs.SPLIT_VIEW_ID_NONE,
                    await failure(chrome.tabs.createSplit([ids[\(ib)], ids[\(ic)]])),
                    await failure(chrome.tabs.createSplit([ids[\(ia)], ids[\(ic)]])),
                    await failure(chrome.tabs.createSplit([ids[\(ia)]])),
                    made].join('|');
            """, in: page)
        let parts = try XCTUnwrap(answers).split(separator: "|").map(String.init)
        XCTAssertEqual(Array(parts.prefix(5)), [
            "number", "-1", "Tabs must not already be in a split view.", "Tabs must be adjacent.",
            "tabIds must be an array of exactly two tab IDs."
        ])
        XCTAssertEqual(store.splits.map(\.tabs), [[a.id, b.id]])
        XCTAssertEqual(store.current, shown, "Splitting does not move focus")
        XCTAssertEqual(store.tabs.count, 3, "Bridge requests never become tabs")

        let id = try XCTUnwrap(parts.last)
        // The user remakes it with another tab: that split is theirs, not the extension's to undo.
        store.separateSplit(try XCTUnwrap(store.splits.first))
        store.splits = [try XCTUnwrap(Split(tabs: [a.id, c.id]))]
        let theirs = try await run("return await chrome.tabs.unsplit(\(id)).then(() => 'resolved', error => error.message)", in: page)
        XCTAssertEqual(theirs, "No split view with id: \(id).")
        XCTAssertEqual(store.splits.map(\.tabs), [[a.id, c.id]])
        store.splits = []

        let madeAgain = try await run("""
            const ids = (await chrome.tabs.query({})).sort((x, y) => x.index - y.index).map(tab => tab.id);
            return String(await chrome.tabs.createSplit([ids[\(ib)], ids[\(ia)]]));
            """, in: page)
        let again = try XCTUnwrap(madeAgain)
        XCTAssertEqual(store.splits.map(\.tabs), [[a.id, b.id]], "Panes take the strip's order")
        let unsplit = try await run("""
            await chrome.tabs.unsplit(\(again));
            return await chrome.tabs.unsplit(\(again)).then(() => 'resolved', error => error.message);
            """, in: page)
        XCTAssertEqual(unsplit, "No split view with id: \(again).")
        XCTAssertTrue(store.splits.isEmpty)
        XCTAssertEqual(store.tabs.count, 3, "Unsplitting closes nothing")
    }
}
