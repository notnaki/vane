import AppKit
import AVFoundation
import JavaScriptCore
import XCTest
@testable import vane
@testable import VaneExtensions

/// `contentSettings`, `ChromeSetting`s (privacy, proxy, fontSettings), system information,
/// `idle`, `i18n.detectLanguage` and `tts`: the host's rules, and what the injected script
/// gives an extension. No WebKit, no window, no real preference.
@MainActor final class ExtensionSettingsSystemTests: XCTestCase {
    private var suite: String!
    private var savedDefaults: UserDefaults!
    private var savedSettings: [String: ExtensionChromeSettings.Setting]!

    override func setUp() async throws {
        try await super.setUp()
        suite = "vane.tests.extension-settings.\(UUID())"
        savedDefaults = ExtensionChromeSettings.defaults
        savedSettings = ExtensionChromeSettings.settings
        ExtensionChromeSettings.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        ExtensionChromeSettings.defaults = savedDefaults
        ExtensionChromeSettings.settings = savedSettings
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testPredictionVetoIsScopedAndRestored() async throws {
        let profile = UUID(), owner = "fixture"
        let original = Prefs.predictiveLoading
        let name = "privacy.network.networkPredictionEnabled"
        ExtensionChromeSettings.loaded(owner: owner, profileID: profile)
        defer { ExtensionChromeSettings.unloaded(owner: owner, profileID: profile) }
        func request(_ op: String) async throws {
            _ = try await ExtensionChromeSettings.answer(op, ["name": name, "details": ["value": false]],
                manifest: ["permissions": ["privacy"]], owner: owner, profileID: profile)
        }
        try await request("set")
        XCTAssertTrue(Predictive.predictionBlocked.contains(profile))
        XCTAssertEqual(ExtensionChromeSettings.get(name, owner: owner, profileID: UUID())["value"] as? Bool, true)
        try await request("clear")
        XCTAssertFalse(Predictive.predictionBlocked.contains(profile))
        try await request("set")
        ExtensionChromeSettings.unloaded(owner: owner, profileID: profile)
        XCTAssertFalse(Predictive.predictionBlocked.contains(profile))
        XCTAssertEqual(Prefs.predictiveLoading, original)
    }

    func testContentPatternsMatchSitesAsChromeDoes() throws {
        typealias Pattern = ExtensionContentSettings.Pattern
        let profile = UUID()
        func scope(_ url: String) -> SitePermissions.Scope { SitePermissions.Scope(url: URL(string: url), profileID: profile)! }
        let all = try XCTUnwrap(Pattern("<all_urls>"))
        XCTAssertTrue(all.matches(scope("http://a.example:8080/")))
        let sub = try XCTUnwrap(Pattern("https://*.example.com/*"))
        XCTAssertTrue(sub.matches(scope("https://example.com/x")))
        XCTAssertTrue(sub.matches(scope("https://a.b.example.com/")))
        XCTAssertFalse(sub.matches(scope("https://badexample.com/")))
        XCTAssertFalse(sub.matches(scope("http://example.com/")), "the scheme counts")
        XCTAssertFalse(sub.matches(scope("https://example.com:8443/")), "no port means the scheme's own")
        XCTAssertTrue(try XCTUnwrap(Pattern("*://example.com:*/*")).matches(scope("http://example.com:8443/")))
        XCTAssertTrue(try XCTUnwrap(Pattern("http://[::1]:8080/")).matches(scope("http://[::1]:8080/")))
        XCTAssertTrue(Pattern("https://example.com/*")!.rank.lexicographicallyPrecedes(Pattern("https://www.example.com/*")!.rank) == true)
        XCTAssertTrue(sub.rank.lexicographicallyPrecedes(Pattern("https://example.com/*")!.rank), "an exact host beats a wildcard")
        for invalid in ["", "example.com", "file:///tmp/*", "ftp://a.example/*", "https://a.*.example/*", "https://example.com/path",
                        "https://example.com:99999/*", "https:///*"] {
            XCTAssertNil(Pattern(invalid), invalid)
        }
    }

    func testAnExtensionsRuleDecidesUntilItStopsOrClears() throws {
        let profile = UUID(), owner = "ext-a"
        let site = SitePermissions.Scope(url: URL(string: "https://meet.example.com/room"), profileID: profile)!
        func call(_ op: String, _ type: String, _ details: [String: Any]) throws -> Any {
            try ExtensionContentSettings.answer(op, ["type": type, "details": details], owner: owner, profileID: profile)
        }
        func get(_ type: String, _ url: String = "https://meet.example.com/") throws -> String? {
            (try call("get", type, ["primaryUrl": url]) as? [String: Any])?["setting"] as? String
        }
        XCTAssertEqual(try get("camera"), "ask")
        XCTAssertEqual(try get("popups"), "block", "Vane's Ask blocks pop-ups and says so")
        XCTAssertEqual(try get("javascript"), "allow")
        XCTAssertEqual(try get("camera", "file:///tmp/a.html"), "block")
        XCTAssertThrowsError(try call("set", "javascript", ["primaryPattern": "<all_urls>", "setting": "block"]), "Vane cannot enforce it")
        XCTAssertThrowsError(try call("set", "popups", ["primaryPattern": "<all_urls>", "setting": "ask"]), "not a pop-up value")
        XCTAssertThrowsError(try call("set", "camera", ["primaryPattern": "<all_urls>", "secondaryPattern": "https://a.example/*", "setting": "allow"]))
        XCTAssertThrowsError(try call("set", "camera", ["primaryPattern": "<all_urls>", "setting": "allow", "scope": "incognito_session_only"]))
        XCTAssertThrowsError(try call("get", "camera", ["primaryUrl": "https://a.example/", "incognito": true]))

        _ = try call("set", "camera", ["primaryPattern": "https://*.example.com/*", "setting": "allow"])
        _ = try call("set", "camera", ["primaryPattern": "https://meet.example.com/*", "setting": "block"])
        XCTAssertNil(SitePermissions.effective(scope: site, type: .camera), "a stopped extension decides nothing")
        ExtensionChromeSettings.loaded(owner: owner, profileID: profile)
        defer { ExtensionChromeSettings.unloaded(owner: owner, profileID: profile) }
        XCTAssertEqual(SitePermissions.effective(scope: site, type: .camera), false, "the more specific rule wins")
        XCTAssertEqual(SitePermissions.effective(scope: site, type: .cameraAndMicrophone), false)
        XCTAssertEqual(SitePermissions.effective(scope: SitePermissions.Scope(url: URL(string: "https://www.example.com/"), profileID: profile)!,
                                                 type: .camera), true)
        let privateSite = SitePermissions.Scope(url: URL(string: "https://meet.example.com/"), profileID: profile, privateTabID: UUID())!
        XCTAssertNil(SitePermissions.effective(scope: privateSite, type: .camera), "private windows keep the user's answers")
        XCTAssertEqual(try get("camera"), "block")

        ExtensionChromeSettings.unloaded(owner: owner, profileID: profile)
        XCTAssertNil(SitePermissions.effective(scope: site, type: .camera))
        ExtensionChromeSettings.loaded(owner: owner, profileID: profile)
        XCTAssertEqual(SitePermissions.effective(scope: site, type: .camera), false, "back when it starts again")
        _ = try call("clear", "camera", [:])
        XCTAssertNil(SitePermissions.effective(scope: site, type: .camera))
        _ = try call("set", "notifications", ["primaryPattern": "<all_urls>", "setting": "allow"])
        ExtensionChromeSettings.removed(owner: owner, profileID: profile)
        XCTAssertTrue(ExtensionContentSettings.rules(profile).isEmpty, "an uninstalled extension's rules go")
    }

    func testTheLatestRunningExtensionsValueWinsAndTheUsersComesBack() async throws {
        var value: Any = false
        ExtensionChromeSettings.settings = ["test.flag": .init(permission: "privacy", read: { _ in value }, write: { value = $1 },
                                                                validate: ExtensionChromeSettings.boolean)]
        let profile = UUID(), manifest: [String: Any] = ["permissions": ["privacy"]]
        func call(_ op: String, _ owner: String, _ details: [String: Any] = [:]) async throws -> [String: Any]? {
            try await ExtensionChromeSettings.answer(op, ["name": "test.flag", "details": details], manifest: manifest,
                                                     owner: owner, profileID: profile) as? [String: Any]
        }
        ExtensionChromeSettings.loaded(owner: "a", profileID: profile)
        ExtensionChromeSettings.loaded(owner: "b", profileID: profile)
        defer { for owner in ["a", "b"] { ExtensionChromeSettings.unloaded(owner: owner, profileID: profile) } }
        let level = try await call("get", "a")?["levelOfControl"] as? String
        XCTAssertEqual(level, "controllable_by_this_extension")
        _ = try await call("set", "a", ["value": true])
        XCTAssertEqual(value as? Bool, true)
        let afterA = try await call("get", "a")
        XCTAssertEqual(afterA?["levelOfControl"] as? String, "controlled_by_this_extension")
        let seenByB = try await call("get", "b")
        XCTAssertEqual(seenByB?["levelOfControl"] as? String, "controlled_by_other_extensions")
        _ = try await call("set", "b", ["value": false])
        XCTAssertEqual(value as? Bool, false)
        ExtensionChromeSettings.unloaded(owner: "b", profileID: profile)
        XCTAssertEqual(value as? Bool, true, "b stopped: a's value again")
        _ = try await call("clear", "a")
        XCTAssertEqual(value as? Bool, false, "nobody controls it: the user's own value is back")
        do { _ = try await call("set", "a", ["value": 1]); XCTFail("a number is not a boolean") } catch {}
        do { _ = try await call("set", "a", ["value": true, "scope": "incognito_persistent"]); XCTFail("no incognito") } catch {}
        do {
            _ = try await ExtensionChromeSettings.answer("get", ["name": "test.flag"], manifest: [:], owner: "a", profileID: profile)
            XCTFail("needs the permission")
        } catch {}
    }

    func testASwitchEveryProfileSharesComesBackAsTheUsers() async throws {
        let name = "privacy.services.searchSuggestEnabled"
        XCTAssertTrue(ExtensionChromeSettings.sharedSettings.contains(name))
        var value: Any = false
        ExtensionChromeSettings.settings = [name: .init(permission: "privacy", read: { _ in value }, write: { value = $1 },
                                                        validate: ExtensionChromeSettings.boolean)]
        let first = UUID(), second = UUID(), manifest: [String: Any] = ["permissions": ["privacy"]]
        func set(_ owner: String, _ profile: UUID, _ on: Bool) async throws {
            _ = try await ExtensionChromeSettings.answer("set", ["name": name, "details": ["value": on]], manifest: manifest,
                                                         owner: owner, profileID: profile)
        }
        ExtensionChromeSettings.loaded(owner: "b", profileID: second)
        ExtensionChromeSettings.loaded(owner: "a", profileID: first)
        defer { ExtensionChromeSettings.unloaded(owner: "a", profileID: first); ExtensionChromeSettings.unloaded(owner: "b", profileID: second) }
        try await set("b", second, true)
        try await set("a", first, false)
        XCTAssertEqual(value as? Bool, false)
        ExtensionChromeSettings.unloaded(owner: "a", profileID: first)
        XCTAssertEqual(value as? Bool, true, "the other profile's extension still holds it")
        ExtensionChromeSettings.unloaded(owner: "b", profileID: second)
        XCTAssertEqual(value as? Bool, false, "the user's own value, not an extension's")
        // The user changes it; a's next session gives back that value, not a stale one.
        value = true
        ExtensionChromeSettings.loaded(owner: "a", profileID: first)
        try await set("a", first, false)
        ExtensionChromeSettings.unloaded(owner: "a", profileID: first)
        XCTAssertEqual(value as? Bool, true)
    }

    func testASettingLeftByLastSessionGivesWayUnlessTheUserChangedIt() throws {
        var size: Any = 20
        ExtensionChromeSettings.settings = ["test.size": .init(permission: "fontSettings", read: { _ in size }, write: { size = $1 },
                                                                validate: { $0 })]
        let profile = UUID(), key = ProfileManager.defaultsKey("extensionSettings", profile)
        // As a quit with extension "a" in control leaves it.
        let left = try JSONSerialization.data(withJSONObject: ["entries": ["test.size": [["a", 20]]], "user": ["test.size": 0]])
        ExtensionChromeSettings.defaults.set(left, forKey: key)
        ExtensionChromeSettings.restore(profileID: profile)
        XCTAssertEqual(size as? Int, 0, "a does not load: the user's value is back")
        ExtensionChromeSettings.loaded(owner: "a", profileID: profile)
        XCTAssertEqual(size as? Int, 20, "a loads: its value again")
        ExtensionChromeSettings.unloaded(owner: "a", profileID: profile)
        XCTAssertEqual(size as? Int, 0)

        ExtensionChromeSettings.defaults.set(left, forKey: key)
        size = 14
        ExtensionChromeSettings.restore(profileID: profile)
        XCTAssertEqual(size as? Int, 14, "the user changed it since: theirs stays")
    }

    func testOnlyMacOSProxyComesBackBeforeAnExtensionRuns() throws {
        var proxy: Any = ["mode": "fixed_servers", "rules": ["singleProxy": ["host": "a.example"]]]
        var writes: [Any] = []
        ExtensionChromeSettings.settings = ["test.proxy": .init(permission: "proxy", read: { _ in proxy },
                                                                 write: { proxy = $1; writes.append($1) }, validate: { $0 })]
        let profile = UUID(), key = ProfileManager.defaultsKey("extensionSettings", profile)
        func leave(user: Any) throws {
            ExtensionChromeSettings.defaults.set(try JSONSerialization.data(withJSONObject: [
                "entries": ["test.proxy": [["a", proxy]]], "user": ["test.proxy": user]]), forKey: key)
        }
        try leave(user: ["mode": "fixed_servers", "rules": ["singleProxy": ["host": "b.example"]]])
        ExtensionChromeSettings.restore(profileID: profile)
        XCTAssertTrue(writes.isEmpty, "a proxy no running extension holds is not applied")

        try leave(user: ["mode": "system"])
        ExtensionChromeSettings.restore(profileID: profile)
        XCTAssertEqual((proxy as? [String: Any])?["mode"] as? String, "system")
    }

    func testProxyConfigurationsVaneCanApply() throws {
        func check(_ value: [String: Any]) throws -> [String: Any] { try ExtensionChromeSettings.proxy(value) as? [String: Any] ?? [:] }
        XCTAssertEqual(try check(["mode": "system"])["mode"] as? String, "system")
        for mode in ["pac_script", "auto_detect", "nonsense"] { XCTAssertThrowsError(try check(["mode": mode]), mode) }
        XCTAssertThrowsError(try check(["mode": "pac_script", "pacScript": ["url": "https://a.example/proxy.pac"]]))
        let single: [String: Any] = ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "socks5", "host": "127.0.0.1", "port": 9050],
                                                                        "bypassList": ["*.internal.example", "localhost"]]]
        XCTAssertEqual(ExtensionChromeSettings.configurations(try check(single)).count, 1)
        XCTAssertEqual(try ExtensionChromeSettings.bypass(single["rules"] as! [String: Any]), ["internal.example", "localhost"])
        let server = try ExtensionChromeSettings.server(["proxyForHttp": ["host": "p.example"], "proxyForHttps": ["host": "p.example", "port": 80]])
        XCTAssertTrue(server == ("http", "p.example", 80), "the http and https servers agree; port defaults per scheme")
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["proxyForHttp": ["host": "a.example"], "proxyForHttps": ["host": "b.example"]]]),
                             "one server for all sites only")
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["proxyForHttp": ["host": "a.example"]]]),
                             "Chrome sends https direct here; Vane can't")
        XCTAssertTrue(try ExtensionChromeSettings.server(["proxyForHttp": ["host": "a.example"], "fallbackProxy": ["host": "a.example"]])
                      == ("http", "a.example", 80), "https falls back to the same server")
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "quic", "host": "a.example"]]]))
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["singleProxy": ["host": "a.example", "port": "80"]]]))
        // Proton VPN's list: ranges and <local> can't be expressed, so those hosts stay proxied.
        XCTAssertEqual(try ExtensionChromeSettings.bypass(["bypassList": ["localhost", "127.0.0.1", "127.0.0.0/8", "127.0.0.1:80", "10.0.0.0/8",
                                                                          "[::1]", "[::1]:8080", "<local>", "account.proton.me"]]),
                       ["localhost", "127.0.0.1", "::1", "account.proton.me"])
        XCTAssertThrowsError(try ExtensionChromeSettings.bypass(["bypassList": ["http://a.example"]]))
        if ExtensionChromeSettings.systemProxyEnabled() { XCTAssertThrowsError(try check(["mode": "direct"])) }
        else { XCTAssertEqual(try check(["mode": "direct"])["mode"] as? String, "direct") }
    }

    func testASingleProxyPACScriptBecomesItsServerAndDomains() throws {
        // Proton VPN's include-only script (`getPacScript`), as it writes it.
        func proton(_ condition: String) -> String { #"""
            function FindProxyForURL(url, host) {
              var isLocal = /^\d+(\.\d+){3}$/.test(host) && (
                isInNet(host, "192.0.2.0", "255.255.255.0")
                || /^(0|10|127|192\.168|172\.1[6789]|172\.2[0-9]|172\.3[01]|169\.254|192\.88\.99)\.[0-9.]+$/.test(host)
              );
              if (isLocal || isPlainHostName(host)) { return "DIRECT"; }
              if (\#(condition)) { return "HTTPS node-ch-01.protonvpn.net:4453"; }
              return "DIRECT";
            }
            """# }
        let include = try ExtensionChromeSettings.pacRoute(proton(
            #"!((host === "account.proton.me")) && ((host === "example.com") || host.endsWith(".protonvpn.net"))"#))
        XCTAssertTrue(include.server == ("https", "node-ch-01.protonvpn.net", 4453))
        XCTAssertEqual(include.matched, ["example.com", "protonvpn.net"])
        XCTAssertEqual(include.excluded, ["account.proton.me"])
        let exclude = try ExtensionChromeSettings.pacRoute(proton(#"!((host === "bank.example") || isInNet(host, "10.0.0.0", "255.0.0.0"))"#))
        XCTAssertEqual(exclude.matched, [], "unknown sites go through the proxy, so every site does but those skipped")
        XCTAssertEqual(exclude.excluded, ["bank.example"])
        let value: [String: Any] = ["mode": "pac_script", "pacScript": ["data": proton("host.endsWith(\".protonvpn.net\")")]]
        XCTAssertEqual(ExtensionChromeSettings.configurations(try ExtensionChromeSettings.proxy(value) as! [String: Any]).first?.matchDomains,
                       ["protonvpn.net"])

        for script in [proton("false"), // nothing proxied: an empty match list would proxy everything
                       proton("host === 'a.example') { return 'PROXY b.example:80'; } if (true"),
                       #"function FindProxyForURL() { return "HTTPS a.example:443; DIRECT"; }"#,
                       #"function FindProxyForURL() { return "SOCKS a.example:1080"; }"#,
                       #"function FindProxyForURL(url, host) { if (host === "x.example") return "DIRECT"; while (true) {} }"#,
                       "function FindProxyForURL() { return dnsResolveEx('a'); }"] {
            XCTAssertThrowsError(try ExtensionChromeSettings.pacRoute(script), script)
        }
    }

    /// A blocking onAuthRequired listener answers Vane's proxy challenges through the bridge.
    func testBlockingAuthListenersAnswerProxyChallenges() throws {
        let context = try XCTUnwrap(JSContext())
        let manifest = try JSONSerialization.data(withJSONObject: ["manifest_version": 3, "name": "VPN", "version": "1",
                                                                   "permissions": ["proxy", "webRequest", "webRequestAuthProvider"]])
        context.evaluateScript("""
            globalThis.console = {error() {}, log() {}};
            globalThis.URLSearchParams = class { constructor(o) { this.o = o; } toString() {
              return Object.entries(this.o).map(([k, v]) => k + '=' + encodeURIComponent(v)).join('&'); } };
            globalThis.answers = []; globalThis.passed = [];
            let polls = 0;
            const reply = value => Promise.reject(new Error('\(ExtensionChromiumGaps.marker)' + JSON.stringify({value})));
            globalThis.chrome = {
              runtime: {getManifest: () => (\(String(decoding: manifest, as: UTF8.self))), getURL: path => 'webkit-extension://abc' + path, id: 'abc'},
              tabs: {create(properties) {
                const query = decodeURIComponent(properties.url), op = /op=([^&]+)/.exec(query)[1], args = JSON.parse(query.split('args=')[1]);
                if (op === 'proxyAuth.answer') { answers.push(args); return reply(null); }
                if (op === 'proxyAuth.next') return polls++ ? new Promise(() => {}) : reply({challenges: [{requestId: 'r1', isProxy: true, challenger: {host: 'p.example', port: 443}}]});
                return reply(null);
              }},
              webRequest: {onAuthRequired: {addListener(listener) { passed.push(listener); }, removeListener() {}, hasListener: () => false}},
              storage: {local: {}},
              i18n: {getMessage: () => ''}
            };
            """)
        context.evaluateScript(ExtensionChromiumGaps.script)
        XCTAssertNil(context.exception, context.exception?.toString() ?? "")
        context.evaluateScript("""
            const silent = () => {}, signer = (details, callback) => callback({authCredentials: {username: 'u', password: details.requestId}});
            chrome.webRequest.onAuthRequired.addListener(silent, {urls: ['<all_urls>']});
            chrome.webRequest.onAuthRequired.addListener(signer, {urls: ['<all_urls>']}, ['asyncBlocking']);
            """)
        let done = expectation(description: "answered")
        func check() {
            if context.evaluateScript("answers.length")?.toInt32() == 1 { done.fulfill() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: check) }
        }
        check()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(context.evaluateScript("JSON.stringify(answers[0])")?.toString(),
                       #"{"id":"r1","response":{"authCredentials":{"username":"u","password":"r1"}}}"#)
        XCTAssertEqual(context.evaluateScript("passed.length")?.toInt32(), 1, "only the non-blocking listener goes to WebKit")
        XCTAssertEqual(context.evaluateScript("chrome.webRequest.onAuthRequired.hasListener(signer)")?.toBool(), true)
    }

    func testSpeechOptionsAreCheckedAsChromeChecksThem() throws {
        XCTAssertNoThrow(try ExtensionSpeech.checked("Hello", ["rate": 2, "pitch": 1, "volume": 0.5, "lang": "en-US", "onEvent": "x"]))
        XCTAssertNil(try ExtensionSpeech.checked("Hello", ["onEvent": "x"])["onEvent"])
        for (options, message) in [(["rate": 11], "Invalid rate."), (["pitch": 3], "Invalid pitch."), (["volume": -1], "Invalid volume."),
                                   (["lang": ""], "Invalid lang.")] as [([String: Any], String)] {
            XCTAssertThrowsError(try ExtensionSpeech.checked("Hello", options)) { XCTAssertEqual($0.localizedDescription, message) }
        }
        XCTAssertThrowsError(try ExtensionSpeech.checked(String(repeating: "a", count: 32_769), [:]))
        XCTAssertEqual(ExtensionSpeech.rate(1), AVSpeechUtteranceDefaultSpeechRate)
        XCTAssertLessThan(ExtensionSpeech.rate(0.5), ExtensionSpeech.rate(1))
        XCTAssertEqual(ExtensionSpeech.rate(10), AVSpeechUtteranceMaximumSpeechRate)
        XCTAssertEqual(ExtensionSpeech.engineVoices([["voiceName": "Robo", "lang": "en", "eventTypes": ["start", "end", "bogus"]], ["lang": "fr"]]).count, 1)
        XCTAssertEqual(ExtensionSpeech.engineVoices([["voiceName": "Robo", "eventTypes": ["start", "bogus"]]]).first?["eventTypes"] as? [String], ["start"])
    }

    /// The injected script in a bare JavaScript context, with a `chrome` whose bridge answers here.
    private func extensionContext(_ permissions: [String]) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        let manifest = try JSONSerialization.data(withJSONObject: ["manifest_version": 3, "name": "Test", "version": "1", "permissions": permissions])
        context.evaluateScript("""
            globalThis.console = {error() {}, log() {}};
            globalThis.URLSearchParams = class { constructor(o) { this.o = o; } toString() {
              return Object.entries(this.o).map(([k, v]) => k + '=' + encodeURIComponent(v)).join('&'); } };
            globalThis.asked = [];
            globalThis.chrome = {
              runtime: {getManifest: () => (\(String(decoding: manifest, as: UTF8.self))), getURL: path => 'webkit-extension://abc' + path, id: 'abc'},
              tabs: {create(properties) {
                asked.push(decodeURIComponent(properties.url));
                return Promise.reject(new Error('\(ExtensionChromiumGaps.marker){"value":{"setting":"allow"}}'));
              }},
              storage: {local: {}},
              i18n: {getMessage: () => ''}
            };
            """)
        context.evaluateScript(ExtensionChromiumGaps.script)
        XCTAssertNil(context.exception, context.exception?.toString() ?? "")
        return context
    }

    func testAnIdleWatchLooksAgainOnlyWhenTheStateCanHaveChanged() {
        func next(_ state: String, _ withoutInput: Double, asleep: Bool = false) -> Double {
            ExtensionSystem.nextLook(state: state, withoutInput: withoutInput, threshold: 60, asleep: asleep)
        }
        XCTAssertEqual(next("active", 0), 5, "in use: only a lock can come first")
        XCTAssertEqual(next("active", 57), 3, "as it turns idle")
        XCTAssertEqual(next("active", 59.9), 1)
        XCTAssertEqual(next("idle", 300), 1, "input ends it at any moment")
        XCTAssertEqual(next("locked", 0), 1)
        XCTAssertEqual(next("idle", 300, asleep: true), 5)
    }

    func testTheScriptAddsOnlyDeclaredNamespacesWithChromesShape() throws {
        let all = try extensionContext(["contentSettings", "privacy", "proxy", "fontSettings", "system.cpu", "system.memory", "system.storage",
                                        "system.display", "power", "idle", "tts", "ttsEngine", "storage"])
        for (expression, expected) in [
            "typeof chrome.contentSettings.camera.set": "function",
            "chrome.contentSettings.CameraContentSetting.ASK": "ask",
            "typeof chrome.privacy.network.networkPredictionEnabled.set": "function",
            "typeof chrome.privacy.services.searchSuggestEnabled.onChange.addListener": "function",
            "typeof chrome.privacy.websites.thirdPartyCookiesAllowed": "undefined",
            "typeof chrome.proxy.settings.get": "function",
            "chrome.proxy.Mode.FIXED_SERVERS": "fixed_servers",
            "typeof chrome.fontSettings.getMinimumFontSize": "function",
            "typeof chrome.fontSettings.setFont": "undefined",
            "typeof chrome.system.cpu.getInfo": "function",
            "typeof chrome.system.display.onDisplayChanged.addListener": "function",
            "typeof chrome.system.display.getDisplayLayout": "function",
            "typeof chrome.proxy.onProxyError.addListener": "function",
            "typeof chrome.ttsEngine.onSpeakWithAudioStream.addListener": "function",
            "chrome.system.storage.StorageUnitType.REMOVABLE": "removable",
            "typeof chrome.power.requestKeepAwake": "function",
            "chrome.idle.IdleState.LOCKED": "locked",
            "typeof chrome.idle.onStateChanged.addListener": "function",
            "typeof chrome.tts.speak": "function",
            "chrome.tts.EventType.WORD": "word",
            "typeof chrome.ttsEngine.onSpeak.addListener": "function",
            "typeof chrome.i18n.detectLanguage": "function",
            "typeof chrome.storage.managed.getBytesInUse": "function",
            "typeof chrome.accessibilityFeatures": "undefined"
        ] {
            XCTAssertEqual(all.evaluateScript(expression)?.toString(), expected, expression)
        }
        all.evaluateScript("chrome.contentSettings.camera.get({primaryUrl: 'https://a.example/'}).then(value => globalThis.got = value.setting);")
        XCTAssertEqual(all.evaluateScript("got")?.toString(), "allow")
        XCTAssertTrue(all.evaluateScript("asked[0]")?.toString().contains("op=settings.content.get") == true)
        XCTAssertEqual(all.evaluateScript("(() => { try { chrome.power.requestKeepAwake('forever'); return 'ok'; } catch (e) { return e.name; } })()")?
            .toString(), "TypeError", "an unknown level fails at once, as Chrome's schema check does")

        let none = try extensionContext(["storage"])
        for namespace in ["contentSettings", "privacy", "proxy", "fontSettings", "system", "power", "idle", "tts", "ttsEngine"] {
            XCTAssertEqual(none.evaluateScript("typeof chrome.\(namespace)")?.toString(), "undefined", namespace)
        }
    }
}
