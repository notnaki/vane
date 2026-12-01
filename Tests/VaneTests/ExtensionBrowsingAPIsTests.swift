import AppKit
import WebKit
import XCTest
@testable import vane

/// The pure parts of Vane's bookmarks, history, sessions, browsingData and pageCapture APIs.
@MainActor final class ExtensionBrowsingAPIsUnitTests: XCTestCase {
    func testBookmarkIdsSkipChromesFixedFolders() {
        XCTAssertEqual(ExtensionBookmarksAPI.id(1), "3")
        XCTAssertEqual(ExtensionBookmarksAPI.row("3"), 1)
        for fixed in ["0", "1", "2", "-1", "abc", "6F9619FF-8B86-D011-B42D-00C04FC964FF"] { XCTAssertNil(ExtensionBookmarksAPI.row(fixed), fixed) }
    }

    func testBookmarkChangesReadAsChromesEvents() {
        let old: [String: [String: Any]] = [
            "3": ["id": "3", "parentId": "2", "index": 1, "title": "A", "url": "https://a.example/"],
            "4": ["id": "4", "parentId": "2", "index": 2, "title": "B", "url": "https://b.example/"],
            "5": ["id": "5", "parentId": "2", "index": 3, "title": "C", "url": "https://c.example/"]
        ]
        var new = old
        new["3"] = nil
        new["4"]?["parentId"] = "F"
        new["4"]?["index"] = 0
        new["5"]?["title"] = "C2"
        new["5"]?["index"] = 2
        new["6"] = ["id": "6", "parentId": "2", "index": 3, "title": "D", "url": "https://d.example/"]
        let events = ExtensionBookmarksAPI.events(from: old, to: new).map { "\($0[0]):\($0[1])" }
        XCTAssertEqual(events, ["onRemoved:3", "onMoved:4", "onChanged:5", "onCreated:6"])
        XCTAssertTrue(ExtensionBookmarksAPI.events(from: new, to: new).isEmpty, "An index shifted by others is no move")
    }

    func testOriginsMatchWebKitsSiteRecords() {
        XCTAssertTrue(ExtensionBrowsingDataAPI.matches("example.com", host: "example.com"))
        XCTAssertTrue(ExtensionBrowsingDataAPI.matches("example.com", host: "WWW.Example.com"))
        XCTAssertFalse(ExtensionBrowsingDataAPI.matches("example.com", host: "badexample.com"))
        XCTAssertFalse(ExtensionBrowsingDataAPI.matches("www.example.com", host: "example.com"))
    }

    func testRemovingSiteDataSparesExtensionPages() {
        let hosts: Set<String> = ["abcdefghijklmnopabcdefghijklmnop"]
        func removes(_ record: String, origins: [String]? = nil, excluded: [String]? = nil) -> Bool {
            ExtensionBrowsingDataAPI.removes(record, extensionHosts: hosts, origins: origins, excluded: excluded)
        }
        XCTAssertFalse(removes("ABCDEFGHIJKLMNOPABCDEFGHIJKLMNOP"))
        XCTAssertFalse(removes("abcdefghijklmnopabcdefghijklmnop", excluded: ["example.com"]))
        XCTAssertTrue(removes("example.com"))
        XCTAssertFalse(removes("example.com", excluded: ["www.example.com"]))
        XCTAssertTrue(removes("example.com", origins: ["example.com"]))
        XCTAssertFalse(removes("other.com", origins: ["example.com"]))
    }

