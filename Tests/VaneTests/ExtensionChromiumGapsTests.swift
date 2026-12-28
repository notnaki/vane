import JavaScriptCore
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// The host half of Vane's Chromium stand-ins: bridge requests, tab groups, and the
/// `chrome` alias on pages an extension lets message it.
@MainActor final class ExtensionChromiumGapsTests: XCTestCase {
    func testBridgeRequestsBelongToTheOwningExtensionOnly() throws {
        let base = URL(string: "webkit-extension://abc/")!
        let request = try XCTUnwrap(ExtensionChromiumGaps.Request(
            URL(string: "webkit-extension://abc/__vane_gaps__?op=group&args=%7B%22tabIds%22%3A%5B4%5D%7D"), base: base))
        XCTAssertEqual(request.operation, "group")
        XCTAssertEqual(request.arguments["tabIds"] as? [Int], [4])
        // As `URLSearchParams` writes it: a space is `+`, a plus `%2B`.
        let spaced = try XCTUnwrap(ExtensionChromiumGaps.Request(
            URL(string: "webkit-extension://abc/__vane_gaps__?op=ws.send&args=%7B%22data%22%3A%22a+b%2Bc%22%7D"), base: base))
        XCTAssertEqual(spaced.operation, "ws.send")
        XCTAssertEqual(spaced.arguments["data"] as? String, "a b+c")
        XCTAssertNil(ExtensionChromiumGaps.Request(URL(string: "webkit-extension://other/__vane_gaps__?op=groups"), base: base))
        XCTAssertNil(ExtensionChromiumGaps.Request(URL(string: "webkit-extension://abc/page.html?op=groups"), base: base))
        XCTAssertNil(ExtensionChromiumGaps.Request(URL(string: "webkit-extension://abc/__vane_gaps__"), base: base))
        XCTAssertEqual(ExtensionChromiumGaps.reply(.success(3)), #"[vane-gaps] {"value":3}"#)
        XCTAssertEqual(ExtensionChromiumGaps.reply(.failure(ExtensionHost.Failure("No."))), #"[vane-gaps] {"error":"No."}"#)
    }

    func testCookieInvalidationKeepsListenerIdentityAndRealChangeRecords() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JS exception") }
        js.evaluateScript("""
            const listeners = new Set(), changes = [];
            const onChanged = {addListener(f){listeners.add(f)}, removeListener(f){listeners.delete(f)},
                               hasListener(f){return listeners.has(f)}};
            globalThis.chrome = {runtime:{getManifest:()=>({manifest_version:3, permissions:['cookies']})},cookies:{onChanged}};
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let result = js.evaluateScript("""
            const receive = ({cookie}) => changes.push(cookie?.name ?? 'invalidate');
            onChanged.addListener(receive);
            onChanged.addListener(receive);
            const registered = onChanged.hasListener(receive);
            for (const listener of listeners) { listener(); listener({cookie:{name:'example'}}); }
            onChanged.removeListener(receive);
            [registered, ...changes, onChanged.hasListener(receive), listeners.size].join(',')
            """)?.toString()
        XCTAssertEqual(result, "true,invalidate,example,false,0")
    }

    func testWorkerFallbackIsLimitedToFailedLocalBootstrapScripts() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JS exception") }
        js.evaluateScript("""
            const events = {}, controller = {}, sw = Object.create({controller, ready: {active:controller}});
            globalThis.navigator = {serviceWorker:sw};
            globalThis.location = {origin:'safari-web-extension://abc'};
            globalThis.document = {readyState:'loading', vaneClaudeFrame:true};
            globalThis.addEventListener = (name, f) => events[name] = f;
            globalThis.removeEventListener = name => delete events[name];
            globalThis.HTMLScriptElement = class {constructor(src){this.src=src}};
            globalThis.URL = class {constructor(src){this.origin=src.split('/').slice(0,3).join('/');this.search=src.split('?')[1]}};
            globalThis.chrome = {runtime:{getManifest:()=>({manifest_version:3,background:{service_worker:'worker.js'}}),
                                         getURL:path=>location.origin+'/'+path}};
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let result = js.evaluateScript("""
            const fail = src => {events.error({target:new HTMLScriptElement(src),isTrusted:true});return sw.controller===controller};
            const states = [fail('https://other.example/file?q'),fail(location.origin+'/static.js'),
                            fail(location.origin+'/data?q'),sw.ready.active===controller];
            events.DOMContentLoaded();
            [...states,sw.controller===controller,!events.error].join(',')
            """)?.toString()
        XCTAssertEqual(result, "true,true,false,true,true,true")
    }

    func testNativeFetchReceivesTheBodyOfAPreconstructedRequest() async throws {
        TestEnvironment.prepare()
        let web = WKWebView()
        let result = try await web.callAsyncJavaScript("""
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3}), getURL: path => 'webkit-extension://abc/' + path, id: 'abc'},
              tabs: {create: () => Promise.reject(new Error('unused'))}
            };
            // Use WebKit's real Request transfer semantics without sending anything.
            globalThis.fetch = async (input, init) => new Request(input, init).text();
            \(ExtensionChromiumGaps.script)
            if (!fetch.vane) throw Error('fetch wrapper not installed');
            const request = new Request('https://example.test/items', {method: 'POST', body: 'fixture'});
            return await fetch(request);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "fixture")
    }

    func testACredentialedFetchCarriesOnlyItsOwnSitesCookies() throws {
        func cookie(_ name: String, _ domain: String, _ path: String = "/", secure: Bool = false) -> HTTPCookie {
            var fields: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: path]
            if secure { fields[.secure] = "TRUE" }
            return HTTPCookie(properties: fields)!
        }
        let all = [cookie("site", ".claude.ai"), cookie("api", "claude.ai", "/api"), cookie("other", "evil.example"),
                   cookie("safe", "claude.ai", secure: true)]
        func names(_ url: String) -> Set<String> { Set(ExtensionHost.cookies(all, for: URL(string: url)!).map(\.name)) }
        XCTAssertEqual(names("https://claude.ai/api/x"), ["site", "api", "safe"])
        XCTAssertEqual(names("https://claude.ai/apix"), ["site", "safe"], "A path matches on a / boundary")
        XCTAssertEqual(Set(ExtensionHost.cookies([cookie("slash", "claude.ai", "/api/")], for: URL(string: "https://claude.ai/api/")!).map(\.name)),
                       ["slash"], "A trailing slash is part of the path")
        XCTAssertEqual(names("http://claude.ai/"), ["site"], "A secure cookie goes over https only")
        XCTAssertEqual(names("https://evil.example/"), ["other"], "A redirect's next hop gets only its own cookies")
        XCTAssertEqual(ExtensionHost.cookies([cookie("local", "localhost", secure: true)], for: URL(string: "http://localhost:3000/")!).map(\.name),
                       ["local"], "The local machine counts as secure")
    }

    func testACredentialedFetchKeepsOnlyCookiesItsResponderMaySet() {
        func kept(_ header: String, from url: String) -> Set<String> {
            let url = URL(string: url)!
            XCTAssertFalse(HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).isEmpty, header)
            return Set(ExtensionHost.storable(["Set-Cookie": header], from: url).map(\.name))
        }
        XCTAssertEqual(kept("a=1; Path=/", from: "https://shop.example.com/x"), ["a"], "Host-only")
        XCTAssertEqual(kept("a=1; Domain=example.com; Path=/", from: "https://shop.example.com/x"), ["a"], "Parent domain")
        XCTAssertEqual(kept("a=1; Domain=shop.example.com", from: "https://shop.example.com/x"), ["a"])
        XCTAssertEqual(kept("a=1; Domain=other.example; Path=/", from: "https://shop.example.com/x"), [], "Another site")
        XCTAssertEqual(kept("a=1; Domain=.com; Path=/", from: "https://shop.example.com/x"), [], "A top-level domain")
        XCTAssertEqual(kept("a=1; Domain=co.uk; Path=/", from: "https://shop.example.co.uk/x"), [], "A shared second level")
        XCTAssertEqual(kept("a=1; Domain=1.1; Path=/", from: "http://10.0.1.1/x"), [], "An address has no parent")
        let secure = HTTPCookie(properties: [.name: "a", .value: "1", .domain: "example.com", .path: "/", .secure: "TRUE"])!
        XCTAssertTrue(ExtensionHost.storable([secure], from: URL(string: "http://example.com/x")!, explicitRootPath: []).isEmpty,
                      "Secure needs https")
        for local in ["http://localhost:8080/x", "http://127.0.0.1:8080/x"] {
            XCTAssertEqual(ExtensionHost.storable(["Set-Cookie": "a=1; Secure; Path=/"], from: URL(string: local)!).map(\.name),
                           ["a"], "The local machine counts as secure")
        }
        XCTAssertEqual(kept("__Secure-a=1", from: "https://example.com/x"), [])
        XCTAssertEqual(kept("__Secure-a=1; Secure", from: "https://example.com/x"), ["__Secure-a"])
        XCTAssertEqual(kept("__Host-a=1; Secure; Path=/x", from: "https://example.com/x"), [])
        XCTAssertEqual(kept("__Host-a=1; Secure; Path=/; Domain=example.com", from: "https://example.com/x"), [])
        XCTAssertEqual(kept("__Host-a=1; Secure; Path=/", from: "https://example.com/x"), ["__Host-a"])
        XCTAssertEqual(kept("__Host-a=1; Secure", from: "https://example.com/x"), [], "__Host- needs Path=/ written out")
        XCTAssertEqual(kept("__Host-a=1; Secure", from: "https://example.com/"), [])
        XCTAssertEqual(kept("__Host-a=1; Path=/; Secure", from: "https://example.com/a/b"), ["__Host-a"])
    }

    func testChromeAliasOnlyOnPagesAnExtensionListsForMessaging() throws {
        XCTAssertNil(ExtensionChromiumGaps.webPageScript([("a", ["name": "No pages"])]))
        let script = try XCTUnwrap(ExtensionChromiumGaps.webPageScript([
            ("fcoeoabgfenejglbffodgkkbkcdhcgfn", ["externally_connectable": ["matches": ["https://claude.ai/*", "https://*.claude.ai/*"]]]),
            ("b", ["name": "No pages"])
        ]))
        XCTAssertTrue(script.contains("globalThis.browser"))
        XCTAssertTrue(script.contains("location.href.split('#')[0]"), "a fragment never stops a page matching")
        XCTAssertTrue(script.contains("fcoeoabgfenejglbffodgkkbkcdhcgfn"))
        XCTAssertTrue(script.contains("Receiving end does not exist"), "an extension that isn't installed fails, as in Chrome")
        func matches(_ pattern: String, _ url: String) throws -> Bool {
            let regex = try NSRegularExpression(pattern: XCTUnwrap(ExtensionChromiumGaps.pageRegex(pattern)))
            return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
        XCTAssertTrue(try matches("https://claude.ai/*", "https://claude.ai/oauth/authorize?x=1"))
        XCTAssertTrue(try matches("https://*.claude.ai/*", "https://claude.ai/new"))
        XCTAssertTrue(try matches("https://*.claude.ai/*", "https://a.b.claude.ai/"))
        XCTAssertTrue(try matches("*://example.com/app*", "http://example.com:8080/app/1"))
        XCTAssertNil(ExtensionChromiumGaps.webPageScript([("a", ["externally_connectable": ["matches": ["*://*/*"]]])]), "never every site")
        XCTAssertFalse(try matches("https://*.claude.ai/*", "https://evilclaude.ai/"))
        XCTAssertFalse(try matches("https://claude.ai/*", "https://claude.ai.evil.test/"))
        XCTAssertFalse(try matches("https://claude.ai/*", "http://claude.ai/"))
        XCTAssertFalse(try matches("https://example.com/app*", "https://example.com/other"))
        for invalid in ["<all_urls>", "ftp://a.example/*", "https://a.*.example/*", "https://", "https://*/*", "*://*/*", "*://*.com/*"] {
            XCTAssertNil(ExtensionChromiumGaps.pageRegex(invalid), invalid)
        }
    }

    func testDevToolsPageAndOffscreenGetChromesMissingMembers() throws {
        // The stand-in script, run against WebKit's devtools shape: panels.create, themeName,
        // inspectedWindow and network.onNavigated are WebKit's; the rest are Vane's.
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const event = () => ({addListener() {}, removeListener() {}, hasListener: () => false});
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3, permissions: ['offscreen']}), getURL: path => 'webkit-extension://abc' + path, id: 'abc'},
              tabs: {create: () => Promise.reject(new Error('unused'))},
              devtools: {panels: {create() {}, themeName: 'dark', onThemeChanged: event()}, network: {onNavigated: event()},
                         inspectedWindow: {eval: expression => Promise.resolve(expression === 'refused' ? undefined : [expression, expression === 'thrown' ? {isExceptionKey: true, valueKey: 'boom'} : undefined]), reload() {}, tabId: 4}}
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let answer = js.evaluateScript("""
            [typeof chrome.devtools.panels.elements.onSelectionChanged.addListener, typeof chrome.devtools.panels.sources.onSelectionChanged.addListener,
             typeof chrome.devtools.panels.elements.createSidebarPane, typeof chrome.devtools.network.onRequestFinished.addListener,
             typeof chrome.devtools.network.getHAR, chrome.devtools.panels.themeName, chrome.offscreen.Reason.CLIPBOARD,
             typeof chrome.offscreen.createDocument, typeof chrome.offscreen.closeDocument].join(',')
            """)?.toString()
        XCTAssertEqual(answer, "function,function,undefined,function,undefined,dark,CLIPBOARD,function,function")
        // Chrome's eval callback shape, also when WebKit refuses (no access to the site).
        js.evaluateScript("""
            globalThis.evals = [];
            for (const expression of ['ok', 'thrown', 'refused'])
              chrome.devtools.inspectedWindow.eval(expression, (value, exception) => evals.push([value, exception?.isException, exception?.value, exception?.isError].join('|')));
            """)
        XCTAssertEqual(js.evaluateScript("evals.join(',')")?.toString(), "ok|||,thrown|true|boom|,|||true")
    }

    func testScriptingNormalizesRelativePackagePathsBeforeNativeValidation() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const scripting = {
              registerContentScripts(scripts, callback) { return callback(scripts[0]); },
              updateContentScripts(scripts) { return scripts[0]; },
              executeScript(options) { return options; }
            };
            globalThis.chrome = {runtime: {getManifest: () => ({manifest_version: 3})}, scripting};
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let paths = js.evaluateScript("""
            const original = {id: 'fixture', js: ['./nested/file.js', './../outside.js'], css: ['././style.css']};
            const registered = chrome.scripting.registerContentScripts([original], value => value);
            const updated = chrome.scripting.updateContentScripts([original]);
            const executed = chrome.scripting.executeScript({target: {tabId: 7}, files: ['./script.js']});
            [registered.js[0], registered.js[1], registered.css[0], updated.id,
             original.js[0], executed.target.tabId, executed.files[0]].join(',')
            """)?.toString()
        XCTAssertEqual(paths, "nested/file.js,./../outside.js,style.css,fixture,./nested/file.js,7,script.js")
    }

    func testDownloadsPermissionProbesUseRequiredGrantsAndNativeOriginChecks() throws {
        for required in [[], ["downloads"], ["downloads", "downloads.open"], ["downloads.open"]] as [[String]] {
            let js = try XCTUnwrap(JSContext())
            js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JS exception") }
            let names = String(decoding: try JSONEncoder().encode(required), as: UTF8.self)
            js.evaluateScript("""
                const results = {};
                globalThis.queueMicrotask ??= task => Promise.resolve().then(task);
                globalThis.chrome = {
                  runtime: {getManifest: () => ({manifest_version:3,permissions:\(names),optional_permissions:['downloads']})},
                  permissions: {contains({permissions, origins}) {
                    if (permissions.some(name => name !== 'tabs')) throw Error('native validation');
                    return Promise.resolve(!origins);
                  }}
                };
                """)
            js.evaluateScript(ExtensionChromiumGaps.script)
            js.evaluateScript("""
                chrome.permissions.contains({permissions:['downloads','tabs']}).then(ok => results.base = ok);
                chrome.permissions.contains({permissions:['downloads.open']}, ok => results.open = ok);
                chrome.permissions.contains({permissions:['downloads'],origins:['https://example.test/*']}).then(ok => results.site = ok);
                try { chrome.permissions.contains({permissions:['downloads','invalid']}); }
                catch (e) { results.invalid = e.message; }
                """)
            XCTAssertEqual(js.evaluateScript("results.base")?.toBool(), required.contains("downloads"))
            XCTAssertEqual(js.evaluateScript("results.open")?.toBool(), required.count == 2)
            XCTAssertEqual(js.evaluateScript("results.site === false")?.toBool(), true)
            XCTAssertEqual(js.evaluateScript("results.invalid")?.toString(), "native validation")
        }
    }

    func testBlockingPermissionProbeKeepsValidationForOtherInputs() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const calls = [], results = [];
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3})},
              permissions: {contains(details) {
                if (details.permissions.some(name => ['webRequestBlocking', 'bad-permission'].includes(name)))
                  throw new Error('Unsupported permission name');
                calls.push(details);
                return Promise.resolve(true);
              }}
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            chrome.permissions.contains({permissions: ['webRequestBlocking', 'tabs'], origins: ['https://example.test/*']})
              .then(value => results.push(['promise', value]));
            chrome.permissions.contains({permissions: ['webRequestBlocking']}, value => results.push(['callback', value]));
            chrome.permissions.contains({permissions: ['privacy']}).then(value => results.push(['privacy', value]));
            chrome.permissions.contains({permissions: ['storage']});
            try { chrome.permissions.contains({permissions: ['webRequestBlocking', 'bad-permission']}); }
            catch (error) { results.push(['native', error.message]); }
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(calls)")?.toString(),
                       #"[{"permissions":["tabs"],"origins":["https://example.test/*"]},{"permissions":[]},{"permissions":[]},{"permissions":["storage"]}]"#)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(results.sort(([a], [b]) => a.localeCompare(b)))")?.toString(),
                       #"[["callback",false],["native","Unsupported permission name"],["privacy",false],["promise",false]]"#)
    }

    func testSearchCapturesDestinationAndRejectsBadTargetsBeforeNavigation() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const declared = new Set(['search']), calls = [];
            const define = (obj, key, value) => obj[key] = value;
            const answer = promise => promise;
            const ask = async (op, {text}) => text;
            const api = {
              tabs: {
                query: async info => info.active && info.currentWindow ? [{id: 7}] : [],
                update: (id, {url}) => calls.push([id, url]),
                create: ({url}) => calls.push(['tab', url])
              },
              windows: {create: ({url}) => calls.push(['window', url])}
            };
            \(ExtensionBrowsingAPIs.script)
            let rejected = 0;
            (async () => {
              const options = {text:'first', tabId:3};
              const pending = api.search.query(options);
              options.tabId = 4;
              await pending;
              await api.search.query({text:'current'});
              await api.search.query({text:'new', disposition:'NEW_TAB'});
              await api.search.query({text:'other', disposition:'NEW_WINDOW'});
              for (const bad of [{disposition:'UNKNOWN'}, {tabId:-1}, {tabId:'2'}, {disposition:'NEW_TAB', tabId:2}]) {
                try { await api.search.query({text:'bad', ...bad}); } catch { rejected++; }
              }
            })();
            """)
        XCTAssertEqual(js.evaluateScript("rejected")?.toInt32(), 4)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(calls)")?.toString(),
                       #"[[3,"first"],[7,"current"],["tab","new"],["window","other"]]"#)
    }

    func testMissingRuleIDsNeverReturnUnrelatedRules() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const all = async () => [{id:1}, {id:2}];
            const dnr = {getDynamicRules:all, getSessionRules:all};
            globalThis.chrome = {runtime:{getManifest:()=>({manifest_version:3})}, declarativeNetRequest:dnr};
            const found = {};
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            dnr.getDynamicRules({ruleIds:[999]}, value => found.missing=value.length);
            dnr.getSessionRules({ruleIds:[2]}).then(value => found.ids=value.map(rule=>rule.id));
            dnr.getDynamicRules().then(value => found.total=value.length);
            """)
        XCTAssertTrue(js.evaluateScript("found.missing === 0 && found.total === 2 && String(found.ids) === '2'")?.toBool() == true)
    }

    func testDNRRewriteRetainsEndOfPathSemanticsForBothRuleStores() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3})},
              declarativeNetRequest: {
                updateDynamicRules: (options, callback) => callback(options),
                updateSessionRules: options => options
              }
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let matches = js.evaluateScript(#"""
            const rules = chrome.declarativeNetRequest;
            const original = String.raw`/file\.js(?:\?.*|#.*|$)`;
            const rule = {id: 1, condition: {regexFilter: original, requestDomains: ['example.test']},
                          action: {type: 'redirect', redirect: {extensionPath: '/replacement.js'}}};
            const opts = {addRules: [rule], removeRuleIds: [9]};
            const dynamic = rules.updateDynamicRules(opts, options => options);
            const session = rules.updateSessionRules(opts);
            const normalized = dynamic.addRules[0].condition.regexFilter;
            const urls = ['/file.js', '/file.js?ref=one#two', '/file.js#two', '/file.json', '/file.js/next'];
            const bounded = String.raw`^https://[a-z]{2,3}\.test/\d{2}$`;
            const boundedResult = rules.updateSessionRules({addRules:[{...rule, condition:{regexFilter:bounded}}]}).addRules[0].condition.regexFilter;
            const examples = ['https://ab.test/12', 'https://abc.test/09', 'https://a.test/12', 'https://abcd.test/12', 'https://ab.test/123'];
            const same = examples.every(url => new RegExp(bounded).test(url) === new RegExp(boundedResult).test(url));
            const other = [String.raw`^a[{}]$`, String.raw`^a[0-9]{2,4}?$`,
                           String.raw`^a([0-9]){2}$`, String.raw`^(\(?:\?.*|#.*|$)`]
              .every(pattern => rules.updateSessionRules({addRules:[{...rule, condition:{regexFilter:pattern},
                action: {type: 'redirect', redirect: {regexSubstitution: '/a'}}}]})
                .addRules[0].condition.regexFilter === pattern);
            JSON.stringify([normalized, ...urls.map(url => new RegExp(original).test(url) === new RegExp(normalized).test(url)),
                            JSON.stringify(dynamic) === JSON.stringify(session), rule.condition.regexFilter === original,
                            dynamic.removeRuleIds[0], dynamic.addRules[0].action.redirect.extensionPath,
                            boundedResult, same, other]);
            """#)?.toString()
        XCTAssertEqual(matches, #"["/file\\.js(?:[?#].*)?$",true,true,true,true,true,true,true,9,"/replacement.js","^https://[a-z][a-z][a-z]?\\.test/[0-9][0-9]$",true,true]"#)
    }

    func testATabEventSaysTheAddressOnTheWayBackToASiteWithoutAccess() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            globalThis.queueMicrotask ??= callback => { Promise.resolve().then(callback); };
            globalThis.URLSearchParams ??= class { toString() { return ''; } };
            const listeners = [], heard = [];
            let facts = {};
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3, permissions: ['tabs']}), getURL: path => path},
              tabs: {
                get: async () => ({}), query: async () => [{id: 1, windowId: 1, index: 0}],
                create: async () => ({title: JSON.stringify({result: {window: 1, groups: [], tabs: [{group: -1, ...facts}]}})}),
                onUpdated: {addListener: listener => { listeners.push(listener); }, removeListener() {}, hasListener: () => false}
              }
            };
            """)
        js.evaluateScript(ExtensionTabGroupsAPI.script)
        js.evaluateScript("""
            chrome.tabs.onUpdated.addListener((id, change) => { heard.push(change.url); });
            const go = async (url, access) => {
              const own = access ? {url} : {};
              facts = {url};
              for (const listener of listeners) listener(1, {status: 'loading', ...own}, {id: 1, windowId: 1, index: 0, status: 'loading', ...own});
              for (let turn = 0; turn < 200; turn++) await null;
            };
            go('https://a.test/', false).then(() => go('https://b.test/', true)).then(() => go('https://a.test/', false));
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(heard)")?.toString(), #"["https://a.test/","https://b.test/","https://a.test/"]"#)
    }

    func testDNRRegexCheckAsksAboutThePatternThatWouldBeStored() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const asked = [];
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3})},
              declarativeNetRequest: {isRegexSupported: (options, callback) => { asked.push(options); callback({isSupported: true}); }}
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let result = js.evaluateScript(#"""
            let answers = 0;
            for (const regex of [String.raw`^a\d{2}$`, 'a|b', 'plain'])
              chrome.declarativeNetRequest.isRegexSupported({regex, isCaseSensitive: false}, ({isSupported}) => { answers += isSupported; });
            JSON.stringify([answers, ...asked.map(options => options.regex), asked.every(options => options.isCaseSensitive === false)]);
            """#)?.toString()
        XCTAssertEqual(result, #"[3,"^a[0-9][0-9]$","a|b","plain",true]"#)
    }

    func testDNRAlternationSplitsIntoRulesTheExtensionNeverSees() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            let stored = [], found = {};
            const store = {
              updateSessionRules: ({removeRuleIds = [], addRules = []}) => {
                stored = stored.filter(rule => !removeRuleIds.includes(rule.id)).concat(addRules);
              },
              getSessionRules: async () => stored
            };
            globalThis.chrome = {runtime: {getManifest: () => ({manifest_version: 3})}, declarativeNetRequest: store};
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let split = js.evaluateScript(#"""
            const parts = (regexFilter, action = {type: 'block'}) => {
              chrome.declarativeNetRequest.updateSessionRules({removeRuleIds: [7], addRules: [{id: 7, action, condition: {regexFilter}}]});
              return stored.map(rule => rule.condition.regexFilter);
            };
            const header = operation => ({type: 'modifyHeaders', requestHeaders: [{header: 'cookie', operation, value: 'a'}]});
            JSON.stringify([
              parts('/(get|check)captcha|%(?:5f|2d)'), parts(String.raw`a\|[|(]b`), parts('(a|b)+c'), parts('(?=a|b)c'),
              parts('(a|b|c)(d|e|f)'), parts('[]|a]b'), parts('[_[:alnum:]|-]b'), parts('(a|b)[:/]'), parts('a|b', header('append')), parts('a|b', header('set')),
              parts('(a)|b', {type: 'redirect', redirect: {regexSubstitution: String.raw`\1`}})
            ]);
            """#)?.toString()
        XCTAssertEqual(split, #"[["/(get)captcha","/(check)captcha","%(?:5f)","%(?:2d)"],["a\\|[|(]b"],["(a|b)+c"],["(?=a|b)c"],"#
            + #"["(a|b|c)(d|e|f)"],["[]|a]b"],["[_[:alnum:]|-]b"],["(a)[:/]","(b)[:/]"],["a|b"],["a","b"],["(a)|b"]]"#)
        js.evaluateScript("""
            parts('(x|y)[0-9]{2}');
            const count = stored.length, ids = new Set(stored.map(rule => rule.id)).size;
            chrome.declarativeNetRequest.getSessionRules().then(rules => {
              found.rules = JSON.stringify(rules);
              chrome.declarativeNetRequest.updateSessionRules({removeRuleIds: [7]});
              found.left = stored.length;
            });
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify([count, ids, found.left])")?.toString(), "[2,2,0]")
        // Rewritten without a split: the original still reads back.
        js.evaluateScript("""
            const originals = [{regexFilter: 'a[0-9]{2}'}, {regexFilter: 'b', resourceTypes: ['script', 'object']}]
              .map((condition, i) => ({id: i + 1, action: {type: 'block'}, condition}));
            chrome.declarativeNetRequest.updateSessionRules({addRules: originals});
            found.sent = JSON.stringify(stored.map(rule => rule.condition));
            chrome.declarativeNetRequest.getSessionRules().then(rules => {
              found.same = JSON.stringify(rules) === JSON.stringify(originals);
            });
            """)
        XCTAssertEqual(js.evaluateScript("found.sent")?.toString(),
                       #"[{"regexFilter":"a[0-9][0-9]"},{"regexFilter":"b","resourceTypes":["script"]}]"#)
        XCTAssertEqual(js.evaluateScript("found.same")?.toBool(), true)
        XCTAssertEqual(js.evaluateScript("found.rules")?.toString(),
                       #"[{"id":7,"action":{"type":"block"},"condition":{"regexFilter":"(x|y)[0-9]{2}"}}]"#)
    }

    func testDNRResourceTypesKeepRulesWebKitCanMatchWithoutBroadeningThem() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3})},
              declarativeNetRequest: {
                updateDynamicRules: (options, callback) => callback(options),
                updateSessionRules: options => options
              }
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let result = js.evaluateScript("""
            const make = (id, condition) => ({id, condition, action: {type: 'block'}});
            const request = {addRules: [
              make(1, {resourceTypes: ['object', 'webtransport']}),
              make(2, {resourceTypes: ['object', 'script']}),
              make(3, {excludedResourceTypes: ['object']}),
              make(4, {resourceTypes: []}),
              make(5, {resourceTypes: ['invalid_type']}),
              {id: 6, condition: {resourceTypes: ['object']}},
              make(7, {resourceTypes: ['object'], excludedResourceTypes: ['image']})
            ], removeRuleIds: [9]};
            const rules = chrome.declarativeNetRequest;
            const result = rules.updateSessionRules(request);
            const callbackResult = rules.updateDynamicRules(request, options => options);
            JSON.stringify([result.addRules.map(r => [r.id, r.condition]), result.removeRuleIds.slice(0, 1),
                            request.addRules.length, JSON.stringify(result) === JSON.stringify(callbackResult)]);
            """)?.toString()
        XCTAssertEqual(result, #"[[[2,{"resourceTypes":["script"]}],[3,{"excludedResourceTypes":["object"]}],[4,{"resourceTypes":[]}],[5,{"resourceTypes":["invalid_type"]}],[6,{"resourceTypes":["object"]}],[7,{"resourceTypes":["object"],"excludedResourceTypes":["image"]}]],[9],7,true]"#)
    }

