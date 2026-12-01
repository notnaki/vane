import AppKit
import AVFoundation
import JavaScriptCore
import XCTest
@testable import vane

/// `contentSettings`, `ChromeSetting`s (privacy, proxy, fontSettings), system information,
/// `idle`, `i18n.detectLanguage` and `tts`: the host's rules, and what the injected script
/// gives an extension. No WebKit, no window, no real preference.
@MainActor final class ExtensionSettingsSystemTests: XCTestCase {
    private var suite: String!
    private var savedDefaults: UserDefaults!
    private var savedSettings: [String: ExtensionChromeSettings.Setting]!

    override func setUp() {
        super.setUp()
        suite = "vane.tests.extension-settings.\(UUID())"
        savedDefaults = ExtensionChromeSettings.defaults
        savedSettings = ExtensionChromeSettings.settings
        ExtensionChromeSettings.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        ExtensionChromeSettings.defaults = savedDefaults
        ExtensionChromeSettings.settings = savedSettings
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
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

    func testProxyConfigurationsVaneCanApply() throws {
        func check(_ value: [String: Any]) throws -> [String: Any] { try ExtensionChromeSettings.proxy(value) as? [String: Any] ?? [:] }
        XCTAssertEqual(try check(["mode": "system"])["mode"] as? String, "system")
        for mode in ["pac_script", "auto_detect", "nonsense"] { XCTAssertThrowsError(try check(["mode": mode]), mode) }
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
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["singleProxy": ["host": "a.example"], "bypassList": ["<local>"]]]))
        XCTAssertThrowsError(try check(["mode": "fixed_servers", "rules": ["singleProxy": ["host": "a.example"], "bypassList": ["10.0.0.0/8"]]]))
        if ExtensionChromeSettings.systemProxyEnabled() { XCTAssertThrowsError(try check(["mode": "direct"])) }
        else { XCTAssertEqual(try check(["mode": "direct"])["mode"] as? String, "direct") }
    }

    func testSystemInformationAndLanguage() async {
        let cpu = ExtensionSystem.cpu()
        XCTAssertGreaterThan(cpu["numOfProcessors"] as? Int ?? 0, 0)
        XCTAssertFalse((cpu["modelName"] as? String ?? "").isEmpty)
        let memory = ExtensionSystem.memory()
        XCTAssertGreaterThan(memory["capacity"] as? Double ?? 0, memory["availableCapacity"] as? Double ?? .infinity)
        let storage = await ExtensionSystem.storage()
        XCTAssertFalse(storage.isEmpty)
        let layout = ExtensionSystem.layout()
        XCTAssertEqual(layout.count, NSScreen.screens.count)
        XCTAssertEqual(layout.filter { $0["parentId"] as? String == "" }.count, min(1, layout.count), "one root: the main display")
        XCTAssertEqual(ExtensionSystem.threshold(5), 15, "Chrome's floor")
        XCTAssertEqual(ExtensionSystem.threshold(nil), 60)
        XCTAssertTrue(["active", "idle", "locked"].contains(ExtensionSystem.idleState(threshold: 15)))
        let french = ExtensionSystem.detectLanguage("Bonjour tout le monde, comment allez-vous aujourd'hui ?")
        XCTAssertEqual((french["languages"] as? [[String: Any]])?.first?["language"] as? String, "fr")
        XCTAssertEqual(french["isReliable"] as? Bool, true)
        let chinese = ExtensionSystem.detectLanguage("你好，世界。今天天气很好。")
        XCTAssertEqual((chinese["languages"] as? [[String: Any]])?.first?["language"] as? String, "zh", "CLD's code")
        XCTAssertEqual((ExtensionSystem.detectLanguage("")["languages"] as? [Any])?.count, 0)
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

    func testTheScriptAddsOnlyDeclaredNamespacesWithChromesShape() throws {
        let all = try extensionContext(["contentSettings", "privacy", "proxy", "fontSettings", "system.cpu", "system.memory", "system.storage",
                                        "system.display", "power", "idle", "tts", "ttsEngine", "storage"])
        for (expression, expected) in [
            "typeof chrome.contentSettings.camera.set": "function",
            "chrome.contentSettings.CameraContentSetting.ASK": "ask",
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
