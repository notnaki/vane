import WebKit
import XCTest
@testable import vane
import VaneCore
@testable import VaneExtensions

/// Windowless. The page's native `get` is replaced by a recorder, so no real passkey
/// request is ever made.
@MainActor final class PasskeyRequestsTests: XCTestCase {
    func testOnlySignInRequestsReachWebKit() async throws {
        let recorder = """
        window.reached = [];
        CredentialsContainer.prototype.get = function (o) { reached.push([this === navigator.credentials, o && o.mediation]); return Promise.resolve('native'); };
        """
        XCTAssertEqual(Tab.contentController(profileID: Profile.incognito.id).userScripts
            .filter { $0.source == PasskeyRequests.script && !$0.isForMainFrameOnly }.count, 1)
        let controller = WKUserContentController()
        for source in [recorder, PasskeyRequests.script] {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = controller
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        await load(web)

        let result = try await web.callAsyncJavaScript("""
        const publicKey = {challenge: new Uint8Array(16)}, out = {};
        const abort = new AbortController();
        const suggestion = navigator.credentials.get({publicKey, mediation: 'conditional', signal: abort.signal});
        out.waiting = await Promise.race([suggestion, new Promise(r => setTimeout(r, 50, 'waiting'))]);
        abort.abort('clicked');
        out.aborted = await suggestion.catch(e => e);
        out.signIn = await navigator.credentials.get({publicKey});
        out.dead = await navigator.credentials.get({publicKey, mediation: 'conditional', signal: AbortSignal.abort('early')}).catch(e => e);
        out.reached = JSON.stringify(reached);
        return out;
        """, contentWorld: .page) as? [String: String]
        XCTAssertEqual(result, ["waiting": "waiting", "aborted": "clicked", "signIn": "native", "dead": "early",
                                "reached": "[[true,null]]"])
    }

    /// A password extension keeps the `get` it finds, so Vane's scripts must stay ahead of it.
    func testRemovingAScriptKeepsTheOthersAheadOfExtensions() async throws {
        // Kept in the DOM, which every content world shares.
        let mark = "(n => { const e = document.documentElement; e.dataset.order = (e.dataset.order || '') + n + ' '; })"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data((mark + "('extension');").utf8).write(to: folder.appendingPathComponent("a.js"))
        try Data((mark + "('isolated');").utf8).write(to: folder.appendingPathComponent("b.js"))
        try Data(#"{"manifest_version":3,"name":"t","version":"1","description":"t","content_scripts":[{"matches":["*://*/*"],"js":["a.js"],"run_at":"document_start","world":"MAIN"},{"matches":["*://*/*"],"js":["b.js"],"run_at":"document_start"}],"host_permissions":["*://*/*"]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let ext = try await WKWebExtension(resourceBaseURL: folder)
        let context = WKWebExtensionContext(for: ext)
        for pattern in ext.allRequestedMatchPatterns { context.setPermissionStatus(.grantedExplicitly, for: pattern) }
        context.hasAccessToPrivateData = true
        let extensions = WKWebExtensionController(configuration: .nonPersistent())
        try extensions.load(context)

        func script(_ name: String, in world: WKContentWorld = .page) -> WKUserScript {
            WKUserScript(source: mark + "('\(name)');", injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.webExtensionController = extensions
        let controller = configuration.userContentController, old = script("old")
        [script("vane"), old].forEach(controller.addUserScript)
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        /// The page's scripts, then the extension world's: only order within a world matters.
        func order() async throws -> [[String]] {
            await load(web)
            let order = try await web.evaluateJavaScript("document.documentElement.dataset.order") as? String
            let names = (order ?? "").split(separator: " ").map(String.init), isolated = ["release", "isolated"]
            return [names.filter { !isolated.contains($0) }, names.filter(isolated.contains)]
        }
        let before = try await order()
        XCTAssertEqual(before, [["vane", "old", "extension"], ["isolated"]])

        controller.removeScripts([old])
        let removed = try await order()
        XCTAssertEqual(removed, [["vane", "extension"], ["isolated"]])

        // What a change to the extensions does to an open tab: twice, the second replacing the first.
        let world = WKContentWorld.world(name: "WebExtension-" + context.uniqueIdentifier)
        let first = script("release", in: world), second = script("release", in: world), user = script("user")
        ExtensionUserScripts.replace([], releases: [(first, world)], scripts: [], on: controller)
        ExtensionUserScripts.replace([first], releases: [(second, world)], scripts: [user], on: controller)
        let replaced = try await order()
        XCTAssertEqual(replaced, [["vane", "extension", "user"], ["release", "isolated"]])
    }

    private func load(_ web: WKWebView) async {
        let loaded = expectation(description: "loaded")
        let delegate = Loaded { loaded.fulfill() }
        web.navigationDelegate = delegate
        web.loadHTMLString("<p>Sign in</p>", baseURL: URL(string: "https://passkeys.example/"))
        await fulfillment(of: [loaded], timeout: 30)
    }

    private final class Loaded: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    }
}
