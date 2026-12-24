import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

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

    func testOnlyExplicitReorderEmitsMoved() {
        let old = ["a": ["parentId": "p", "index": 0], "b": ["parentId": "p", "index": 1]] as [String: [String: Any]]
        let updated = ["a": ["parentId": "p", "index": 1], "b": ["parentId": "p", "index": 0]] as [String: [String: Any]]
        let events = ExtensionBookmarksAPI.events(from: old, to: updated, reordered: "b")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?[0] as? String, "onMoved")
        XCTAssertEqual(events.first?[1] as? String, "b")
    }

    func testRemovingAFolderIsOneEventWithItsContents() throws {
        let old: [String: [String: Any]] = [
            "F": ["id": "F", "parentId": "2", "index": 0, "title": "Folder"],
            "G": ["id": "G", "parentId": "F", "index": 1, "title": "Inner"],
            "3": ["id": "3", "parentId": "F", "index": 0, "title": "A", "url": "https://a.example/"],
            "4": ["id": "4", "parentId": "G", "index": 0, "title": "B", "url": "https://b.example/"]
        ]
        let events = ExtensionBookmarksAPI.events(from: old, to: [:])
        XCTAssertEqual(events.map { "\($0[0]):\($0[1])" }, ["onRemoved:F"])
        let node = try XCTUnwrap((events.first?[2] as? [String: Any])?["node"] as? [String: Any])
        let children = try XCTUnwrap(node["children"] as? [[String: Any]])
        XCTAssertEqual(children.map { $0["id"] as? String }, ["3", "G"])
        XCTAssertEqual((children[1]["children"] as? [[String: Any]])?.map { $0["id"] as? String }, ["4"])
        XCTAssertNil(children[0]["children"], "A page is no folder")
    }

    func testURLsAreComparedAsChromeWritesThem() {
        for (raw, wanted) in [("HTTPS://Example.COM", "https://example.com/"), ("https://example.com?Q=A", "https://example.com/?Q=A"),
                              ("https://example.com/Path%20A#F", "https://example.com/Path%20A#F"), ("http://User@Host.test:8080/x", "http://User@host.test:8080/x"),
                              ("https://xn--bcher-kva.example/", "https://xn--bcher-kva.example/"), ("about:blank", "about:blank")] {
            XCTAssertEqual(ExtensionHistoryAPI.normalized(raw), wanted)
        }
    }

    private func scratchStore() throws -> Store {
        TestEnvironment.prepare()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vane-extension-browsing-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return Store(path: directory.appendingPathComponent("vane.db").path)
    }

    func testBookmarksMoveAndSearchAsInChrome() async throws {
        let profile = UUID(), bookmarks = ExtensionBookmarks(store: try scratchStore(), profileID: profile)
        defer { UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey("extensionBookmarkTree", profile)) }
        var ids: [String] = []
        for name in ["a", "b", "c", "d"] {
            let node = try await bookmarks.answer("create", ["title": name, "url": "HTTPS://\(name).Example"]) as? [String: Any]
            XCTAssertEqual(node?["url"] as? String, "https://\(name).example/")
            ids.append(try XCTUnwrap(node?["id"] as? String))
        }
        func order() async throws -> [String] {
            (try await bookmarks.answer("children", ["id": "2"]) as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
        }
        // The index counts the list with the node still in it: 2 is before "c".
        let moved = try await bookmarks.answer("move", ["id": ids[0], "index": 2]) as? [String: Any]
        XCTAssertEqual(moved?["index"] as? Int, 1)
        var now = try await order()
        XCTAssertEqual(now, ["b", "a", "c", "d"])
        _ = try await bookmarks.answer("move", ["id": ids[0], "index": 4])
        now = try await order()
        XCTAssertEqual(now, ["b", "c", "d", "a"])
        _ = try await bookmarks.answer("move", ["id": ids[0], "index": 1])
        now = try await order()
        XCTAssertEqual(now, ["b", "a", "c", "d"])
        for url in ["https://a.example", "https://A.example/"] {
            let found = try await bookmarks.answer("search", ["url": url]) as? [[String: Any]]
            XCTAssertEqual(found?.map { $0["title"] as? String }, ["a"], url)
        }
    }

    func testHistoryFindsAndDeletesAURLHoweverItIsWritten() async throws {
        let store = try scratchStore(), history = ExtensionHistory(store: store)
        XCTAssertTrue(store.record(try XCTUnwrap(URL(string: "https://example.com/")), title: "Example"))
        let visits = try await history.answer("visits", ["url": "HTTPS://Example.com"]) as? [Any]
        XCTAssertEqual(visits?.count, 1)
        // Read off the main thread, and still sees what was just written.
        let found = try await history.answer("search", ["text": "exam", "startTime": 0]) as? [[String: Any]]
        XCTAssertEqual(found?.map { $0["url"] as? String }, ["https://example.com/"])
        let top = await store.mostVisited(limit: 20)
        XCTAssertEqual(top.map(\.url), ["https://example.com/"])
        _ = try await history.answer("deleteUrl", ["url": "https://example.com"])
        XCTAssertTrue(store.history(limit: 5).isEmpty)
    }

    func testOnlyAWriteToBookmarksIsTheirChange() throws {
        let store = try scratchStore(), url = try XCTUnwrap(URL(string: "https://example.com/"))
        nonisolated(unsafe) var changes = 0
        let observer = NotificationCenter.default.addObserver(forName: Store.bookmarksChanged, object: store, queue: nil) { _ in changes += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertTrue(store.record(url, title: "Example"))
        XCTAssertTrue(store.retitle(url, title: "Example 2"))
        XCTAssertEqual(changes, 0, "browsing rereads no bookmarks")
        XCTAssertEqual(store.addBookmarks([(url, "Example")], to: nil), 1)
        XCTAssertEqual(changes, 1)
        XCTAssertNotNil(store.createBookmarkFolder(named: "Folder"))
        XCTAssertEqual(changes, 2)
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
        XCTAssertEqual(ExtensionPageCaptureAPI.mainResourceURL(data), URL(string: "https://example.com/"))
        XCTAssertNil(ExtensionPageCaptureAPI.mainResourceURL(Data("not a plist".utf8)))
    }
}
