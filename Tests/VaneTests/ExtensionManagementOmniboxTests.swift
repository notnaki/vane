import AppKit
import WebKit
import XCTest
@testable import vane

/// Bundle C's stand-ins on their own: match rules, warnings and the omnibox's text.
@MainActor final class ExtensionChromiumExtrasAPITests: XCTestCase {
    private func matches(_ pattern: String, _ url: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: XCTUnwrap(ExtensionUserScriptsAPI.patternRegex(pattern)))
        return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
    }

    func testUserScriptMatchPatternsAreChromes() throws {
        XCTAssertTrue(try matches("https://*.example.com/*", "https://example.com/a"))
        XCTAssertTrue(try matches("https://*.example.com/*", "https://a.b.example.com:8443/x?y"))
        XCTAssertFalse(try matches("https://*.example.com/*", "https://evilexample.com/"))
        XCTAssertTrue(try matches("*://example.com/app*", "http://example.com/app/1"))
        XCTAssertFalse(try matches("*://example.com/app*", "ftp://example.com/app"))
        XCTAssertTrue(try matches("<all_urls>", "file:///tmp/a.html"))
        XCTAssertTrue(try matches("file:///tmp/*", "file:///tmp/a.html"))
        for invalid in ["example.com/*", "https://exa*mple.com/*", "chrome://x/*", "https://example.com", "file://host/*"] {
            XCTAssertNil(ExtensionUserScriptsAPI.patternRegex(invalid), invalid)
        }
        let glob = try NSRegularExpression(pattern: ExtensionUserScriptsAPI.globRegex("https://*.example.com/?.html"))
        let url = "https://a.example.com/1.html"
        XCTAssertNotNil(glob.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)))
        let two = "https://a.example.com/12.html"
        XCTAssertNil(glob.firstMatch(in: two, range: NSRange(two.startIndex..., in: two)))
    }

    func testAUserScriptRunsOnlyWithCodeAndGrantedSites() throws {
        let script: [String: Any] = ["id": "a", "matches": ["https://example.com/*"], "js": [["code": "window.ran = 1"], ["file": "x.js"]]]
        XCTAssertNil(ExtensionUserScriptsAPI.source(script, allowed: []), "no granted site, nothing runs")
        XCTAssertNil(ExtensionUserScriptsAPI.source(["id": "b", "js": [["file": "x.js"]]], allowed: [".*"]), "files are fetched first")
        let source = try XCTUnwrap(ExtensionUserScriptsAPI.source(script, allowed: ["^https://example\\.com/"]))
        XCTAssertTrue(source.hasSuffix("window.ran = 1\n}"), source)
        XCTAssertFalse(source.contains("x.js"), source)
        // Code that would close the guard's block and run everywhere never runs at all.
        let escape: [String: Any] = ["id": "c", "matches": ["https://example.com/*"], "js": [["code": "} window.evil = 1; {"]]]
        XCTAssertNil(ExtensionUserScriptsAPI.source(escape, allowed: [".*"]))
    }

    func testExecuteChecksTheOriginAsLocationSpellsIt() {
        let origin = { ExtensionUserScriptsAPI.origin(of: URL(string: $0)!) }
        XCTAssertEqual(origin("https://Example.COM:443/a?b"), "https://example.com")
        XCTAssertEqual(origin("http://example.com:8080/"), "http://example.com:8080")
        XCTAssertEqual(origin("http://[::1]:80/"), "http://[::1]")
        XCTAssertEqual(origin("about:blank"), "null")
        XCTAssertEqual(origin("file:///tmp/a.html"), "file://")
    }

    func testUserScriptsNeedMV3AndThePermission() {
        XCTAssertTrue(ExtensionUserScriptsAPI.declared(["manifest_version": 3, "permissions": ["userScripts"]]))
        XCTAssertTrue(ExtensionUserScriptsAPI.declared(["manifest_version": 3, "optional_permissions": ["userScripts"]]))
        XCTAssertFalse(ExtensionUserScriptsAPI.declared(["manifest_version": 2, "permissions": ["userScripts"]]))
        XCTAssertFalse(ExtensionUserScriptsAPI.declared(["manifest_version": 3]))
        XCTAssertEqual(ExtensionUserScriptsAPI.pageFlag(hosts: ["b", "a"]), #"if (["a","b"].includes(location.host)) "# + ExtensionUserScriptsAPI.flag)
    }

    func testPermissionWarningsReadAsVanesConsent() {
        XCTAssertEqual(ExtensionManagementAPI.warnings(["permissions": ["storage", "tabs"], "host_permissions": ["https://*.example.com/*"]]),
                       [ExtensionAccess.phrase("tabs"), "Read and change your data on all example.com sites"].filter { !$0.isEmpty })
        XCTAssertEqual(ExtensionManagementAPI.warnings(["permissions": ["storage"], "content_scripts": [["matches": ["<all_urls>"]]]]),
                       ["Read and change your data on all websites"])
        XCTAssertEqual(ExtensionManagementAPI.warnings(["permissions": ["alarms", "storage"]]), [])
        XCTAssertTrue(ExtensionManagementAPI.declared(["manifest_version": 3, "permissions": ["management"]]))
        XCTAssertFalse(ExtensionManagementAPI.declared(["manifest_version": 3, "optional_permissions": ["management"]]))
    }

    func testOmniboxKeywordsAndText() {
        XCTAssertEqual(ExtensionOmniboxAPI.keyword(["manifest_version": 3, "omnibox": ["keyword": "gh"]]), "gh")
        XCTAssertNil(ExtensionOmniboxAPI.keyword(["manifest_version": 2, "omnibox": ["keyword": "gh"]]))
        XCTAssertNil(ExtensionOmniboxAPI.keyword(["manifest_version": 3, "omnibox": ["keyword": "g h"]]))
        XCTAssertNil(ExtensionOmniboxAPI.keyword(["manifest_version": 3, "omnibox": [:]]))
        XCTAssertEqual(ExtensionOmniboxAPI.split("GH vane issues", keyword: "gh"), "vane issues")
        XCTAssertEqual(ExtensionOmniboxAPI.split("gh ", keyword: "gh"), "")
        XCTAssertNil(ExtensionOmniboxAPI.split("gh", keyword: "gh"))
        XCTAssertNil(ExtensionOmniboxAPI.split("ghx y", keyword: "gh"))
        XCTAssertEqual(ExtensionOmniboxAPI.plain("<match>a</match> &lt;b&gt; <dim>&amp;amp;</dim> <url>c</url>"), "a <b> &amp; c")
    }

    func testRequestsBelongToAnOrigin() {
        XCTAssertEqual(ExtensionExtrasState.origin(URL(string: "https://a.example.com:8443/x?y")), "https://a.example.com:8443")
        XCTAssertEqual(ExtensionExtrasState.origin(URL(string: "https://example.com/")), "https://example.com")
        XCTAssertNil(ExtensionExtrasState.origin(URL(string: "about:blank")))
        XCTAssertTrue(ExtensionExtrasAPI.handles("tabs.discard"))
        XCTAssertFalse(ExtensionExtrasAPI.handles("group"))
    }
}
