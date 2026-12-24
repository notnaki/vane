import AppKit
import CoreText
import WebKit
import XCTest
@testable import vane
@testable import VaneDevices
@testable import VaneExtensions
@testable import VaneSpaceTools

/// `EyeDropper` and `queryLocalFonts` as a real page sees them, in a real tab. The fixture picks
/// the colors itself and nothing shows a window; the fonts are ones every Mac has.
@MainActor final class DesignToolsWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var profile = UUID()
    private var tabs: [Tab] = []
    /// The magnifiers that came up, oldest first, each waiting for its color.
    private var samplers: [@MainActor (NSColor?) -> Void] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        DesignTools.armDelay = .zero
        DesignTools.samplerForTesting = { [unowned self] in samplers.append($0) }
    }

    override func tearDown() async throws {
        tabs.forEach { $0.tearDown() }
        tabs = []; samplers = []
        DesignTools.samplerForTesting = nil
        DesignTools.armDelay = SitePermissionPrompt.armDelay
        SitePermissions.resetAll(profileID: profile)
        server.stop()
        server = nil
    }

    private func load(_ path: String = "/design", isPrivate: Bool = false) async throws -> Tab {
        let tab = Tab(isPrivate: isPrivate, profileID: profile)
        tabs.append(tab)
        server.pages[path] = "<iframe srcdoc=\"<p>frame</p>\"></iframe>"
        let url = try server.url(path)
        tab.navigate(to: url)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        return tab
    }

    /// Runs as the body of an async function in the page. `clicked` stands in for a click or key
    /// Vane saw. A hung promise fails instead of stalling CI.
    private func js(_ tab: Tab, clicked: Bool = true, _ body: String) async throws -> String? {
        tab.userInputAt = clicked ? .now : nil
        return try await tab.web.callAsyncJavaScript("""
            const outcome = promise => promise.then(value => value.sRGBHex ?? 'ok:' + value.length, error => error.name);
            return await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('design fixture timed out')), 20000))]);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    /// Starts an `open()` the page keeps as `window[name]`, and waits for its magnifier.
    private func open(_ name: String, in tab: Tab, _ options: String = "") async throws {
        let before = samplers.count
        _ = try await js(tab, "window.\(name) = outcome(new EyeDropper().open(\(options))); return '';")
        try await compatibilityWait { self.samplers.count == before + 1 }
    }

    func testAColorReachesOnlyThePageThatAskedAndOnlyOncePicked() async throws {
        let tab = try await load()
        let shape = try await js(tab, """
            return [String(new EyeDropper()), EyeDropper.name, typeof frames[0].EyeDropper, typeof frames[0].queryLocalFonts].join(' ');
            """)
        XCTAssertEqual(shape, "[object EyeDropper] EyeDropper undefined undefined", "Only the main frame gets them")
        let eager = try await js(tab, clicked: false, """
            const raw = await webkit.messageHandlers.\(DesignTools.messageName).postMessage({ op: 'pick', id: 1 });
            return [await outcome(new EyeDropper().open()), raw.error[0]].join(' ');
            """)
        XCTAssertEqual(eager, "NotAllowedError NotAllowedError")
        XCTAssertTrue(samplers.isEmpty, "No magnifier without a click")

        try await open("first", in: tab)
        let second = try await js(tab, "return [await outcome(new EyeDropper().open()), await Promise.race([first, 'waiting'])].join(' ');")
        XCTAssertEqual(second, "InvalidStateError waiting", "The page hears nothing until the person picks")
        let other = try await load("/other")
        let elsewhere = try await js(other, "return outcome(new EyeDropper().open());")
        XCTAssertEqual(elsewhere, "OperationError", "Two pages never share one magnifier")
        samplers[0](NSColor(displayP3Red: 0.5, green: 0.25, blue: 0.75, alpha: 1))
        let picked = try await js(tab, "return first;")
        XCTAssertEqual(picked, "#893bc6", "A display's own color comes out in sRGB")

        try await open("cancelled", in: tab)
        samplers[1](nil)
        let cancelled = try await js(tab, clicked: false, "return [await cancelled, await outcome(new EyeDropper().open())].join(' ');")
        XCTAssertEqual(cancelled, "AbortError NotAllowedError", "One click opens it once")
        XCTAssertEqual(samplers.count, 2)
    }

    func testAnAbortedOrLeftPageHearsNothingMore() async throws {
        let tab = try await load()
        let early = try await js(tab, """
            window.stop = new AbortController();
            return [await outcome(new EyeDropper().open({ signal: AbortSignal.abort() })), await outcome(new EyeDropper().open({ signal: 1 }))].join(' ');
            """)
        XCTAssertEqual(early, "AbortError TypeError")
        XCTAssertTrue(samplers.isEmpty)

        try await open("aborted", in: tab, "{ signal: stop.signal }")
        let aborted = try await js(tab, "stop.abort(new RangeError('page')); return aborted;")
        XCTAssertEqual(aborted, "RangeError", "The signal's own reason")
        // macOS leaves the magnifier up. What is picked there belongs to nobody, not to the next open().
        try await open("next", in: tab)
        samplers[0](.red)
        samplers[1](.white)
        let next = try await js(tab, "return next;")
        XCTAssertEqual(next, "#ffffff")

        try await open("left", in: tab)
        DesignTools.endDocument(tabID: tab.id)
        let left = try await js(tab, "return left;")
        XCTAssertEqual(left, "AbortError")

        DesignTools.armDelay = .seconds(3600)
        try await open("rushed", in: tab)
        samplers[3](.red)
        let rushed = try await js(tab, "return rushed;")
        XCTAssertEqual(rushed, "AbortError", "A click already on its way as the magnifier appears picks nothing")
    }

    func testFontsNeedAPermissionThatIsRememberedAndTakenBack() async throws {
        let tab = try await load()
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        let state = "(await navigator.permissions.query({ name: 'local-fonts' })).state"
        let unanswered = try await js(tab, clicked: false, """
            window.answered = await navigator.permissions.query({ name: 'local-fonts' });
            window.changes = 0;
            answered.onchange = () => changes++;
            return [answered.name, answered.state, answered instanceof PermissionStatus, await outcome(queryLocalFonts()),
                    (await navigator.permissions.query({ name: 'camera' })).state].join(' ');
            """)
        XCTAssertEqual(unanswered, "local-fonts prompt true SecurityError prompt", "Only a click can ask; other names reach WebKit")
        // There is no window to ask in, so this is what Not Now gives.
        let dismissed = try await js(tab, "return [await outcome(queryLocalFonts()), \(state)].join(' ');")
        XCTAssertEqual(dismissed, "ok:0 prompt")

        SitePermissions.set(scope: scope, type: .localFonts, answer: true)
        XCTAssertEqual(SitePermissions.all(profileID: profile).map(\.what), ["Fonts"])
        let allowed = try await js(tab, clicked: false, """
            const fonts = await queryLocalFonts({ postscriptNames: ['Helvetica-Bold', 'No-Such-Font', 'Helvetica'] });
            window.font = fonts[1];
            const all = (await queryLocalFonts()).map(font => font.postscriptName);
            return [fonts.map(f => [f.postscriptName, f.family, f.style, f instanceof FontData].join(',')).join(' '), String(font),
                    all.length > 2 && all.every((name, i) => !i || all[i - 1] < name), answered.state, changes].join(' ');
            """)
        XCTAssertEqual(allowed, "Helvetica,Helvetica,Regular,true Helvetica-Bold,Helvetica,Bold,true [object FontData] true granted 1")

        SitePermissions.set(scope: scope, type: .localFonts, answer: false)
        let blocked = try await js(tab, "return [await font.blob().catch(e => e.name), await outcome(queryLocalFonts()), \(state), changes].join(' ');")
        XCTAssertEqual(blocked, "TypeError ok:0 denied 2")

        let secret = try await load("/private", isPrivate: true)
        let hidden = try await js(secret, "return \(state);")
        XCTAssertEqual(hidden, "prompt", "A private window starts without the profile's answers")
    }

    func testAFontFromACollectionIsAValidFontOfItsOwn() async throws {
        let tab = try await load()
        SitePermissions.set(scope: try XCTUnwrap(SitePermissions.scope(for: tab)), type: .localFonts, answer: true)
        // Both are in a .ttc, and the second takes more than one message.
        for name in ["Helvetica-Bold", "HiraginoSans-W3"] {
            let file = try XCTUnwrap(DesignTools.fontFile(name))
            XCTAssertEqual(DesignTools.checksum(file), 0xB1B0_AFBA, "What the whole of a sound font file adds up to")
            let faces = CTFontManagerCreateFontDescriptorsFromData(file as CFData) as? [CTFontDescriptor] ?? []
            XCTAssertEqual(faces.map { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }, [name])
            let read = try await js(tab, clicked: false, """
                const [font] = await queryLocalFonts({ postscriptNames: ['\(name)'] });
                const [blob] = await Promise.all([font.blob(), font.blob()]);
                const bytes = new Uint8Array(await blob.arrayBuffer());
                const face = await new FontFace('fixture', bytes.buffer).load();
                let sum = 0;
                for (const byte of bytes) sum = (sum * 31 + byte) >>> 0;
                return [blob.type, bytes.length, sum, face.status].join(' ');
                """)
            let sum = file.reduce(UInt32(0)) { $0 &* 31 &+ UInt32($1) }
            XCTAssertEqual(read, "application/octet-stream \(file.count) \(sum) loaded")
        }
        XCTAssertNil(DesignTools.fontFile("No-Such-Font"))
        let forged = try await js(tab, """
            const read = () => webkit.messageHandlers.\(DesignTools.messageName).postMessage({ op: 'blob', name: 'Helvetica', at: 0 });
            return (await Promise.all([read(), read()])).map(reply => reply.error ? reply.error[0] : 'read').join(' ');
            """)
        XCTAssertEqual(forged, "read TypeError", "One read at a time, whatever the page posts itself")
    }

    func testTheFontsPromptAndRowReadLikeTheOthersAndExtensionsCannotAnswerIt() throws {
        let scope = try XCTUnwrap(SitePermissions.Scope(url: URL(string: "https://draw.example"), profileID: profile))
        let prompt = SitePermissions.makePrompt(scope: scope, type: .localFonts)
        XCTAssertEqual(prompt.messageText, "Allow draw.example to use the fonts installed on your Mac?")
        XCTAssertFalse(prompt.informativeText.contains("macOS authorization"), "macOS has no say here")
        var model = SiteControlModel()
        model.host = "draw.example"
        model.localFonts = true
        XCTAssertEqual(model.rows.first { $0.id == .localFonts }?.control, .permission(true))
        XCTAssertEqual(model.settings.first { $0.id == .localFonts }?.value, "Allowed")
        XCTAssertThrowsError(try ExtensionContentSettings.answer("get", ["type": "localFonts", "details": ["primaryUrl": "https://draw.example"]],
                                                                 owner: "fixture", profileID: profile), "Chrome's contentSettings has no such type")
    }
}