    func testAClosedTabsPageShowsOnlyWithAccess() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/"))
        let hidden = ExtensionSessionsAPI.session(id: 7, url: url, title: "Example", closed: Date(timeIntervalSince1970: 100), showsPage: false)
        let tab = try XCTUnwrap(hidden["tab"] as? [String: Any])
        XCTAssertEqual(tab["sessionId"] as? String, "7")
        XCTAssertNil(tab["url"]); XCTAssertNil(tab["title"])
        XCTAssertEqual(hidden["lastModified"] as? Int, 100)
        let shown = try XCTUnwrap(ExtensionSessionsAPI.session(id: 7, url: url, title: "Example", closed: .now, showsPage: true)["tab"] as? [String: Any])
        XCTAssertEqual(shown["url"] as? String, url.absoluteString)
    }

    func testAWebArchiveBecomesMHTML() throws {
        func resource(_ url: String, _ type: String, _ body: String) -> [String: Any] {
            ["WebResourceURL": url, "WebResourceMIMEType": type, "WebResourceData": Data(body.utf8), "WebResourceTextEncodingName": "UTF-8"]
        }
        let archive: [String: Any] = [
            "WebMainResource": resource("https://example.com/", "text/html", "<p>Hello</p>"),
            "WebSubresources": [resource("https://example.com/style.css", "text/css", "p{}"), resource("https://example.com/style.css", "text/css", "p{}")],
            "WebSubframeArchives": [["WebMainResource": resource("https://example.com/frame\r\nX-Injected: 1", "text/html", "<p>Frame</p>")]]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)
        let mhtml = String(decoding: try ExtensionPageCaptureAPI.mhtml(data, title: "Héllo", date: Date(timeIntervalSince1970: 0), boundary: "B"), as: UTF8.self)
        XCTAssertTrue(mhtml.hasPrefix("From: <Saved by Vane>\r\nSnapshot-Content-Location: https://example.com/\r\n"), mhtml)
        XCTAssertTrue(mhtml.contains("Subject: =?utf-8?B?\(Data("Héllo".utf8).base64EncodedString())?=\r\n"))
        XCTAssertTrue(mhtml.contains("Content-Type: multipart/related;\r\n\ttype=\"text/html\";\r\n\tboundary=\"B\"\r\n\r\n--B\r\n"))
        XCTAssertEqual(mhtml.components(separatedBy: "--B\r\n").count - 1, 3, "Main page, one stylesheet (once) and the frame")
        XCTAssertTrue(mhtml.contains("Content-Type: text/html;charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\nContent-Location: https://example.com/\r\n\r\n"
                                     + Data("<p>Hello</p>".utf8).base64EncodedString()))
        XCTAssertTrue(mhtml.contains("Content-Location: https://example.com/frameX-Injected: 1\r\n"), "No header comes from the page")
        XCTAssertTrue(mhtml.hasSuffix("--B--\r\n"))
        XCTAssertThrowsError(try ExtensionPageCaptureAPI.mhtml(Data("not a plist".utf8), title: "", date: .now))
    }

    func testWebKitsOwnArchiveConverts() async throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        web.loadHTMLString("<title>Saved</title><p>Archived body</p>", baseURL: URL(string: "https://example.com/page"))
        let deadline = ContinuousClock.now + .seconds(15)
        while web.isLoading || web.title != "Saved" {
            guard ContinuousClock.now < deadline else { return XCTFail("The page never loaded") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let archive = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, any Error>) in
            web.createWebArchiveData { done.resume(with: $0) }
        }
        let mhtml = String(decoding: try ExtensionPageCaptureAPI.mhtml(archive, title: "Saved", date: .now, boundary: "B"), as: UTF8.self)
        XCTAssertTrue(mhtml.contains("Content-Location: https://example.com/page\r\n"), mhtml)
        let body = try XCTUnwrap(mhtml.components(separatedBy: "Content-Location: https://example.com/page\r\n\r\n").last?
            .components(separatedBy: "\r\n\r\n").first)
        let html = String(decoding: try XCTUnwrap(Data(base64Encoded: body, options: .ignoreUnknownCharacters)), as: UTF8.self)
        XCTAssertTrue(html.contains("Archived body"), html)
    }
}

