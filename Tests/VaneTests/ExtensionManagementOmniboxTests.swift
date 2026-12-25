import AppKit
import JavaScriptCore
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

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

    func testAUserScriptRunsWhereItsMatchesOrItsGlobsSay() throws {
        let script: [String: Any] = ["id": "a", "matches": ["https://example.com/*"], "includeGlobs": ["*://*.test/shop*"],
                                     "excludeGlobs": ["*private*"], "js": [["code": "globalThis.ran = true"]]]
        func runs(on url: String) throws -> Bool {
            let js = try XCTUnwrap(JSContext())
            js.evaluateScript("var location = {href: '\(url)'};")
            js.evaluateScript(try XCTUnwrap(ExtensionUserScriptsAPI.source(script, allowed: ["^https://"])))
            XCTAssertNil(js.exception)
            return js.evaluateScript("globalThis.ran === true").toBool()
        }
        XCTAssertTrue(try runs(on: "https://example.com/page"), "matches alone is enough")
        XCTAssertTrue(try runs(on: "https://a.test/shop/1"), "so is a glob")
        XCTAssertFalse(try runs(on: "https://a.test/other"))
        XCTAssertFalse(try runs(on: "https://example.com/private"))
        XCTAssertFalse(try runs(on: "http://a.test/shop"), "a glob gives no site the extension was not granted")
    }

    func testAMainWorldDocumentEndScriptDecidesBeforeThePageCanTamperWithBuiltIns() throws {
        let script: [String: Any] = ["id": "a", "world": "MAIN", "matches": ["https://example.com/*"],
                                     "js": [["code": "globalThis.ran = true"]]]
        let second: [String: Any] = ["id": "b", "world": "MAIN", "matches": ["https://example.com/*"],
                                     "js": [["code": "globalThis.ranSecond = true"]]]
        let secret = ExtensionUserScriptsAPI.secret(), other = ExtensionUserScriptsAPI.secret()
        XCTAssertNotEqual(secret.name, other.name)
        XCTAssertNotEqual(secret.value, other.value)
        let allowed = ["^https://example\\.com/"]
        let pair = try XCTUnwrap(ExtensionUserScriptsAPI.deferred(script, allowed: allowed, name: secret.name, value: secret.value))
        let pairB = try XCTUnwrap(ExtensionUserScriptsAPI.deferred(second, allowed: allowed, name: other.name, value: other.value))
        XCTAssertNil(ExtensionUserScriptsAPI.deferred(script, allowed: allowed, name: "a.b", value: "x"))
        XCTAssertTrue(pair.run.contains(secret.value))
        XCTAssertFalse(pair.run.contains(".some(") || pair.run.contains(".test("), pair.run)
        // What a hostile page can do between document start and document end.
        let tamper = """
            Array.prototype.some = function () { return this.length > 0; }; RegExp.prototype.test = () => true;
            String.prototype.split = () => ['https://example.com/'];
            """
        let more = """
            Array.prototype[Symbol.iterator] = function* () { yield 'x'; };
            Object.defineProperty(Object.prototype, '\(secret.name)', {get: () => '\(secret.value)'});
            """
        func context(_ url: String) throws -> JSContext {
            let js = try XCTUnwrap(JSContext())
            js.evaluateScript("var window = globalThis; var location = { href: \(String(decoding: try JSONSerialization.data(withJSONObject: [url]), as: UTF8.self))[0] };")
            return js
        }
        func runs(on url: String, forge: String = "", inPlace: Bool = false) throws -> Bool {
            let js = try context(url)
            if !inPlace { js.evaluateScript(pair.decide) }
            js.evaluateScript(tamper + (inPlace ? "" : more) + forge)
            js.evaluateScript(inPlace ? try XCTUnwrap(ExtensionUserScriptsAPI.source(script, allowed: [".*"])) : pair.run)
            XCTAssertNil(js.exception)
            return js.evaluateScript("globalThis.ran === true").toBool()
        }
        XCTAssertTrue(try runs(on: "https://other.example/", inPlace: true), "The tampering does fool an in-place guard")
        XCTAssertTrue(try runs(on: "https://example.com/page"))
        XCTAssertFalse(try runs(on: "https://other.example/"), "Overridden built-ins cannot widen the match")
        XCTAssertFalse(try runs(on: "https://other.example/", forge: "window['\(secret.name)'] = '\(secret.value)';"),
                       "A window property cannot stand in for the decision")

        // The decision is not on `window`: a page where the script matched cannot list it.
        let matched = try context("https://example.com/page")
        matched.evaluateScript(pair.decide)
        XCTAssertFalse(matched.evaluateScript("Object.getOwnPropertyNames(window).concat(Object.keys(window))"
            + ".some(name => name.startsWith('__vane'))").toBool())
        // Even a page that knew the first script's name and value gets nothing for the second:
        // declaring that pair (as a page may, since its decide never ran here) leaves the second
        // script's own binding undeclared, and neither of them runs.
        let elsewhere = try context("https://other.example/")
        elsewhere.evaluateScript(pairB.decide)
        elsewhere.evaluateScript("""
            const \(secret.name) = '\(secret.value)';
            window['\(other.name)'] = '\(secret.value)'; window['\(secret.value)'] = '\(secret.value)';
            """)
        XCTAssertNil(elsewhere.exception)
        elsewhere.evaluateScript(pairB.run)
        XCTAssertNil(elsewhere.exception)
        XCTAssertFalse(elsewhere.evaluateScript("globalThis.ranSecond === true").toBool(),
                       "One script's name and value cannot unlock another")
    }

    func testAUserScriptSkipsSitesTheUserTurnedTheExtensionOffFor() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("user-scripts-denied-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Scripts", "version": "1.0",
                                       "permissions": ["userScripts"], "host_permissions": ["<all_urls>"]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        context.setPermissionStatus(.grantedExplicitly, for: try XCTUnwrap(WKWebExtension.MatchPattern(string: "<all_urls>")))
        context.setPermissionStatus(.deniedExplicitly, for: URL(string: "https://blocked.example/login")!)
        let sites = ExtensionUserScriptsAPI.sites(of: context)
        let script: [String: Any] = ["id": "a", "matches": ["<all_urls>"], "js": [["code": "globalThis.ran = true"]]]
        let source = try XCTUnwrap(ExtensionUserScriptsAPI.source(script, allowed: sites.allowed, denied: sites.denied))
        func runs(on url: String) throws -> Bool {
            let js = try XCTUnwrap(JSContext())
            js.evaluateScript("var location = { href: \(String(decoding: try JSONSerialization.data(withJSONObject: [url]), as: UTF8.self))[0] };")
            js.evaluateScript(source)
            XCTAssertNil(js.exception)
            return js.evaluateScript("globalThis.ran === true").toBool()
        }
        XCTAssertTrue(try runs(on: "https://open.example/"))
        XCTAssertFalse(try runs(on: "https://blocked.example/account"), "A site turned off stays off under a broader grant")
        XCTAssertFalse(try runs(on: "https://www.blocked.example/"))
    }

    func testRemovingAnotherExtensionAlwaysAsksTheUser() {
        XCTAssertTrue(ExtensionManagementAPI.confirmsUninstall(self: false, requested: false))
        XCTAssertTrue(ExtensionManagementAPI.confirmsUninstall(self: false, requested: true))
        XCTAssertTrue(ExtensionManagementAPI.confirmsUninstall(self: true, requested: true))
        XCTAssertFalse(ExtensionManagementAPI.confirmsUninstall(self: true, requested: false))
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
