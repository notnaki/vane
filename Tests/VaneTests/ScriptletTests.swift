import JavaScriptCore
import XCTest
@testable import vane
import VaneCore

/// Windowless: parsing is pure, and the library runs in a bare JSContext with small stubs
/// for the browser globals it touches. DOM scriptlets are covered by BlockerWebKitTests.
final class ScriptletTests: XCTestCase {
    func testParsesHostsEntitiesExceptionsAndArguments() {
        XCTAssertEqual(Scriptlets.parse("Example.com,~sub.example.com##+js(set, a.b, true)"),
                       .rule(.init(include: ["example.com"], exclude: ["sub.example.com"], call: ["set-constant", "a.b", "true"], exception: false)))
        XCTAssertEqual(Scriptlets.parse("google.*##+js(aopr.js, x)"),
                       .rule(.init(include: ["google.*"], exclude: [], call: ["abort-on-property-read", "x"], exception: false)))
        XCTAssertEqual(Scriptlets.parse("##+js(nowoif)"),
                       .rule(.init(include: [], exclude: [], call: ["window.open-defuser"], exception: false)))
        XCTAssertEqual(Scriptlets.parse("example.com#@#+js()"),
                       .rule(.init(include: ["example.com"], exclude: [], call: nil, exception: true)))
        XCTAssertEqual(Scriptlets.parse("example.com#@#+js(nostif, ad)"),
                       .rule(.init(include: ["example.com"], exclude: [], call: ["no-setTimeout-if", "ad"], exception: true)))
        XCTAssertEqual(Scriptlets.arguments(#"nostif, a\,b, '1, 2', /\d+/"#), ["nostif", "a,b", "1, 2", #"/\d+/"#])
        XCTAssertEqual(Scriptlets.parse("example.com##+js(trusted-replace-fetch-response, a, b)"), .unsupported("Unsupported scriptlet"))
        XCTAssertEqual(Scriptlets.parse("example.com##+js(foo)"), .unsupported("Unsupported scriptlet"))
        XCTAssertEqual(Scriptlets.parse("/example\\.com/##+js(set, a, 1)"), .unsupported("Scriptlet with unsupported hostnames"))
        XCTAssertEqual(Scriptlets.parse("#@#+js(set, a, 1)"), .unsupported("Generic or negated scriptlet exception"))
        XCTAssertEqual(Scriptlets.parse("example.com##+js()"), .unsupported("Unsupported scriptlet"))
        XCTAssertNil(Scriptlets.parse("example.com##.ad"))
    }

    func testConversionCountsSupportedAndUnsupportedScriptlets() {
        let result = Blocker.convert("||ads.example^\nexample.com##+js(set, a, true)\nexample.com##+js(foo)\n!#if ext_ublock\nexample.com##+js(set, b, 1)\n!#endif")
        XCTAssertEqual(result.rules, 2)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.reasonCounts["Unsupported scriptlet"], 1)
        XCTAssertEqual(result.reasonCounts["Conditional rule"], 1)
        XCTAssertTrue(result.scriptlets.contains("\nexample.com\t"))
        XCTAssertEqual(Blocker.convert("||ads.example^").scriptlets, "")
        XCTAssertNil(Scriptlets.source(table: "", siteExceptions: []))
    }

    // MARK: - Library

    private let stubs = #"""
    var window = globalThis;
    var log = [];
    function setTimeout(cb, ms) { log.push(['timeout', typeof cb === 'function' ? cb.toString() : cb, ms]); return 1; }
    function setInterval(cb, ms) { log.push(['interval', typeof cb === 'function' ? cb.toString() : cb, ms]); return 2; }
    function open(url) { return 'opened ' + url; }
    class EventTarget { addEventListener(type, fn) { log.push(['listen', type]); } }
    var target = new EventTarget();
    window.EventTarget = EventTarget;
    class Element extends EventTarget { constructor(c) { super(); this.c = c; } matches(s) { return s === '.' + this.c; } }
    function atob(s) { return s === 'YWRibG9jaw==' ? 'adblock' : ''; }
    class Headers { constructor(h) { this.m = {}; } delete(k) {} }
    class Response {
      constructor(body, init) { this.body = body; this.status = init.status; this.statusText = init.statusText; this.headers = new Headers(); }
      clone() { return this; }
      text() { return Promise.resolve(this.body); }
      json() { return Promise.resolve(JSON.parse(this.body)); }
    }
    var served = '{"ok":1,"adPlacements":[1]}';
    function fetch(url) { return Promise.resolve(new Response(served, { status: 200, statusText: 'OK' })); }
    class HTMLScriptElement {}
    var document = { currentScript: null };
    function URL(u) { this.hostname = u.replace(/^[a-z]+:\/\//, '').split(/[\/:]/)[0]; }
    var originalToString = setTimeout.toString(), nativeToString = Function.prototype.toString.toString();
    """#

    func testArgumentsTheLibraryWouldIgnoreAreUnsupported() {
        let unsupported = [
            "set, a, bogus", "set, a, 1, asFunction", "set, a, 1, 3", "set, , true", "set", "set, a, 99999",
            "aopr, a, b", "acs, a, b, c, d", "nostif, a, soon", "nowoif, ad, 10, obj",
            "no-fetch-if, ads, length:10", "no-fetch-if, ads, , opaque", "no-xhr-if, ads, bogus",
            "json-prune, a.[-].b", "json-prune, a.{-}.b", "json-prune, a, b, stack",
            "json-prune-fetch-response, a, , propsToMatch", "aeld, click, x, protect, 1", "rc, a, , later",
        ]
        for args in unsupported {
            XCTAssertEqual(Scriptlets.parse("example.com##+js(\(args))"), .unsupported("Unsupported scriptlet arguments"), args)
        }
        let supported = [
            "set, a, {}", "set, a, [], as, function", "set, a, -3", "set, a, ''", "acs, a, b, /cdn/",
            "nosiif, x, !1000", "nowoif, 0, ad", "no-fetch-if, ads, emptyArr", "aeld, click, x, elements, .ad",
            "json-prune-xhr-response, a, , propsToMatch, /api/", "ra, href, a.ad, stay",
        ]
        for args in supported {
            if case .unsupported(let why) = Scriptlets.parse("example.com##+js(\(args))") { XCTFail("\(args): \(why)") }
        }
        // An exception names a filter by its text, so its arguments are not checked.
        XCTAssertEqual(Scriptlets.parse("example.com#@#+js(set, a, bogus)"),
                       .rule(.init(include: ["example.com"], exclude: [], call: ["set-constant", "a", "bogus"], exception: true)))
    }

    func testSetConstantAcceptsOnlySmallIntegers() {
        for value in ["0", "32767", "-32767"] {
            guard case .rule = Scriptlets.parse("example.com##+js(set-constant, a, \(value))") else { XCTFail(value); continue }
        }
        for value in ["32768", "-32768", "\(Int.max)", "\(Int.min)", "-9223372036854775809"] {
            XCTAssertEqual(Scriptlets.parse("example.com##+js(set-constant, a, \(value))"),
                           .unsupported("Unsupported scriptlet arguments"), value)
        }
    }

    func testTableStopsGrowingAtItsLimit() {
        let pad = String(repeating: "x", count: 1000)
        let filters = (0..<2000).map { "site\($0).test##+js(set, v\($0)\(pad), true)" }.joined(separator: "\n")
        let result = Blocker.convert(filters)
        XCTAssertGreaterThan(result.reasonCounts["Scriptlet table full"] ?? 0, 0)
        XCTAssertEqual((result.reasonCounts["Scriptlet table full"] ?? 0) + result.rules, 2000)
        XCTAssertLessThanOrEqual(result.scriptlets.utf8.count, Scriptlets.Table.limit)
        XCTAssertGreaterThan(result.scriptlets.utf8.count, Scriptlets.Table.limit * 9 / 10)
    }

    private func context(_ filters: String, host: String = "example.com", top: String? = nil,
                         siteExceptions: [String] = [], before: String = "") throws -> JSContext {
        let table = Blocker.convert(filters).scriptlets
        let source = try XCTUnwrap(Scriptlets.source(table: table, siteExceptions: siteExceptions))
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "")") }
        context.evaluateScript(stubs + before)
        let ancestors = top.map { "['https://\($0)']" } ?? "[]"
        context.evaluateScript("var location = { hostname: '\(host)', ancestorOrigins: \(ancestors) };")
        context.evaluateScript(source)
        return context
    }

    func testScrollUnlockStylesReachThePageAndOtherStylesDoNot() throws {
        let filters = "example.com,b.example##body,html:style(overflow: auto !important; position: initial !important;)"
        let sheets = "document.adoptedStyleSheets = []; class CSSStyleSheet { replaceSync(css) { this.css = css; } }"
        let page = try context(filters, before: sheets)
        XCTAssertEqual(eval(page, "document.adoptedStyleSheets.map(s => s.css).join()").toString(),
                       "@layer { body,html { overflow: auto !important; position: initial !important; } }")
        XCTAssertEqual(eval(try context(filters, host: "other.example", before: sheets), "document.adoptedStyleSheets.length").toInt32(), 0)
        let excepted = filters + "\nb.example#@#body,html:style(overflow: auto !important; position: initial !important;)"
        XCTAssertEqual(eval(try context(excepted, host: "b.example", before: sheets), "document.adoptedStyleSheets.length").toInt32(), 0)
        XCTAssertEqual(eval(try context(excepted, before: sheets), "document.adoptedStyleSheets.length").toInt32(), 1)
        for exception in ["#@##app:style(overflow: auto !important)", "a.example#@##app:style(overflow: auto !important)"] {
            let lines = "a.example###app:style(overflow: auto !important)\n" + exception
            XCTAssertEqual(eval(try context(lines, host: "a.example", before: sheets), "document.adoptedStyleSheets.length").toInt32(), 0, exception)
        }
        let refused = ["##body:style(overflow: auto !important)", "~a.example##body:style(overflow: auto !important)",
                       "a.example##.ad:style(height: 0 !important)", "a.example##.ad:style(overflow: hidden)", "a.example##body:style(overflow: auto; background: url(//b.example/x))",
                       "a.example##body{}p:style(overflow: auto !important)", "a.example##+js(style, body)"]
        for line in refused { XCTAssertEqual(Blocker.convert(line).skipped, 1, line) }
    }

    private func eval(_ context: JSContext, _ script: String) -> JSValue {
        context.exceptionHandler = nil
        return context.evaluateScript(script)
    }

    func testHostnameMatchingCoversSubdomainsEntitiesAndGenericFilters() throws {
        let filters = "example.com##+js(set, hit, true)\ngoogle.*##+js(set, entity, 1)\n##+js(set, generic, 2)"
        XCTAssertTrue(eval(try context(filters, host: "www.example.com"), "window.hit === true && window.generic === 2").toBool())
        XCTAssertTrue(eval(try context(filters, host: "notexample.com"), "window.hit").isUndefined)
        XCTAssertEqual(eval(try context(filters, host: "www.google.co.uk"), "window.entity").toInt32(), 1)
        XCTAssertTrue(eval(try context(filters, host: "google"), "window.entity").isUndefined)
        // Every bucket: the page script's hash must agree with the Swift one.
        let many = (0..<300).map { "site\($0).test##+js(set, v\($0), \($0))" }.joined(separator: "\n")
        for i in [0, 1, 77, 150, 299] {
            XCTAssertEqual(eval(try context(many, host: "www.site\(i).test"), "window.v\(i)").toInt32(), Int32(i))
        }
    }

    func testExceptionsNegationsAndSiteExceptionsDisableScriptlets() throws {
        let filters = "example.com,~skip.example.com##+js(set, a, true)\nexample.com##+js(set, b, true)\n"
            + "off.example.com#@#+js(set-constant, b, true)\nnone.example.com#@#+js()"
        XCTAssertEqual(eval(try context(filters), "[window.a, window.b]").toArray() as? [Bool], [true, true])
        XCTAssertEqual(eval(try context(filters, host: "skip.example.com"), "[window.a === undefined, window.b]").toArray() as? [Bool], [true, true])
        XCTAssertEqual(eval(try context(filters, host: "off.example.com"), "[window.a, window.b === undefined]").toArray() as? [Bool], [true, true])
        XCTAssertTrue(eval(try context(filters, host: "none.example.com"), "window.a === undefined && window.b === undefined").toBool())
        XCTAssertTrue(eval(try context(filters, siteExceptions: ["example.com"]), "window.a === undefined").toBool())
        // A frame follows the top-level page's site exception, like the content rules.
        XCTAssertTrue(eval(try context(filters, top: "allowed.test", siteExceptions: ["allowed.test"]), "window.a === undefined").toBool())
        XCTAssertTrue(eval(try context(filters, top: "other.test", siteExceptions: ["allowed.test"]), "window.a").toBool())
    }

    func testSetConstantTrapsChainsAndStepsBackForOtherTypes() throws {
        let c = try context("example.com##+js(set, ytcfg.ads.on, false)\nexample.com##+js(set, flag, true)\nexample.com##+js(set, fn, noopFunc)")
        XCTAssertFalse(eval(c, "window.ytcfg = { ads: { on: true } }; ytcfg.ads.on").toBool())
        XCTAssertTrue(eval(c, "window.flag = false; flag").toBool())
        XCTAssertEqual(eval(c, "window.flag = 'page'; flag").toString(), "page")
        XCTAssertTrue(eval(c, "typeof fn === 'function' && fn() === undefined").toBool())
    }

    func testTrappedPropertiesStayHiddenFromEnumerationAndPageRedefinition() throws {
        let c = try context("example.com##+js(set, Object.prototype.adsOff, true)\nexample.com##+js(set, cfg.ads, false)\n"
            + "example.com##+js(set, frozen.x, true)\nexample.com##+js(set, fixed, 1)\nexample.com##+js(aopr, readTrap)")
        XCTAssertTrue(eval(c, "({}).adsOff === true && Object.keys({}).length === 0 && (() => { for (const k in {}) return false; return true })()").toBool())
        XCTAssertTrue(eval(c, "!Object.keys(globalThis).some(k => ['cfg', 'frozen', 'fixed', 'readTrap'].includes(k))").toBool())
        XCTAssertTrue(eval(c, "window.cfg = { ads: true, other: 1 }; cfg.ads === false && Object.keys(cfg).join() === 'ads,other'").toBool())
        XCTAssertTrue(eval(c, "try { Object.defineProperty(window, 'fixed', { value: 2 }) } catch (e) {} fixed === 1").toBool())
        // An intermediate link the trap cannot extend must not break the page's assignment.
        XCTAssertTrue(eval(c, "try { window.frozen = Object.freeze({}); frozen.x === undefined } catch (e) { false }").toBool())
    }

    func testSetConstantObjectArrayAndAsValues() throws {
        let c = try context("example.com##+js(set, o, {})\nexample.com##+js(set, arr, [])\nexample.com##+js(set, f, true, as, function)\n"
            + "example.com##+js(set, cb, 1, as, callback)")
        XCTAssertTrue(eval(c, "typeof o === 'object' && Object.keys(o).length === 0 && Array.isArray(arr) && arr.length === 0").toBool())
        XCTAssertTrue(eval(c, "f() === true && cb()() === 1").toBool())
    }

    func testAbortCurrentScriptMatchesScriptTextAndContext() throws {
        let c = try context("example.com##+js(acs, any)\nexample.com##+js(acs, byText, adblock)\nexample.com##+js(acs, byContext, , /cdn\\.test/)")
        _ = eval(c, "window.any = 1; window.byText = 2; window.byContext = 3;")
        func aborts(_ src: String, _ text: String, _ prop: String) -> Bool {
            eval(c, """
                (() => { const s = new HTMLScriptElement(); s.src = '\(src)'; s.text = '\(text)'; document.currentScript = s;
                try { \(prop); return false } catch (e) { return true } finally { document.currentScript = null } })()
                """).toBool()
        }
        XCTAssertTrue(aborts("https://ads.test/x.js", "", "any"), "an empty needle matches external scripts")
        XCTAssertTrue(aborts("", "harmless", "any"))
        XCTAssertFalse(aborts("https://adblock.test/x.js", "", "byText"), "the needle never tests the URL")
        XCTAssertTrue(aborts("", "detect adblock", "byText"))
        XCTAssertTrue(aborts("data:text/javascript;base64,YWRibG9jaw==", "", "byText"))
        XCTAssertTrue(aborts("data:text/javascript,detect%20adblock", "", "byText"))
        XCTAssertTrue(aborts("https://cdn.test/a.js", "", "byContext"))
        XCTAssertFalse(aborts("https://other.test/a.js", "", "byContext"))
        XCTAssertFalse(aborts("", "inline", "byContext"))
        XCTAssertTrue(eval(c, "any === 1").toBool(), "no current script: no abort")
    }

    func testAbortErrorsAreUnbrandedAndSwallowed() throws {
        let c = try context("example.com##+js(aopr, trap)")
        XCTAssertTrue(eval(c, "try { trap; '' } catch (e) { e.message }").toString().allSatisfy { $0.isLetter || $0.isNumber })
        XCTAssertFalse(eval(c, "try { trap; '' } catch (e) { e.message }").toString().hasPrefix("vane"))
        XCTAssertTrue(eval(c, "log.some(e => e[0] === 'listen' && e[1] === 'error')").toBool())
    }

    func testFramesWithoutAHostUseTheirParent() throws {
        XCTAssertTrue(eval(try context("example.com##+js(set, hit, true)", host: "", top: "www.example.com"), "window.hit === true").toBool())
    }

    func testAbortScriptletsThrowOnTheirTrigger() throws {
        let c = try context("example.com##+js(aopr, ads.read)\nexample.com##+js(aopw, written)\nexample.com##+js(acs, guarded, adblock)")
        XCTAssertTrue(eval(c, "window.ads = {}; try { ads.read; false } catch (e) { e instanceof ReferenceError }").toBool())
        XCTAssertTrue(eval(c, "try { window.written = 1; false } catch (e) { e instanceof ReferenceError }").toBool())
        XCTAssertTrue(eval(c, "window.guarded = 5; guarded === 5").toBool())
        XCTAssertTrue(eval(c, """
            const s = new HTMLScriptElement(); s.src = ''; s.text = 'detect adblock';
            document.currentScript = s;
            let thrown; try { guarded; thrown = false } catch (e) { thrown = true }
            s.text = 'harmless'; thrown && guarded === 5
            """).toBool())
    }

    func testTimerListenerAndOpenDefusersKeepNativeLookingFunctions() throws {
        let c = try context("example.com##+js(nostif, adblock)\nexample.com##+js(nosiif, , 1000)\n"
            + "example.com##+js(aeld, scroll, track)\nexample.com##+js(nowoif, /popunder/)")
        _ = eval(c, "setTimeout(function () { 'adblock' }, 5); setTimeout(function () { 'fine' }, 5); setInterval(function () { 'gone' }, 1000); setInterval(function () { 'kept' }, 50)")
        let log = eval(c, "log.filter(e => !(e[0] === 'listen' && e[1] === 'error')).map(e => e.join('|'))").toArray() as? [String] ?? []
        XCTAssertEqual(log.count, 4)
        XCTAssertFalse(log[0].contains("adblock"))
        XCTAssertTrue(log[1].contains("fine"))
        XCTAssertFalse(log[2].contains("gone"))
        XCTAssertTrue(log[3].contains("kept"))
        XCTAssertTrue(eval(c, "log = []; target.addEventListener('scroll', function () { track() }); target.addEventListener('scroll', function () {}); log.length === 1").toBool())
        let e = try context("example.com##+js(aeld, click, , elements, .ad)")
        XCTAssertTrue(eval(e, "log = []; new Element('ad').addEventListener('click', () => {}); new Element('nav').addEventListener('click', () => {}); target.addEventListener('click', () => {}); log.length === 2").toBool())
        XCTAssertTrue(eval(c, "open('https://x.test/popunder') === null && open('https://x.test/ok') === 'opened https://x.test/ok'").toBool())
        XCTAssertTrue(eval(c, "setTimeout.toString() === originalToString && Function.prototype.toString.toString() === nativeToString").toBool())
        XCTAssertEqual(eval(c, "setTimeout.name").toString(), "setTimeout")
    }

    func testJSONPruneAndFetchScriptlets() throws {
        let c = try context("example.com##+js(json-prune, ads x.[].ad, ok)\n"
            + "example.com##+js(json-prune-fetch-response, adPlacements, , propsToMatch, /player)\n"
            + "example.com##+js(no-fetch-if, url:/pagead/ method:GET, emptyObj)")
        XCTAssertEqual(eval(c, #"JSON.stringify(JSON.parse('{"ok":1,"ads":2,"x":[{"ad":1,"b":2}]}'))"#).toString(), #"{"ok":1,"x":[{"b":2}]}"#)
        XCTAssertEqual(eval(c, #"JSON.stringify(JSON.parse('{"ads":2}'))"#).toString(), #"{"ads":2}"#, "needle path absent")
        _ = eval(c, "fetch('https://e.test/player?id=1').then(r => r.text()).then(t => window.player = t); fetch('https://e.test/other').then(r => r.text()).then(t => window.other = t); fetch('https://e.test/pagead/x').then(r => r.text()).then(t => window.prevented = t)")
        XCTAssertEqual(eval(c, "window.player").toString(), #"{"ok":1}"#)
        XCTAssertEqual(eval(c, "window.other").toString(), #"{"ok":1,"adPlacements":[1]}"#)
        XCTAssertEqual(eval(c, "window.prevented").toString(), "{}")
    }

    func testMalformedArgumentsAreContainedPerScriptlet() throws {
        let c = try context("example.com##+js(nostif, /[/)\nexample.com##+js(set, , bogus)\nexample.com##+js(set)\n"
            + "example.com##+js(rc, a, ::bad)\nexample.com##+js(set, ok, true)")
        XCTAssertTrue(eval(c, "window.ok === true").toBool())
        XCTAssertTrue(eval(c, "setTimeout.toString() === originalToString").toBool())
    }
}
