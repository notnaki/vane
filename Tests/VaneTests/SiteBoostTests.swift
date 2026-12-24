import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools
@testable import VaneReader

@MainActor final class SiteBoostTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare(); _ = NSApplication.shared }

    func testOriginNormalizesPortsAndKeepsSubdomainsAndSchemesSeparate() {
        XCTAssertEqual(SiteBoosts.origin(URL(string: "https://EXAMPLE.com:443/a?q=1")!), "https://example.com")
        XCTAssertEqual(SiteBoosts.origin(URL(string: "http://example.com:80")!), "http://example.com")
        XCTAssertEqual(SiteBoosts.origin(URL(string: "https://example.com:8443")!), "https://example.com:8443")
        XCTAssertNotEqual(SiteBoosts.origin(URL(string: "https://www.example.com")!), SiteBoosts.origin(URL(string: "https://example.com")!))
        XCTAssertNil(SiteBoosts.origin(URL(string: "file:///tmp/example.html")!))
        XCTAssertNil(SiteBoosts.origin(URL(string: "about:blank")!))
    }

    func testProfilePersistenceResetAndMalformedRecords() throws {
        let suite = "boost-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let store = SiteBoostStore(defaults: defaults)
        let profile = UUID(), other = UUID(), origin = "https://example.com"
        defer { UserDefaults.dropScratchSuite(suite) }
        var boost = SiteBoost(); boost.font = "Georgia"; boost.css = "a { color: red }"; boost.script = "window.test = 1"
        store.set(boost, origin: origin, profile: profile)
        XCTAssertEqual(SiteBoostStore(defaults: defaults).get(origin: origin, profile: profile), boost)
        XCTAssertEqual(store.get(origin: origin, profile: other), SiteBoost())
        XCTAssertFalse(store.get(origin: origin, profile: profile).scriptEnabled)
        store.set(SiteBoost(), origin: origin, profile: profile)
        XCTAssertTrue(store.records(profile: profile).isEmpty)
        defaults.set(Data("bad json".utf8), forKey: SiteBoostStore.key(profile))
        XCTAssertEqual(store.get(origin: origin, profile: profile), SiteBoost())
    }

    func testHiddenEntriesStaySingleSelectorsAndCSSFollowsItsSwitch() {
        let kept = ["#a\\{b", "body > div:nth-of-type(3) > p:nth-of-type(1)", "a[href]", "#\\31 23", "#a\u{600}\\{b"]
        let dropped = ["x{} body{color:red} y", "x;", "a[title=\"x\"]", "x /* y", "@media print", "a(", "a)", "a[", "x\\",
                       "a\u{600}{color:red}", "a;\u{301}"]
        XCTAssertEqual(SiteBoost(hidden: kept + dropped).sanitized.hidden, kept)
        var boost = SiteBoost(css: "p { color: red }")
        XCTAssertTrue(boost.style.contains("color: red"))
        boost.cssEnabled = false
        XCTAssertFalse(boost.style.contains("color: red"))
    }

    func testPrivateBoostIsPerTabAndDoesNotInheritSavedScripts() {
        let tab = Tab(isPrivate: true), other = Tab(isPrivate: true)
        let origin = "https://example.com"
        var boost = SiteBoost(); boost.css = "body { color: red }"; boost.scriptEnabled = true
        SiteBoosts.set(boost, origin: origin, tab: tab)
        XCTAssertEqual(SiteBoosts.value(origin: origin, tab: tab), boost)
        XCTAssertEqual(SiteBoosts.value(origin: origin, tab: other), SiteBoost())
        tab.tearDown()
        XCTAssertEqual(SiteBoosts.value(origin: origin, tab: tab), SiteBoost())
        other.tearDown()
    }

    func testSiteControlOffersBoostOnlyForWebPages() {
        XCTAssertTrue(SiteControlModel(host: "example.com", scheme: "https").rows.contains { $0.id == .boost })
        XCTAssertFalse(SiteControlModel(host: "example.com", scheme: "file").rows.contains { $0.id == .boost })
    }
}