/// The APIs end to end: a synthetic MV3 extension page reads and changes a scratch profile.
@MainActor final class ExtensionBrowsingAPIsTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-browsing-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Browsing Fixture", "version": "1.0",
                                       "permissions": ["bookmarks", "history", "topSites", "sessions", "browsingData", "search", "pageCapture"],
                                       "background": ["service_worker": "worker.js"]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("chrome.bookmarks.onCreated.addListener(() => {});".utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        Store.forget(profile)
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ script: String, in page: WKWebView) async throws -> String? {
        try await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    func testAnExtensionUsesTheProfilesBookmarksHistoryAndData() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        let notes = host.entries.first?.compatibility ?? []
        XCTAssertTrue(notes.contains { $0.hasPrefix("bookmarks: Vane keeps one level") }, "\(notes)")
        XCTAssertFalse(notes.contains(where: ExtensionDiagnostics.isUnsupported), "\(notes)")
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        defer { page.stopLoading() }
        let store = Store.store(for: profile)

        _ = try await run("""
            window.events = [];
            for (const name of ['onCreated', 'onRemoved', 'onChanged', 'onMoved'])
              chrome.bookmarks[name].addListener(id => events.push(name + ':' + id));
            chrome.history.onVisited.addListener(item => events.push('visited:' + item.url));
            chrome.history.onVisitRemoved.addListener(removed => events.push('removed:' + removed.allHistory + ':' + removed.urls.join(' ')));
            window.failure = promise => promise.then(() => 'resolved', error => error.message);
            return 'ok';
            """, in: page)
        // Each namespace's first watch call is its baseline; let it reach the host.
        try await Task.sleep(for: .seconds(1))
        let events = { try await self.run("return events.join(',')", in: page) ?? "" }

        // The fixed tree, then a page and a folder under Other bookmarks.
        let tree = try await run("""
            const [root] = await chrome.bookmarks.getTree();
            return root.id + '|' + root.children.map(node => node.id + ':' + node.title + ':' + node.children.length).join(',');
            """, in: page)
        XCTAssertEqual(tree, "0|1:Bookmarks bar:0,2:Other bookmarks:0")
        let made = try await run("""
            window.mark = await chrome.bookmarks.create({title: 'Example', url: 'https://example.com/'});
            window.folder = await chrome.bookmarks.create({title: 'Reading'});
            await chrome.bookmarks.move(mark.id, {parentId: folder.id});
            await chrome.bookmarks.update(mark.id, {title: 'Renamed'});
            const [moved] = await chrome.bookmarks.get(mark.id);
            const children = await chrome.bookmarks.getChildren(folder.id);
            const found = await chrome.bookmarks.search('renamed');
            const recent = await chrome.bookmarks.getRecent(5);
            return [mark.parentId, folder.parentId, moved.parentId === folder.id, moved.title, children.length, found.length, recent[0].url].join('|');
            """, in: page)
        XCTAssertEqual(made, "2|2|true|Renamed|1|1|https://example.com/")
        let saved = try XCTUnwrap(store.managedBookmarks().first)
        XCTAssertEqual(saved.title, "Renamed")
        XCTAssertEqual(saved.folderID, store.bookmarkFolders().first { $0.name == "Reading" }?.id)

        let refusals = try await run("""
            return [await failure(chrome.bookmarks.create({parentId: '1', title: 'Bar', url: 'https://bar.example/'})),
                    await failure(chrome.bookmarks.create({parentId: folder.id, title: 'Nested'})),
                    await failure(chrome.bookmarks.create({url: 'https://example.com/'})),
                    await failure(chrome.bookmarks.create({url: 'javascript:alert(1)'})),
                    await failure(chrome.bookmarks.remove(folder.id)),
                    await failure(chrome.bookmarks.update('2', {title: 'Mine'})),
                    await failure(chrome.bookmarks.get('999999'))].join('|');
            """, in: page)
        XCTAssertEqual(refusals, #"Vane has no bookmarks bar. Use Other bookmarks (id "2").|Vane's bookmark folders cannot hold other folders.|That URL is already bookmarked.|Vane bookmarks web addresses only.|Can't remove non-empty folder (use recursive to force).|Can't modify the root bookmark folders.|Can't find bookmark for id."#)
        _ = try await run("await chrome.bookmarks.removeTree(folder.id); return 'gone'", in: page)
        XCTAssertTrue(store.managedBookmarks().isEmpty)
        XCTAssertTrue(store.bookmarkFolders().isEmpty)
        let ids = try await run("return mark.id + ',' + folder.id", in: page)?.split(separator: ",").map(String.init) ?? []
        try await wait("bookmark events") {
            let heard = try await events()
            return ["onCreated:\(ids[0])", "onCreated:\(ids[1])", "onMoved:\(ids[0])", "onChanged:\(ids[0])",
                    "onRemoved:\(ids[0])", "onRemoved:\(ids[1])"].allSatisfy(heard.contains)
        }

        // History: two visits to one page, its events, and its removal.
        let history = try await run("""
            await chrome.history.addUrl({url: 'https://example.com/a'});
            await chrome.history.addUrl({url: 'https://example.com/a'});
            const [item] = await chrome.history.search({text: 'example', startTime: 0});
            const visits = await chrome.history.getVisits({url: 'https://example.com/a'});
            const top = await chrome.topSites.get();
            return [item.url, item.visitCount, visits.length, visits[0].transition, top[0].url,
                    await failure(chrome.history.addUrl({url: 'file:///etc/hosts'}))].join('|');
            """, in: page)
        XCTAssertEqual(history, "https://example.com/a|2|2|link|https://example.com/a|Vane keeps only web pages in history.")
        try await wait("visited event") { try await events().contains("visited:https://example.com/a") }
        _ = try await run("await chrome.history.deleteUrl({url: 'https://example.com/a'}); return 'deleted'", in: page)
        try await wait("removed event") { try await events().contains("removed:false:https://example.com/a") }
        XCTAssertTrue(store.history().isEmpty)

        // browsingData clears history; origins filter only website data.
        XCTAssertTrue(store.record(URL(string: "https://example.org/")!, title: "Org"))
        let cleared = try await run("""
            const settings = await chrome.browsingData.settings();
            await chrome.browsingData.removeHistory({since: 0});
            await chrome.browsingData.removeCookies({origins: ['https://example.org']});
            return [settings.dataToRemove.history, settings.dataRemovalPermitted.passwords,
                    await failure(chrome.browsingData.remove({origins: ['https://example.org']}, {history: true})),
                    await failure(chrome.browsingData.remove({origins: ['https://a.example'], excludeOrigins: ['https://b.example']}, {cookies: true}))].join('|');
            """, in: page)
        XCTAssertEqual(cleared, "true|false|At least one data type doesn't support filtering by origin.|Don't set both 'origins' and 'excludeOrigins' in RemovalOptions.")
        XCTAssertTrue(store.history().isEmpty)
        try await wait("history cleared event") { try await events().contains("removed:true:") }

        // Clearing site storage for all time spares the extension's own pages, as Chrome's
        // default `originTypes` (unprotectedWeb) does.
        let kept = try await run("""
            localStorage.setItem('kept', 'yes');
            await new Promise((resolve, reject) => {
                const open = indexedDB.open('kept', 1);
                open.onupgradeneeded = () => open.result.createObjectStore('s');
                open.onsuccess = () => { open.result.close(); resolve(); };
                open.onerror = () => reject(open.error);
            });
            await chrome.browsingData.remove({}, {localStorage: true, indexedDB: true});
            const databases = await indexedDB.databases();
            return [localStorage.getItem('kept'), databases.some(database => database.name === 'kept')].join('|');
            """, in: page)
        XCTAssertEqual(kept, "yes|true")

        // Nothing closed in this profile; search and pageCapture refuse what Chrome refuses.
        let rest = try await run("""
            return [JSON.stringify(await chrome.sessions.getRecentlyClosed()), JSON.stringify(await chrome.sessions.getDevices()),
                    await failure(chrome.sessions.restore()), chrome.sessions.MAX_SESSION_RESULTS,
                    await failure(chrome.search.query({text: ''})), await failure(chrome.search.query({text: 'a', tabId: 1, disposition: 'NEW_TAB'})),
                    (await failure(chrome.pageCapture.saveAsMHTML({tabId: 999999}))) !== 'resolved',
                    chrome.readingList === undefined, chrome.bookmarks.ROOT_NODE_ID].join('|');
            """, in: page)
        XCTAssertEqual(rest, "[]|[]|There are no recently closed sessions.|25|Empty text parameter.|Cannot set both 'disposition' and 'tabId'.|true|true|0")
    }
}