    func testARuleForOneTabOrOneKindOfResponseNeverActsOnEveryPage() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3})},
              declarativeNetRequest: {updateDynamicRules: options => options}
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        let kept = js.evaluateScript(#"""
            const responseHeaders = [{header: 'content-type', values: ['text/x-bibtex*']}], tabIds = [4];
            const conditions = [
              {regexFilter: '.*', responseHeaders}, {regexFilter: '^https?://', tabIds}, {tabIds}, {urlFilter: '|http*', tabIds},
              {regexFilter: '.*'}, {urlFilter: '|https://a.test/', tabIds}, {regexFilter: String.raw`\.user\.css$`, responseHeaders},
              {requestDomains: ['a.test'], responseHeaders}, {tabIds: [-1]}, {tabIds: []}
            ];
            const addRules = conditions.map((condition, i) => ({id: i + 1, action: {type: 'block'}, condition}));
            String(chrome.declarativeNetRequest.updateDynamicRules({addRules}).addRules.map(rule => rule.id));
            """#)?.toString()
        XCTAssertEqual(kept, "5,6,7,8,9,10")
    }

    func testStartupObservesChainedRuleUpdatesWithoutReplacingPromises() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const events = [], original = Promise.resolve(42);
            globalThis.URLSearchParams = class {
              constructor({op}) { this.op = op; }
              toString() { return this.op; }
            };
            globalThis.chrome = {
              runtime: {getURL: path => path, getManifest: () => ({manifest_version: 3,
                declarative_net_request: {rule_resources: [{id:'base', enabled:true}]}})},
              tabs: {create: async ({url}) => {
                events.push(url.split('?')[1]);
                throw Error('[vane-gaps] {"value":true}');
              }},
              declarativeNetRequest: {
                updateDynamicRules: () => original,
                updateSessionRules: async () => { throw Error('rejected'); }
              }
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            const dnr = chrome.declarativeNetRequest;
            const same = dnr.updateDynamicRules({}) === original;
            original.then(() => dnr.updateSessionRules({})).catch(e => events.push(e.message));
            """)
        XCTAssertTrue(js.evaluateScript("same")?.toBool() == true)
        XCTAssertEqual(js.evaluateScript("events.filter(x => x === 'rules.begin').length")?.toInt32(), 2)
        XCTAssertEqual(js.evaluateScript("events.filter(x => x === 'rules.end').length")?.toInt32(), 2)
        XCTAssertTrue(js.evaluateScript("events.includes('rejected')")?.toBool() == true)
    }

    func testRulesetUpdatesReconcileLiveStateAndRecoverFromFailure() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const calls = [], active = new Set(['a']), results = [];
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3, declarative_net_request: {
                rule_resources: ['a','b','c'].map(id => ({id}))}})},
              declarativeNetRequest: {
                getEnabledRulesets: async () => [...active],
                updateEnabledRulesets: async ({enableRulesetIds: add = [], disableRulesetIds: remove = []}) => {
                  calls.push([add, remove]);
                  if (add.includes('c')) throw Error('compile failed');
                  if (remove.some(id => !active.has(id))) throw Error('already off');
                  remove.forEach(id => active.delete(id));
                  add.forEach(id => active.add(id));
                }
              }
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            const update = chrome.declarativeNetRequest.updateEnabledRulesets;
            update({disableRulesetIds: ['b']}).then(() => results.push('noop'));
            update({enableRulesetIds: ['a','b','b'], disableRulesetIds: ['a','b']});
            update({enableRulesetIds: ['c']}, () => results.push(chrome.runtime.lastError.message));
            update({disableRulesetIds: ['b','c']}).then(() => results.push([...active]));
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(calls)")?.toString(), #"[[["b"],[]],[["c"],[]],[[],["b"]]]"#)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(results)")?.toString(), #"["noop","compile failed",["a"]]"#)
    }

    func testSameDocumentNavigationUsesVisibleMainFrameAndUnsubscribes() async throws {
        let web = WKWebView()
        let result = try await web.callAsyncJavaScript("""
            const event = () => {
              const callbacks = new Set();
              return {addListener: f => callbacks.add(f), removeListener: f => callbacks.delete(f),
                fire: (...args) => callbacks.forEach(f => f(...args)), count: () => callbacks.size};
            };
            const nav = {onCommitted: event(), onBeforeNavigate: event(), onErrorOccurred: event()};
            const tabs = {onUpdated: event(), onRemoved: event(),
                          query: async () => [{id: 9, url: 'https://example.test/'}]};
            globalThis.chrome = {runtime: {getManifest: () => ({manifest_version: 3, permissions: ['webNavigation']})},
                                 webNavigation: nav, tabs};
            \(ExtensionChromiumGaps.script)
            const results = [];
            const historyListener = d => results.push(['history', d.url, d.documentId]);
            const hashListener = d => results.push(['hash', d.url, d.frameId]);
            nav.onHistoryStateUpdated.addListener(historyListener, {url: [{schemes: ['https'], hostEquals: 'example.test', pathPrefix: '/ok'}]});
            nav.onReferenceFragmentUpdated.addListener(hashListener);
            const commit = {frameId: 0, tabId: 9, documentId: 'doc', url: 'https://example.test/'};
            const change = path => tabs.onUpdated.fire(9, {url: commit.url + path, status: 'complete'});
            await Promise.resolve();
            change('okLate');
            nav.onCommitted.fire(commit);
            nav.onCommitted.fire({...commit, frameId: 2, documentId: 'child'});
            change('skip'); change('ok'); change('ok'); change('ok#fragment');
            nav.onBeforeNavigate.fire(commit); change('ok2');
            nav.onErrorOccurred.fire(commit); change('okResume');
            nav.onCommitted.fire(commit); tabs.onRemoved.fire(9); change('ok3');
            nav.onHistoryStateUpdated.removeListener(historyListener);
            nav.onReferenceFragmentUpdated.removeListener(hashListener);
            return JSON.stringify([results, tabs.onUpdated.count()]);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, #"[[["history","https://example.test/okLate",null],["history","https://example.test/ok","doc"],["hash","https://example.test/ok#fragment",0],["history","https://example.test/okResume","doc"]],0]"#)
    }

    /// A worker woken by the change hears of it before, or just after, the open tabs are known.
    func testSameDocumentNavigationThatWokeTheWorkerIsReported() async throws {
        let web = WKWebView()
        let result = try await web.callAsyncJavaScript("""
            const event = () => {
              const callbacks = new Set();
              return {addListener: f => callbacks.add(f), removeListener: f => callbacks.delete(f), fire: (...args) => callbacks.forEach(f => f(...args))};
            };
            const nav = {onCommitted: event(), onBeforeNavigate: event(), onErrorOccurred: event()};
            const tabs = {onUpdated: event(), onRemoved: event(), query: async () => [1, 2, 3].map(id => ({id, url: `https://example.test/${id}`}))};
            globalThis.chrome = {runtime: {getManifest: () => ({manifest_version: 3, permissions: ['webNavigation', 'storage']})}, webNavigation: nav, tabs,
                                 storage: {local: {}}};
            \(ExtensionChromiumGaps.script)
            const results = [];
            nav.onHistoryStateUpdated.addListener(d => results.push('history ' + d.url));
            nav.onReferenceFragmentUpdated.addListener(d => results.push('hash ' + d.url));
            const change = (id, path = id, status = 'complete') => tabs.onUpdated.fire(id, {url: `https://example.test/${path}`, status});
            change(1); change(1); change(1, '1#a'); change(4, '4', 'loading');
            for (let turn = 0; turn < 10; turn++) await null;
            change(2); change(2); change(3, 'three'); change(5);
            const defaults = {policy: 'none'}, managed = await chrome.storage.managed.get(defaults);
            return [...results, JSON.stringify(managed), managed === defaults, JSON.stringify(await chrome.storage.managed.get('policy'))].join('\\n');
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, """
            history https://example.test/1
            hash https://example.test/1#a
            history https://example.test/2
            history https://example.test/three
            {"policy":"none"}
            false
            {}
            """)
    }

    func testNavigationURLFiltersFollowChrome() async throws {
        let web = WKWebView()
        let result = try await web.callAsyncJavaScript("""
            const event = () => {
              const callbacks = new Set();
              return {addListener: f => callbacks.add(f), removeListener: f => callbacks.delete(f), fire: (...args) => callbacks.forEach(f => f(...args))};
            };
            const nav = {onCommitted: event()}, tabs = {onUpdated: event(), onRemoved: event()};
            globalThis.chrome = {runtime: {getManifest: () => ({manifest_version: 3, permissions: ['webNavigation']})}, webNavigation: nav, tabs};
            \(ExtensionChromiumGaps.script)
            const matched = [];
            const filters = {
              url: {urlMatches: 'watch\\\\?v=1$'}, urlHash: {urlMatches: '#part'}, badURL: {urlMatches: '('},
              path: {originAndPathMatches: '^https://example\\\\.test/watch$'}, pathQuery: {originAndPathMatches: 'v=1'}, badPath: {originAndPathMatches: '['},
              suffix: {hostSuffix: '.example.test'}, contains: {hostContains: '.exam'}, equals: {hostEquals: 'example.test'}, dotted: {hostEquals: '.example.test'},
            };
            for (const [name, filter] of Object.entries(filters)) nav.onHistoryStateUpdated.addListener(() => matched.push(name), {url: [filter]});
            nav.onCommitted.fire({frameId: 0, tabId: 9, url: 'https://example.test/'});
            tabs.onUpdated.fire(9, {url: 'https://example.test/watch?v=1#part', status: 'complete'});
            return matched.join(' ');
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "url path suffix contains equals")
    }

    func testCallbackAdaptersCanEnumerateInheritedMethodsWithoutAddingPermissions() throws {
        for script in [ExtensionChromiumGaps.script, ExtensionChromiumGaps.contentScript] {
            let js = try XCTUnwrap(JSContext())
            js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JS exception") }
            js.evaluateScript("""
                const local = Object.create({get(key, cb) { cb(this === local && key === 'test'); }});
                const runtime = Object.create({sendMessage() { return this === runtime; }});
                runtime.getManifest = () => ({manifest_version:3, permissions:['storage']});
                globalThis.chrome = {runtime,storage:{local}};
                """)
            js.evaluateScript(script)
            let result = js.evaluateScript("""
                const copy = source => Object.fromEntries(Object.entries(source));
                let read = false;
                copy(local).get('test', value => { read = value; });
                [copy(runtime).sendMessage(), read, typeof copy(local).set, typeof chrome.tabs].join(',')
                """)?.toString()
            XCTAssertEqual(result, "true,true,undefined,undefined")
        }
    }

    func testContentStorageKeysUseNativeAreaAndPreserveExistingMethods() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const results = [];
            const items = {a: 1, b: false};
            const storage = {local: {get: async () => ({...items}), clear: () => { delete items.a; }},
              sync: {getKeys: () => ['native']}, session: {get: async () => { throw Error('unavailable'); }}};
            globalThis.chrome = {runtime: {}, storage};
            """)
        js.evaluateScript(ExtensionChromiumGaps.contentScript)
        js.evaluateScript("""
            storage.local.getKeys(keys => results.push(keys.sort()));
            storage.local.clear();
            storage.session.getKeys(() => results.push(chrome.runtime.lastError.message));
            results.push(storage.sync.getKeys());
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(results)")?.toString(), #"[["native"],["a","b"],"unavailable"]"#)
    }

    func testStaticRuleProbeRejectsChangesWebKitCannotApply() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const results = [];
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3,
                declarative_net_request: {rule_resources: [{id: 'main'}]}})},
              declarativeNetRequest: {getEnabledRulesets: () => Promise.resolve(['main'])}
            };
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            const rules = chrome.declarativeNetRequest;
            rules.getDisabledRuleIds({rulesetId: 'main'}).then(ids => results.push(['disabled', ids]));
            rules.updateStaticRules({rulesetId: 'main', enableRuleIds: []}).then(() => results.push(['unchanged']));
            rules.updateStaticRules({rulesetId: 'main', disableRuleIds: [1]}).catch(() => results.push(['refused']));
            rules.getDisabledRuleIds({rulesetId: 'other'}).catch(() => results.push(['unknown']));
            """)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(results.sort(([a], [b]) => a.localeCompare(b)))")?.toString(),
                       #"[["disabled",[]],["refused"],["unchanged"],["unknown"]]"#)
    }

    func testClipboardReadPermissionIsAnsweredInsteadOfRejected() throws {
        // WebKit's permissions API throws for a name it does not know, as it does for clipboardRead.
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("\(error?.toString() ?? "")") }
        js.evaluateScript("""
            const check = request => {
              if ((request.permissions ?? []).includes('clipboardRead')) throw new Error("'clipboardRead' is not a valid permission.");
              return Promise.resolve((request.permissions ?? []).every(name => name === 'storage'));
            };
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3, permissions: ['storage']}), getURL: path => 'webkit-extension://abc' + path, id: 'abc'},
              tabs: {create: () => Promise.reject(new Error('unused'))},
              permissions: {contains: check, request: check, remove: check}
            };
            globalThis.results = [];
            globalThis.queueMicrotask ??= task => Promise.resolve().then(task);
            """)
        js.evaluateScript(ExtensionChromiumGaps.script)
        js.evaluateScript("""
            (async () => {
              results.push(await chrome.permissions.contains({permissions: ['clipboardRead']}));
              results.push(await chrome.permissions.request({permissions: ['clipboardRead']}));
              results.push(await chrome.permissions.remove({permissions: ['clipboardRead']}));
              results.push(await chrome.permissions.contains({permissions: ['clipboardRead', 'storage']}));
              results.push(await chrome.permissions.contains({permissions: ['clipboardRead', 'tabs']}));
              chrome.permissions.contains({permissions: ['clipboardRead']}, value => results.push('callback:' + value));
            })();
            """)
        let deadline = Date(timeIntervalSinceNow: 2)
        while js.evaluateScript("results.length")?.toInt32() ?? 0 < 6, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(js.evaluateScript("results.join(',')")?.toString(), "true,true,false,true,false,callback:true")
    }

    /// WebKit stores `when` as a delay from now, so its scheduledTime is a few ms off;
    /// Chrome hands back `when` itself, from get, getAll and onAlarm alike.
    func testAlarmsReportTheTimeTheyWereCreatedFor() async throws {
        let web = WKWebView()
        let result = try await web.callAsyncJavaScript("""
            const stored = {}, times = {}, fired = new Set(), results = [];
            globalThis.chrome = {
              runtime: {getManifest: () => ({manifest_version: 3, permissions: ['alarms']}), getURL: path => 'webkit-extension://abc' + path, id: 'abc'},
              // The host's side of the bridge, as ExtensionStartup keeps it.
              tabs: {create: async ({url}) => {
                const query = new URL(url).searchParams, args = JSON.parse(query.get('args'));
                if (query.get('op') === 'alarms.when' && args.exact) times[args.name] = args.time;
                throw new Error('[vane-gaps] ' + JSON.stringify({value: ['alarms.times', 'alarms.fired'].includes(query.get('op')) ? times : null}));
              }},
              alarms: {
                create: (name, info) => { stored[name] = {name, scheduledTime: (info.when ?? 600000 + info.delayInMinutes * 60000) + 3}; },
                get: async name => stored[name],
                getAll: async () => Object.values(stored),
                onAlarm: {addListener: f => fired.add(f), removeListener: f => fired.delete(f), hasListener: f => fired.has(f)}
              }
            };
            \(ExtensionChromiumGaps.script)
            const alarms = chrome.alarms, listener = alarm => results.push('fired:' + alarm.scheduledTime);
            const settle = () => new Promise(resolve => setTimeout(resolve, 50));
            await alarms.create('once', {when: 1000});
            alarms.create('later', {delayInMinutes: 1}, () => results.push('callback'));
            await settle();
            results.push((await alarms.get('once')).scheduledTime, (await alarms.get('later')).scheduledTime,
                         (await alarms.getAll()).map(alarm => alarm.scheduledTime).join('/'), String(await alarms.get('missing')));
            alarms.onAlarm.addListener(listener);
            results.push(alarms.onAlarm.hasListener(listener));
            for (const fire of fired) fire({...stored.once});
            alarms.get('once', alarm => results.push('get:' + alarm.scheduledTime));
            await settle();
            // A periodic alarm past its first fire is far from `when`: WebKit's time stands.
            stored.once.scheduledTime = 61000;
            results.push((await alarms.get('once')).scheduledTime);
            alarms.onAlarm.removeListener(listener);
            results.push(fired.size);
            return results.join(',');
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "callback,1000,660003,1000/660003,undefined,true,fired:1000,get:1000,61000,0")
    }
}
