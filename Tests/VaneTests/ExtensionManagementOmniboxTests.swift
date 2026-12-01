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

    func testDiagnosticsNameWhatNowWorks() async throws {
        let manifest: [String: Any] = ["manifest_version": 3, "name": "F", "version": "1",
                                       "permissions": ["management", "userScripts"], "omnibox": ["keyword": "f"]]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let issues = ExtensionDiagnostics.limitations(manifest, extension: try await WKWebExtension(resourceBaseURL: folder))
        XCTAssertTrue(issues.contains { $0.hasPrefix("management: Vane lists") }, "\(issues)")
        XCTAssertTrue(issues.contains { $0.hasPrefix("userScripts: off until") }, "\(issues)")
        XCTAssertFalse(issues.contains { $0.hasPrefix("omnibox") || $0.hasPrefix("userScripts: " + ExtensionDiagnostics.unrecognized) }, "\(issues)")
    }
}

/// A real MV3 extension asking for the new members, from its own page and worker.
@MainActor final class ExtensionManagementOmniboxTests: XCTestCase {
    private var profile = UUID()
    private var root: URL!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        root = Store.directory.appendingPathComponent("extension-bundle-c-\(UUID())").resolvingSymlinksInPath()
        try write("main", #"{"manifest_version":3,"name":"Bundle Fixture","version":"1.0","permissions":["management","identity","storage","userScripts"],"host_permissions":["https://example.com/*"],"action":{},"omnibox":{"keyword":"bf"},"background":{"service_worker":"worker.js"}}"#, worker: """
            chrome.omnibox.onInputChanged.addListener((text, suggest) => {
              suggest([{content: text + '!', description: '<match>' + text + '</match> &amp; more', deletable: true}]);
            });
            chrome.omnibox.onInputEntered.addListener((text, disposition) => chrome.storage.local.set({entered: text + '|' + disposition}));
            chrome.omnibox.onDeleteSuggestion.addListener(text => chrome.storage.local.set({deleted: text}));
            chrome.omnibox.setDefaultSuggestion({description: 'Look up <match>%s</match>'});
            """)
        try write("other", #"{"manifest_version":3,"name":"Other Fixture","version":"2.0","permissions":["storage"]}"#, worker: nil)
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        try? FileManager.default.removeItem(at: root)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func write(_ name: String, _ manifest: String, worker: String?) throws {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        if let worker { try Data(worker.utf8).write(to: folder.appendingPathComponent("worker.js")) }
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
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

    private func page(_ context: WKWebExtensionContext) async throws -> WKWebView {
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        return page
    }

    func testManagementIdentityExtrasOmniboxAndUserScripts() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(root.appendingPathComponent("other"), installing: true) { _ in true }
        _ = try await host.load(root.appendingPathComponent("main"), installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first { $0.webExtension.displayName == "Bundle Fixture" })
        let other = try XCTUnwrap(host.installed.first { $0.webExtension.displayName == "Other Fixture" })
        var view = try await page(context)

        let answers = try await run("""
            const failure = promise => promise.then(value => 'resolved:' + JSON.stringify(value ?? null), error => error.message);
            const all = (await chrome.management.getAll()).map(item => item.name + '@' + item.version + ':' + item.enabled).sort();
            const one = await chrome.management.get('\(other.uniqueIdentifier)');
            const user = await chrome.identity.getProfileUserInfo();
            await chrome.action.setBadgeTextColor({color: '#ff0000'});
            return [all.join(','), one.name + ':' + one.installType, JSON.stringify(user),
                    await failure(chrome.identity.getAuthToken({interactive: false})),
                    await failure(chrome.identity.clearAllCachedAuthTokens()),
                    await failure(chrome.management.get('nope')),
                    await failure(chrome.management.launchApp('\(other.uniqueIdentifier)')),
                    (await chrome.management.getPermissionWarningsByManifest('{"permissions":["storage"]}')).length,
                    (await chrome.action.getBadgeTextColor({})).join(','),
                    await failure(chrome.runtime.restartAfterDelay(1)),
                    JSON.stringify(await chrome.runtime.requestUpdateCheck()),
                    typeof chrome.userScripts].join('|');
            """, in: view)
        XCTAssertEqual(answers?.split(separator: "|").map(String.init), [
            "Bundle Fixture@1.0:true,Other Fixture@2.0:true", "Other Fixture:development", #"{"email":"","id":""}"#,
            "Invalid OAuth2 Client ID.", "resolved:null", "Failed to find extension with id nope.",
            "Extension \(other.uniqueIdentifier) is not an App.", "0", "255,0,0,255",
            ExtensionExtrasAPI.restartAfterDelayError, #"{"status":"no_update"}"#, "undefined"
        ])

        // Omnibox: keyword, suggestions from the worker, the default suggestion, Return.
        let omnibox = host.omnibox
        let found = try XCTUnwrap(omnibox.match("BF vane", isPrivate: false))
        XCTAssertEqual(found.text, "vane")
        XCTAssertNil(omnibox.match("bfvane", isPrivate: false))
        omnibox.start(found.keyword)
        omnibox.change("vane")
        try await wait("suggestions") { omnibox.suggestions.first?.content == "vane!" }
        XCTAssertEqual(omnibox.suggestions, [.init(content: "vane!", description: "vane & more", deletable: true)])
        XCTAssertEqual(omnibox.defaultDescription(found.keyword, text: "x"), "Look up x")
        omnibox.delete(omnibox.suggestions[0])
        omnibox.enter("vane!", newTab: true)
        try await wait("entered") {
            try await self.run("const got = await chrome.storage.local.get(['entered', 'deleted']); return got.entered + '/' + got.deleted", in: view)
                == "vane!|newForegroundTab/vane & more"
        }

        // userScripts: absent until the user allows it, then there for page and worker.
        let path = try XCTUnwrap(host.entries.first { $0.context === context }?.path)
        host.setUserScriptsAllowed(true, for: path)
        view.stopLoading()
        // Allowing it restarts the extension, whose worker then has the namespace too.
        try await wait("restart") { host.installed.contains { $0.webExtension.displayName == "Bundle Fixture" && $0 !== context } }
        view = try await page(try XCTUnwrap(host.installed.first { $0.webExtension.displayName == "Bundle Fixture" }))
        defer { view.stopLoading() }
        let scripts = try await run("""
            await chrome.userScripts.register([{id: 'one', matches: ['*://*/*'], world: 'MAIN', js: [{code: 'window.one = 1'}]}]);
            const duplicate = await chrome.userScripts.register([{id: 'one', matches: ['https://example.com/*'], js: [{code: ''}]}])
              .then(() => 'resolved', error => error.message);
            const messaging = await chrome.userScripts.configureWorld({messaging: true}).then(() => 'resolved', error => error.message);
            return [typeof chrome.userScripts, (await chrome.userScripts.getScripts()).map(script => script.id).join(','), duplicate,
                    messaging === 'resolved' ? 'resolved' : 'refused'].join('|');
            """, in: view)
        XCTAssertEqual(scripts, "object|one|Duplicate script ID 'one'|refused")
        // It runs on new pages of a site the extension was granted, and nowhere else.
        for (site, expected) in [("https://example.com/", "1"), ("https://example.org/", "undefined")] {
            let configuration = WKWebViewConfiguration()
            host.userScripts.install(on: configuration.userContentController)
            let tab = WKWebView(frame: .zero, configuration: configuration)
            tab.loadHTMLString("<title>Site</title>", baseURL: URL(string: site))
            try await wait("site page") { !tab.isLoading && tab.title == "Site" }
            let ran = try await run("return String(window.one)", in: tab)
            XCTAssertEqual(ran, expected, site)
        }
        host.setUserScriptsAllowed(false, for: path)
        XCTAssertFalse(ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profile))
    }
}
