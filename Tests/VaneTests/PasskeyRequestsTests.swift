import WebKit
import XCTest
@testable import vane
import VaneCore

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
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("(window.order ??= []).push('extension');".utf8).write(to: folder.appendingPathComponent("a.js"))
        try Data(#"{"manifest_version":3,"name":"t","version":"1","description":"t","content_scripts":[{"matches":["*://*/*"],"js":["a.js"],"run_at":"document_start","world":"MAIN"}],"host_permissions":["*://*/*"]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let ext = try await WKWebExtension(resourceBaseURL: folder)
        let context = WKWebExtensionContext(for: ext)
        for pattern in ext.allRequestedMatchPatterns { context.setPermissionStatus(.grantedExplicitly, for: pattern) }
        context.hasAccessToPrivateData = true
        let extensions = WKWebExtensionController(configuration: .nonPersistent())
        try extensions.load(context)

        func script(_ name: String) -> WKUserScript {
            WKUserScript(source: "(window.order ??= []).push('\(name)');", injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.webExtensionController = extensions
        let controller = configuration.userContentController, old = script("old")
        [script("vane"), old].forEach(controller.addUserScript)
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        await load(web)
        let before = try await web.evaluateJavaScript("order") as? [String]
        XCTAssertEqual(before, ["vane", "old", "extension"])
        controller.removeScripts([old])
        await load(web)
        let after = try await web.evaluateJavaScript("order") as? [String]
        XCTAssertEqual(after, ["vane", "extension"])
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