@MainActor final class SiteBoostWebTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare(); _ = NSApplication.shared }

    private func page(isPrivate: Bool = true, profile: UUID = UUID()) async throws -> Tab {
        let tab = Tab(isPrivate: isPrivate, profileID: profile)
        addTeardownBlock { @MainActor in tab.tearDown() }
        tab.web.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        try await load(tab, origin: "https://boost.test")
        return tab
    }

    private func load(_ tab: Tab, origin: String) async throws {
        tab.web.loadHTMLString("<html><body><div id='ad:one'>Ad</div><a id='link'>Link</a><p id='copy'>Text</p></body></html>", baseURL: URL(string: origin))
        let deadline = Date.now.addingTimeInterval(10)
        while Date.now < deadline {
            if !tab.web.isLoading, SiteBoosts.document(for: tab)?.origin == origin, SiteBoosts.document(for: tab)?.scriptRan == true { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        let state = try await visual("JSON.stringify({origin:location.origin, secure:isSecureContext, crypto:typeof crypto, random:typeof crypto?.getRandomValues, runtime:typeof window.__vaneBoost})", tab: tab)
        XCTFail("Boost runtime did not attach: currentURL=\(String(describing: tab.currentURL)), state=\(state ?? "nil")"); throw NSError(domain: "fixture", code: 1)
    }

    private func visual(_ code: String, tab: Tab) async throws -> Any? {
        let data: Data? = try await withCheckedThrowingContinuation { continuation in
            tab.web.evaluateJavaScript(code, in: nil, in: SiteBoostScripts.world) { result in
                switch result {
                case .success(let value):
                    continuation.resume(returning: try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        return try data.map { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
    }

    private func documentDiagnostics(_ tab: Tab) async throws -> String {
        let document = SiteBoosts.document(for: tab)
        let state = try await visual("JSON.stringify({stamp:performance.timeOrigin, token:window.__vaneBoost?.documentToken, origin:location.origin, zapping:window.__vaneBoost?.zapping, sheets:document.adoptedStyleSheets.map(s => [...s.cssRules].map(r => r.cssText).join(' '))})", tab: tab)
        let boundary: String = await withCheckedContinuation { continuation in
            tab.web.callAsyncJavaScript("return JSON.stringify({token, origin, tokenMatches:window.__vaneBoost?.documentToken === token, originMatches:location.origin === origin, runtimePresent:!!window.__vaneBoost});", arguments: ["token": document?.token ?? "", "origin": document?.origin ?? ""], in: nil, in: SiteBoostScripts.world) { result in
                continuation.resume(returning: String(describing: result))
            }
        }
        return "native token=\(document?.token ?? "nil"), stamp=\(document?.stamp.description ?? "nil"), origin=\(document?.origin ?? "nil"), acceptsPick=\(SiteBoostEditor.acceptsPick(tab: tab)); runtime=\(state ?? "nil"); bridge=\(boundary)"
    }

    func testHTTPDocumentTokenChangesOnSameURLReloadAndRejectsStaleDone() async throws {
        let tab = try await page()
        try await load(tab, origin: "http://boost.local")
        let previous = try XCTUnwrap(SiteBoosts.document(for: tab)?.token)
        try await load(tab, origin: "http://boost.local")
        try await compatibilityWait { SiteBoosts.document(for: tab)?.token != previous }
        let current = try XCTUnwrap(SiteBoosts.document(for: tab)?.token)
        XCTAssertEqual(current.count, 32)
        XCTAssertNotEqual(previous, current)
        let runtimeToken = try await visual("window.__vaneBoost.documentToken", tab: tab) as? String
        XCTAssertEqual(runtimeToken, current)
        let pageWorld = try await tab.web.evaluateJavaScript("typeof window.__vaneBoost") as? String
        XCTAssertEqual(pageWorld, "undefined")
        let window = NSWindow(contentRect: tab.web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web; window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in SiteBoostEditor.close(tab: tab); window.close() }
        SiteBoostEditor.open(tab: tab)
        SiteBoostEditor.toggleZap(tab: tab)
        XCTAssertTrue(SiteBoostEditor.acceptsPick(tab: tab))
        // Both messages use the same channel. A stale done must not disable the
        // editor before its current-document pick is handled.
        _ = try await visual("window.webkit.messageHandlers.vaneBoost.postMessage({kind:'done', stamp:performance.timeOrigin, origin:location.origin, token:'\(previous)'}); window.__vaneBoost.post('pick', {selector:'#link'}); true", tab: tab)
        try await compatibilityWait { SiteBoosts.value(origin: "http://boost.local", tab: tab).hidden == ["#link"] }
        XCTAssertTrue(SiteBoostEditor.acceptsPick(tab: tab))
    }

    func testLibraryChangesUpdateOpenSitesOnlyInTheirRegularProfile() async throws {
        let profile = UUID(), otherProfile = UUID()
        defer { SiteBoosts.forget(profile: profile); SiteBoosts.forget(profile: otherProfile) }
        let tab = try await page(isPrivate: false, profile: profile)
        let other = try await page(isPrivate: false, profile: otherProfile)
        let privateTab = try await page(profile: profile)
        var boost = SiteBoost(); boost.textColor = "#123456"
        for target in [tab, other, privateTab] { SiteBoosts.set(boost, origin: "https://boost.test", tab: target) }
        try await compatibilityWait {
            for target in [tab, other, privateTab] {
                guard try await self.visual("getComputedStyle(document.getElementById('copy')).color", tab: target) as? String == "rgb(18, 52, 86)" else { return false }
            }
            return true
        }

        boost.enabled = false
        SiteBoosts.set(boost, origin: "https://boost.test", profile: profile)
        try await compatibilityWait {
            try await self.visual("getComputedStyle(document.getElementById('copy')).color", tab: tab) as? String != "rgb(18, 52, 86)"
        }
        for target in [other, privateTab] {
            let color = try await visual("getComputedStyle(document.getElementById('copy')).color", tab: target) as? String
            XCTAssertEqual(color, "rgb(18, 52, 86)")
        }
        boost.enabled = true
        SiteBoosts.set(boost, origin: "https://boost.test", profile: profile)
        try await compatibilityWait {
            try await self.visual("getComputedStyle(document.getElementById('copy')).color", tab: tab) as? String == "rgb(18, 52, 86)"
        }
        SiteBoosts.set(SiteBoost(), origin: "https://boost.test", profile: profile)
        try await compatibilityWait {
            try await self.visual("getComputedStyle(document.getElementById('copy')).color", tab: tab) as? String != "rgb(18, 52, 86)"
        }
    }

    func testScriptOptInErrorsAndOriginIsolation() async throws {
        let tab = try await page()
        var boost = SiteBoost(); boost.script = "window.boostCount = (window.boostCount || 0) + 1;"; boost.css = "body { background: red }"
        SiteBoosts.set(boost, origin: "https://boost.test", tab: tab)
        let disabled = await SiteBoosts.runScript(tab: tab)
        XCTAssertEqual(disabled, "Enable JavaScript to run this script.")
        let result5 = try await tab.web.evaluateJavaScript("window.boostCount") as? Int
        XCTAssertNil(result5)
        boost.scriptEnabled = true; SiteBoosts.set(boost, origin: "https://boost.test", tab: tab)
        let result6 = await SiteBoosts.runScript(tab: tab)
        XCTAssertEqual(result6, "Script applied.")
        let result7 = try await tab.web.evaluateJavaScript("window.boostCount") as? Int
        XCTAssertEqual(result7, 1)
        boost.script = "throw new Error('fixture error')"; SiteBoosts.set(boost, origin: "https://boost.test", tab: tab)
        let failedScript = await SiteBoosts.runScript(tab: tab)
        XCTAssertTrue(failedScript.contains("fixture error"))
        try await load(tab, origin: "https://other.test")
        let result8 = try await tab.web.evaluateJavaScript("window.boostCount") as? Int
        XCTAssertNil(result8)
        let result9 = try await visual("getComputedStyle(document.body).backgroundColor", tab: tab) as? String
        XCTAssertNotEqual(result9, "rgb(255, 0, 0)")
    }

    func testQueuedScriptRejectsReplacementAtTheSameOrigin() async throws {
        let tab = try await page()
        let old = try XCTUnwrap(SiteBoosts.document(for: tab))
        let token = try XCTUnwrap(old.pageToken)
        try await load(tab, origin: "https://boost.test")
        XCTAssertNotEqual(SiteBoosts.document(for: tab)?.pageToken, token)
        let result: String? = await withCheckedContinuation { continuation in
            tab.web.callAsyncJavaScript(SiteBoostScripts.guardedScript("window.staleBoost = 1;"),
                arguments: ["__vaneOrigin": old.origin, "__vaneToken": token], in: nil, in: .page) { result in
                continuation.resume(returning: (try? result.get()) as? String)
            }
        }
        XCTAssertEqual(result, "Page changed. Reload and try again.")
        let ran = try await tab.web.evaluateJavaScript("window.staleBoost")
        XCTAssertNil(ran)
    }

    func testDisablingScriptWhileDocumentTokenIsCapturedPreventsExecution() async throws {
        let tab = try await page()
        let doc = try XCTUnwrap(SiteBoosts.document(for: tab))
        var boost = SiteBoost(); boost.scriptEnabled = true; boost.script = "window.disabledDuringCapture = 1;"
        SiteBoosts.set(boost, origin: doc.origin, tab: tab)
        doc.pageToken = nil
        let running = Task { await SiteBoosts.runScript(tab: tab) }
        let deadline = Date.now.addingTimeInterval(5)
        while doc.tokenCapture == nil, Date.now < deadline { await Task.yield() }
        XCTAssertNotNil(doc.tokenCapture)
        boost.scriptEnabled = false
        SiteBoosts.set(boost, origin: doc.origin, tab: tab)
        let result = await running.value
        XCTAssertEqual(result, "Enable JavaScript to run this script.")
        let ran = try await tab.web.evaluateJavaScript("window.disabledDuringCapture")
        XCTAssertNil(ran)
    }

    func testRestoredRuntimeCapturesImmutablePageMarkerWithoutRerunningSavedScript() async throws {
        let tab = try await page()
        let original = try XCTUnwrap(SiteBoosts.document(for: tab))
        var boost = SiteBoost(); boost.scriptEnabled = true
        boost.script = "window.restoreCount = (window.restoreCount || 0) + 1;"
        SiteBoosts.set(boost, origin: original.origin, tab: tab)
        let first = await SiteBoosts.runScript(tab: tab)
        XCTAssertEqual(first, "Script applied.")
        _ = try await visual("window.dispatchEvent(new PageTransitionEvent('pageshow', {persisted:true})); null;", tab: tab)
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline {
            if let doc = SiteBoosts.document(for: tab), doc !== original, doc.scriptRan, doc.pageToken != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let restored = try XCTUnwrap(SiteBoosts.document(for: tab))
        XCTAssertFalse(restored === original)
        XCTAssertTrue(restored.scriptRan)
        XCTAssertEqual(restored.pageToken, original.pageToken)
        let count = try await tab.web.evaluateJavaScript("window.restoreCount") as? Int
        XCTAssertEqual(count, 1)
        let markerIsImmutable = try await tab.web.evaluateJavaScript("""
            (() => {
                const before = document.__vaneBoostPageToken;
                try { Object.defineProperty(document, '__vaneBoostPageToken', {value:'copied'}); } catch (_) {}
                const descriptor = Object.getOwnPropertyDescriptor(document, '__vaneBoostPageToken');
                return document.__vaneBoostPageToken === before && !descriptor.writable && !descriptor.configurable;
            })()
            """) as? Bool
        XCTAssertEqual(markerIsImmutable, true)
        let manual = await SiteBoosts.runScript(tab: tab)
        XCTAssertEqual(manual, "Script applied.")
    }

    func testSiteResetRemovesBoostForHostAndKeepsOtherHosts() async throws {
        let tab = try await page()
        var boost = SiteBoost(); boost.font = "Georgia"; boost.scriptEnabled = true; boost.script = "window.test=1"
        SiteBoosts.set(boost, origin: "https://boost.test", tab: tab)
        SiteBoosts.set(boost, origin: "http://boost.test:8080", tab: tab)
        SiteBoosts.set(boost, origin: "https://other.test", tab: tab)
        SiteBoosts.forget(host: "boost.test", tab: tab)
        XCTAssertEqual(SiteBoosts.value(origin: "https://boost.test", tab: tab), SiteBoost())
        XCTAssertEqual(SiteBoosts.value(origin: "http://boost.test:8080", tab: tab), SiteBoost())
        XCTAssertEqual(SiteBoosts.value(origin: "https://other.test", tab: tab), boost)
    }

    func testPersistentResetUpdatesMatchingTabsAndPreservesAnotherProfile() async throws {
        let profile = UUID(), otherProfile = UUID()
        let tab = try await page(isPrivate: false, profile: profile)
        let sibling = try await page(isPrivate: false, profile: profile)
        let other = try await page(isPrivate: false, profile: otherProfile)
        addTeardownBlock { @MainActor in SiteBoosts.forget(profile: profile); SiteBoosts.forget(profile: otherProfile) }
        var boost = SiteBoost(); boost.textColor = "#123456"; boost.scriptEnabled = true
        SiteBoosts.set(boost, origin: "https://boost.test", tab: tab)
        SiteBoosts.set(boost, origin: "https://boost.test", tab: other)
        XCTAssertEqual(SiteBoosts.value(origin: "https://boost.test", tab: sibling), boost)
        try await compatibilityWait {
            try await self.visual("getComputedStyle(document.getElementById('copy')).color", tab: sibling) as? String == "rgb(18, 52, 86)"
        }
        SiteBoosts.forget(host: "boost.test", tab: tab)
        try await compatibilityWait {
            try await self.visual("getComputedStyle(document.getElementById('copy')).color !== 'rgb(18, 52, 86)'", tab: sibling) as? Bool == true
        }
        XCTAssertEqual(SiteBoosts.value(origin: "https://boost.test", tab: sibling), SiteBoost())
        XCTAssertEqual(SiteBoosts.value(origin: "https://boost.test", tab: other), boost)
        let restored = try await visual("getComputedStyle(document.getElementById('copy')).color", tab: sibling) as? String
        if restored == "rgb(18, 52, 86)" { XCTFail(try await documentDiagnostics(sibling)) }
        XCTAssertNotEqual(restored, "rgb(18, 52, 86)")
    }
}
