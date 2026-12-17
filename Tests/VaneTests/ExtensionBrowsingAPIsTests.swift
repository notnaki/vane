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
}
