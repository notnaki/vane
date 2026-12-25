import AppKit
import JavaScriptCore
import UserNotifications
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions
@testable import VaneMedia

/// Windowless: the Notifications answer store and the page shim, run in a bare JSContext.
@MainActor final class WebNotificationPermissionTests: XCTestCase {
    private var profile = UUID()

    override func setUp() async throws {
        TestEnvironment.prepare()
        profile = UUID()
    }

    override func tearDown() async throws {
        SitePermissions.resetAll(profileID: profile)
    }

    private func scope(_ url: String, privateTab: UUID? = nil) -> SitePermissions.Scope {
        SitePermissions.Scope(url: URL(string: url), profileID: profile, privateTabID: privateTab)!
    }

    func testAnswersAreKeyedByOriginAndProfileAndPrivateOnesStayInTheirTab() {
        let site = scope("https://notify.example"), other = scope("https://notify.example:8443")
        XCTAssertNil(SitePermissions.effective(scope: site, type: .notifications), "Ask until answered")
        SitePermissions.set(scope: site, type: .notifications, answer: true)
        SitePermissions.set(scope: other, type: .notifications, answer: false)
        XCTAssertEqual(SitePermissions.effective(scope: site, type: .notifications), true)
        XCTAssertNil(SitePermissions.effective(scope: scope("http://notify.example"), type: .notifications))
        XCTAssertNil(SitePermissions.effective(scope: SitePermissions.Scope(url: URL(string: "https://notify.example"),
                                                                            profileID: UUID())!, type: .notifications))
        XCTAssertEqual(SitePermissions.notificationAnswers(profileID: profile, privateTabID: nil),
                       ["https://notify.example": true, "https://notify.example:8443": false])
        XCTAssertTrue(SitePermissions.all(profileID: profile).contains { $0.what == "Notifications" && $0.allowed })

        let privateTab = UUID(), privateSite = scope("https://notify.example", privateTab: privateTab)
        XCTAssertEqual(SitePermissions.effective(scope: privateSite, type: .notifications), false,
                       "private tabs never post to Notification Center, which keeps its own history")
        SitePermissions.set(scope: privateSite, type: .notifications, answer: true)
        XCTAssertEqual(SitePermissions.effective(scope: privateSite, type: .notifications), false)
        XCTAssertEqual(SitePermissions.notificationAnswers(profileID: profile, privateTabID: privateTab), ["https://notify.example": true])
        XCTAssertEqual(SitePermissions.all(profileID: profile).filter { $0.what == "Notifications" }.count, 2, "private answers are not saved")
        SitePermissions.forgetPrivate(tabID: privateTab)
        XCTAssertTrue(SitePermissions.notificationAnswers(profileID: profile, privateTabID: privateTab).isEmpty)

        SitePermissions.set(scope: site, type: .notifications, answer: nil)
        XCTAssertNil(SitePermissions.effective(scope: site, type: .notifications))
        XCTAssertEqual(SitePermissions.makePrompt(scope: site, type: .notifications).messageText,
                       "Allow notify.example to show notifications?")
    }

    func testPermissionQueriesSayWhatAskingWouldGet() {
        let site = scope("https://meet.example"), tab = UUID()
        func query(_ name: String, visible: Bool = true) -> WKPermissionDecision {
            SitePermissions.queried(name, scope: site, tabID: tab, visible: visible)
        }
        XCTAssertEqual(query("camera"), .prompt, "Ask until answered")
        SitePermissions.set(scope: site, type: .cameraAndMicrophone, answer: true)
        XCTAssertEqual(query("camera"), .grant)
        XCTAssertEqual(query("microphone"), .grant)
        XCTAssertEqual(query("camera", visible: false), .prompt, "a page out of sight is refused the camera even so")
        SitePermissions.set(scope: site, type: .microphone, answer: false)
        XCTAssertEqual(query("microphone"), .deny)
        XCTAssertEqual(query("camera"), .grant)
        XCTAssertEqual(query("geolocation"), .prompt)
        SitePermissions.set(scope: site, type: .location, answer: true)
        XCTAssertEqual(query("geolocation"), .grant)
        XCTAssertEqual(query("screen-wake-lock"), .prompt, "the rest stay WebKit's to answer")
        XCTAssertEqual(SitePermissions.queried("camera", scope: nil, tabID: tab, visible: true), .prompt)
    }

    func testStateScriptHandsThePageOnlyItsOwnAnswer() throws {
        let script = WebNotificationService.stateScript(["https://a.example": true, "https://b.example": false])
        for (origin, expected) in [("https://a.example", "granted"), ("https://b.example", "denied"), ("https://c.example", nil)] {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("var attrs = {}; var location = {origin: '\(origin)'}; var document = {documentElement: {setAttribute: (n, v) => { attrs[n] = v; }}};")
            context.evaluateScript(script)
            XCTAssertNil(context.exception)
            XCTAssertEqual(context.evaluateScript("attrs['\(WebNotificationService.attribute)']")?.toString(), expected ?? "undefined")
        }
    }

    /// A page world with just enough DOM for the shim.
    private func page(key: String = "secret-key", saved: String? = nil) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "exception") }
        context.evaluateScript("""
            class Event { constructor(type) { this.type = type; } }
            class EventTarget {
              #listeners = {};
              addEventListener(type, listener) { (this.#listeners[type] ??= []).push(listener); }
              dispatchEvent(event) { for (const listener of this.#listeners[event.type] ?? []) listener.call(this, event); return true; }
            }
            var posted = [], events = [], replies = {request: 'granted', show: true, close: null}, active = false;
            var isSecureContext = true, location = {protocol: 'https:', origin: 'https://a.example', href: 'https://a.example/'};
            class Activation { get isActive() { return active; } }
            // Like WebKit's: its accessors refuse anything not made natively.
            globalThis.ServiceWorkerRegistration = class { async showNotification() { throw new Error('native'); } };
            globalThis.PermissionStatus = class extends EventTarget { get onchange() { throw new TypeError('Illegal'); } set onchange(v) { throw new TypeError('Illegal'); } }
            var navigator = {userActivation: new Activation(), permissions: {query: () => Promise.resolve('native')}};
            var crypto = {randomUUID: () => 'doc-1'};
            var attrs = \(saved.map { "{'\(WebNotificationService.attribute)': '\($0)'}" } ?? "{}");
            var loaded = [];
            var document = {documentElement: {getAttribute: n => attrs[n] ?? null, removeAttribute: n => { delete attrs[n]; }},
                            addEventListener: (type, listener) => { if (type === 'DOMContentLoaded') loaded.push(listener); }};
            var webkit = {messageHandlers: {\(WebNotificationService.messageName): {postMessage(m) { posted.push(JSON.parse(JSON.stringify(m))); return Promise.resolve(replies[m.op]); }}}};
            var setTimeout = f => Promise.resolve().then(f);
            var structuredClone = x => x;
            """)
        context.evaluateScript(WebNotificationService.shim(key: key))
        return context
    }

    private func value(_ context: JSContext, _ code: String) -> String? { context.evaluateScript(code)?.toString() }

    func testTheHandOffLeavesTheRootAtDOMContentLoadedAndQueryLooksNative() throws {
        let context = try page(saved: "granted")
        context.evaluateScript("loaded.forEach(f => f())")
        XCTAssertEqual(value(context, "Object.keys(attrs).length"), "0", "gone before the page's scripts finish")
        XCTAssertEqual(value(context, "Notification.permission"), "granted")
        context.evaluateScript("""
            var status; navigator.permissions.query({name: 'notifications'}).then(s => {
              status = s; s.onchange = () => events.push('onchange'); s.addEventListener('change', () => events.push('change'));
            });
            """)
        XCTAssertEqual(value(context, "status instanceof PermissionStatus"), "true")
        XCTAssertEqual(value(context, "status.name + ' ' + status.state"), "notifications granted")
        context.evaluateScript("globalThis[Symbol.for('vane.notifications')]('permission', 'denied', 'https://a.example')")
        XCTAssertEqual(value(context, "events.join() + ' ' + status.state"), "change,onchange denied")
        let other = try page()
        other.evaluateScript("var q; navigator.permissions.query({name: 'camera'}).then(v => { q = v; });")
        XCTAssertEqual(value(other, "q"), "native", "other names reach the native query")
    }

    func testIdentifiersNeverCollideAcrossSitesAndClosingATabKeepsAnotherTabsOwn() throws {
        let tag = WebNotificationService.identifier
        XCTAssertNotEqual(tag(scope("https://a.example"), "x.y"), tag(scope("https://a.example.x"), "y"))
        XCTAssertEqual(tag(scope("https://a.example"), "t"), tag(scope("https://a.example"), "t"), "a tag replaces its own")
        XCTAssertNotEqual(tag(scope("https://a.example"), ""), tag(scope("https://a.example"), ""))
        let privateTab = UUID()
        XCTAssertTrue(tag(scope("https://a.example", privateTab: privateTab), "t").hasPrefix("web.private."))
        XCTAssertTrue(tag(scope("https://a.example", privateTab: privateTab), "").hasPrefix("web.private."))
        XCTAssertFalse(tag(scope("https://a.example"), "").hasPrefix("web.private."))

        let saved = (WebNotificationService.shown, WebNotificationService.remove)
        defer { (WebNotificationService.shown, WebNotificationService.remove) = saved }
        var removed: [Set<String>] = []
        WebNotificationService.remove = { removed.append(Set($0)) }
        let a = UUID(), b = UUID(), shared = tag(scope("https://a.example"), "t")
        WebNotificationService.shown = [a: [WebNotificationService.key("d1", 1): "web.1", WebNotificationService.key("d2", 1): "web.2",
                                      WebNotificationService.key("d2", 2): shared],
                                  b: [WebNotificationService.key("d3", 1): shared, WebNotificationService.key("d3", 2): "web.private.p"]]
        WebNotificationService.drop(tabID: a)
        XCTAssertEqual(removed, [["web.1", "web.2"]], "both documents' notifications go; the shared tag is tab B's too")
        WebNotificationService.terminating()
        XCTAssertEqual(removed.last, ["web.private.p"], "quitting removes private tabs' notifications")
    }

    func testShimReportsTheSavedAnswerAndRefusesWithoutIt() throws {
        let context = try page(saved: "denied")
        XCTAssertEqual(value(context, "Notification.permission"), "denied")
        XCTAssertEqual(value(context, "Object.keys(attrs).length"), "0", "the hand-off is read once and removed")
        context.evaluateScript("var n = new Notification('No'); n.onerror = () => events.push('error');")
        XCTAssertEqual(value(context, "events.join()"), "error")
        XCTAssertEqual(value(context, "posted.length"), "0", "nothing is posted without permission")
        XCTAssertEqual(value(context, "Notification.name"), "Notification")
        XCTAssertEqual(try page().evaluateScript("Notification.permission")?.toString(), "default")
    }

    func testShimPostsWithItsKeyAndHearsVaneBack() throws {
        let context = try page(saved: "granted")
        context.evaluateScript("""
            var n = new Notification('Hi', {body: 'There', tag: 't', silent: true});
            n.onshow = () => events.push('show'); n.onclick = () => events.push('click');
            n.addEventListener('close', () => events.push('close'));
            """)
        XCTAssertEqual(value(context, "JSON.stringify(posted[0])"),
                       #"{"id":1,"document":"doc-1","title":"Hi","body":"There","tag":"t","icon":"","silent":true,"renotify":false,"data":"","op":"show","key":"secret-key"}"#)
        // A click on what an earlier document in the tab showed is not this page's.
        context.evaluateScript("globalThis[Symbol.for('vane.notifications')]('click', 1, '', 'doc-0')")
        context.evaluateScript("globalThis[Symbol.for('vane.notifications')]('click', 1, '', 'doc-1')")
        context.evaluateScript("n.close(); n.close(); events.push('closing');")
        XCTAssertEqual(value(context, "events.join()"), "show,click,closing,close", "close fires as a task, not inside close()")
        XCTAssertEqual(value(context, "JSON.stringify(posted.filter(m => m.op === 'close'))"),
                       #"[{"id":1,"document":"doc-1","op":"close","key":"secret-key"}]"#)
        context.evaluateScript("new Notification('Bad icon', {icon: 'http://['})")
        XCTAssertEqual(value(context, "posted.at(-1).icon"), "", "an icon that is not a URL is ignored")
        XCTAssertFalse(value(context, "Notification.toString() + Notification.requestPermission.toString()")!.contains("secret-key"),
                       "page code cannot read the key back out of the shim")
    }

    func testAPagesServiceWorkerRegistrationShowsTheSameWay() throws {
        let context = try page(saved: "granted")
        context.evaluateScript("""
            new ServiceWorkerRegistration().showNotification('Hi', {body: 'There', tag: 't'}).then(v => events.push('shown ' + v));
            """)
        XCTAssertEqual(value(context, "events.join()"), "shown undefined")
        XCTAssertEqual(value(context, "[posted[0].op, posted[0].title, posted[0].body, posted[0].tag].join()"), "show,Hi,There,t")
        context.evaluateScript("""
            const all = new ServiceWorkerRegistration();
            Promise.all([all.getNotifications(), all.getNotifications({tag: 't'}), all.getNotifications({tag: 'u'})])
              .then(lists => events.push(lists.map(l => l.length).join('/') + lists[1][0].title));
            """)
        XCTAssertEqual(value(context, "events.at(-1)"), "1/1/0Hi")
        // After a reload the page finds what its earlier document showed, and closing it reaches Vane.
        context.evaluateScript("""
            replies.list = [{id: 7, document: 'doc-0', title: 'Old', body: 'B', tag: 'u', data: '{"room":5}'},
                            {id: 1, document: 'doc-1', title: 'Hi', body: 'There', tag: 't', data: ''}];
            all.getNotifications().then(list => {
              events.push(list.map(n => n.title).join('/') + list[0].data.room);
              list[0].close();
            });
            """)
        XCTAssertEqual(value(context, "events.at(-1)"), "Old/Hi5")
        XCTAssertEqual(value(context, "[posted.at(-1).op, posted.at(-1).id, posted.at(-1).document].join()"), "close,7,doc-0")
        XCTAssertEqual(value(context, "posted.filter(m => m.op === 'show').length"), "1", "an earlier one is not shown again")
        let unanswered = try page()
        unanswered.evaluateScript("new ServiceWorkerRegistration().showNotification('No').catch(e => events.push(e.name));")
        XCTAssertEqual(value(unanswered, "events.join() + ' ' + posted.length"), "TypeError 0")
    }

    func testClosingATagsNewestNotificationTakesItDown() {
        let saved = (WebNotificationService.shown, WebNotificationService.remove)
        defer { (WebNotificationService.shown, WebNotificationService.remove) = saved }
        var removed: [[String]] = []
        WebNotificationService.remove = { removed.append($0) }
        WebNotificationService.shown = [:]
        let a = UUID(), b = UUID()
        WebNotificationService.track("web.chat", key: "d1", tabID: a)
        WebNotificationService.track("web.chat", key: "d2", tabID: a)
        WebNotificationService.track("web.chat", key: "d3", tabID: b)
        WebNotificationService.withdraw("d2", tabID: a)
        XCTAssertEqual(removed, [], "tab B's replaced it")
        WebNotificationService.withdraw("d3", tabID: b)
        XCTAssertEqual(removed, [["web.chat"]])
    }

    func testATagsUpdateIsQuietUntilItIsClearedOrRenotifies() async {
        let saved = ExtensionNotificationService.delivered
        defer { ExtensionNotificationService.delivered = saved }
        ExtensionNotificationService.delivered = { ["web.t"] }
        let update = await WebNotificationService.updatesQuietly("web.t", tag: "t", renotify: false)
        XCTAssertTrue(update)
        let again = await WebNotificationService.updatesQuietly("web.t", tag: "t", renotify: true)
        XCTAssertFalse(again)
        let untagged = await WebNotificationService.updatesQuietly("web.t", tag: "", renotify: false)
        XCTAssertFalse(untagged)
        ExtensionNotificationService.delivered = { [] }
        let cleared = await WebNotificationService.updatesQuietly("web.t", tag: "t", renotify: false)
        XCTAssertFalse(cleared, "the user cleared it, so the next message is news")
    }

    func testNoFrameIsToldPushWorks() throws {
        for (top, expected) in [("globalThis", "false true"), ("{}", "false false")] {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("this.window = globalThis; this.top = \(top); this.pushManager = {}; this.Notification = class {};")
            context.evaluateScript(WebNotificationService.frameScript)
            XCTAssertNil(context.exception)
            XCTAssertEqual(value(context, "('pushManager' in window) + ' ' + ('Notification' in window)"), expected)
        }
    }

    func testAnIconMacOSCannotAttachBecomesAPNG() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                                    samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bmp = try XCTUnwrap(bitmap.representation(using: .bmp, properties: [:]))
        let url = try XCTUnwrap(URL(string: "data:image/bmp;base64,\(bmp.base64EncodedString())"))
        let made = await WebNotificationService.Bridge.iconFile(url, session: .shared)
        let file = try XCTUnwrap(made)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(file.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: file).prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
    }

    func testRequestPermissionTellsVaneWhetherTheUserActed() throws {
        let context = try page()
        context.evaluateScript("var answers = []; Notification.requestPermission(a => answers.push(a));")
        context.evaluateScript("active = true; Notification.requestPermission().then(a => answers.push(a));")
        XCTAssertEqual(value(context, "posted.map(m => m.gesture).join()"), "false,true")
        XCTAssertEqual(value(context, "answers.join()"), "granted,granted")
        XCTAssertEqual(value(context, "Notification.permission"), "granted")
        // Another origin's answer is not this page's.
        context.evaluateScript("globalThis[Symbol.for('vane.notifications')]('permission', 'denied', 'https://b.example')")
        XCTAssertEqual(value(context, "Notification.permission"), "granted")
        context.evaluateScript("globalThis[Symbol.for('vane.notifications')]('permission', 'denied', 'https://a.example')")
        XCTAssertEqual(value(context, "Notification.permission"), "denied")
    }

    func testShimStaysOutOfInsecurePagesAndANativeNotification() throws {
        let insecure = try XCTUnwrap(JSContext())
        insecure.evaluateScript("var isSecureContext = false, location = {protocol: 'http:'};")
        insecure.evaluateScript(WebNotificationService.shim(key: "k"))
        XCTAssertEqual(insecure.evaluateScript("typeof Notification")?.toString(), "undefined")
        let native = try XCTUnwrap(JSContext())
        native.evaluateScript("var Notification = 'native', isSecureContext = true, location = {protocol: 'https:'};")
        native.evaluateScript(WebNotificationService.shim(key: "k"))
        XCTAssertEqual(native.evaluateScript("Notification")?.toString(), "native")
    }

    func testExtensionNotificationsAskTheHost() throws {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "exception") }
        context.evaluateScript("""
            // JavaScriptCore alone has no URLSearchParams.
            class URLSearchParams {
              constructor(init) { this.p = typeof init === 'string' ? Object.fromEntries(init.split('&').map(s => s.split('=').map(decodeURIComponent))) : init; }
              get(key) { return this.p[key]; }
              toString() { return Object.entries(this.p).map(([k, v]) => k + '=' + encodeURIComponent(v)).join('&'); }
            }
            var asked = [];
            var chrome = {runtime: {id: 'x', getManifest: () => ({manifest_version: 3, name: 'X', version: '1', permissions: ['notifications']}),
                                    getURL: path => 'webkit-extension://x' + path},
                          tabs: {create({url}) {
                            const query = new URLSearchParams(url.split('?')[1]);
                            asked.push(query.get('op') + ' ' + query.get('args'));
                            return Promise.reject(new Error('\(ExtensionChromiumGaps.marker){"value":"n1"}'));
                          }}};
            """)
        context.evaluateScript(ExtensionChromiumGaps.script)
        context.evaluateScript("var created; chrome.notifications.create({title: 'T', message: 'M', buttons: [{title: 'B'}]}, id => { created = id; });")
        XCTAssertEqual(context.evaluateScript("created")?.toString(), "n1")
        XCTAssertEqual(context.evaluateScript("asked[0]")?.toString(),
                       #"notifications.create {"id":"","options":{"title":"T","message":"M","buttons":[{"title":"B"}]}}"#)
        XCTAssertEqual(context.evaluateScript("typeof chrome.notifications.onClicked.addListener")?.toString(), "function")
        XCTAssertEqual(context.evaluateScript("typeof chrome.notifications.getPermissionLevel")?.toString(), "function")
    }

    func testTheWorkerKeepsPollingUntilTheHostSaysIdle() throws {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "exception") }
        context.evaluateScript("""
            class URLSearchParams {
              constructor(init) { this.p = typeof init === 'string' ? Object.fromEntries(init.split('&').map(s => s.split('=').map(decodeURIComponent))) : init; }
              get(key) { return this.p[key]; }
              toString() { return Object.entries(this.p).map(([k, v]) => k + '=' + encodeURIComponent(v)).join('&'); }
            }
            function ServiceWorkerGlobalScope() {}
            Object.defineProperty(ServiceWorkerGlobalScope, Symbol.hasInstance, {value: () => true});
            var WebSocket = {vane: true}; // no worker WebSocket stand-in here
            var asked = [], heard = [];
            var replies = [{events: [], idle: false}, {events: [{type: 'clicked', id: 'n1'}], idle: false}, {events: [], idle: true}];
            var chrome = {runtime: {id: 'x', getManifest: () => ({manifest_version: 3, name: 'X', version: '1', permissions: ['notifications']}),
                                    getURL: path => 'webkit-extension://x' + path},
                          tabs: {create({url}) {
                            asked.push(new URLSearchParams(url.split('?')[1]).get('op'));
                            return Promise.reject(new Error('\(ExtensionChromiumGaps.marker)' + JSON.stringify({value: replies.shift()})));
                          }}};
            """)
        context.evaluateScript(ExtensionChromiumGaps.script)
        context.evaluateScript("chrome.notifications.onClicked.addListener(id => heard.push(id));")
        XCTAssertEqual(context.evaluateScript("asked.join()")?.toString(), "notifications.next,notifications.next,notifications.next",
                       "a reply with nothing in it is not idle")
        XCTAssertEqual(context.evaluateScript("heard.join()")?.toString(), "n1")
    }

    func testExtensionNotificationsQueueEventsAndGoIdle() async throws {
        let owner = "\(UUID())/ext"
        defer { ExtensionNotificationService.forget(owner: owner) }
        let post = WebNotificationService.post
        var shown: [String] = []
        WebNotificationService.post = { identifier, content in shown.append(content.subtitle + "|" + content.title); return true }
        defer { WebNotificationService.post = post }
        var woke = 0
        let id = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T", "message": "M"]],
                                                         owner: owner, name: "Ext", wake: { woke += 1 }) as? String
        XCTAssertEqual(shown, ["Ext|T"], "shown under the extension's name")
        let all = try await ExtensionNotificationService.answer("notifications.getAll", [:], owner: owner, name: "Ext") as? [String: Bool]
        XCTAssertEqual(all, [try XCTUnwrap(id): true])
        ExtensionNotificationService.responded(owner: owner, id: try XCTUnwrap(id), action: "button.1")
        XCTAssertEqual(woke, 1, "an event with no poll waiting loads the background")
        let next = try await ExtensionNotificationService.answer("notifications.next", [:], owner: owner, name: "Ext") as? [String: Any]
        let event = try XCTUnwrap((next?["events"] as? [[String: Any]])?.first)
        XCTAssertEqual(event["type"] as? String, "buttonClicked")
        XCTAssertEqual(event["index"] as? Int, 1)
        XCTAssertEqual(next?["idle"] as? Bool, false, "the worker polls again")
        let idle = try await ExtensionNotificationService.answer("notifications.next", [:], owner: owner, name: "Ext") as? [String: Any]
        XCTAssertEqual(idle?["idle"] as? Bool, true, "no poll is held once nothing is showing")
        let level = try await ExtensionNotificationService.answer("notifications.getPermissionLevel", [:], owner: owner, name: "Ext") as? String
        XCTAssertEqual(level, "denied", "no Notification Center here, so nothing can show")
    }

    func testANewerPollReleasesTheOlderAndClearedOnesStopCounting() async throws {
        let owner = "\(UUID())/ext"
        let saved = (WebNotificationService.post, ExtensionNotificationService.delivered, ExtensionNotificationService.grace)
        defer {
            ExtensionNotificationService.forget(owner: owner)
            (WebNotificationService.post, ExtensionNotificationService.delivered, ExtensionNotificationService.grace) = saved
        }
        WebNotificationService.post = { _, _ in true }
        /// Whether the poll said idle, and its first event's type.
        func next() async throws -> (idle: Bool?, first: String?) {
            let reply = try await ExtensionNotificationService.answer("notifications.next", [:], owner: owner, name: "Ext") as? [String: Any]
            return (reply?["idle"] as? Bool, (reply?["events"] as? [[String: Any]])?.first?["type"] as? String)
        }
        let created = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T"]],
                                                              owner: owner, name: "Ext") as? String
        let id = try XCTUnwrap(created)
        let older = Task { try await next() }
        for _ in 0..<20 { await Task.yield() }
        let newer = Task { try await next() }
        let released = try await older.value
        XCTAssertEqual(released.idle, true, "the older poller stops rather than ping-pong")
        for _ in 0..<20 { await Task.yield() }
        ExtensionNotificationService.responded(owner: owner, id: id, action: "clicked")
        let heard = try await newer.value
        XCTAssertEqual(heard.first, "clicked")
        XCTAssertEqual(heard.idle, false)

        // Cleared from Notification Center with no dismissal: polling ends rather than hold for ever.
        _ = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T"]], owner: owner, name: "Ext")
        ExtensionNotificationService.delivered = { [] }
        ExtensionNotificationService.grace = .zero
        let idle = try await next()
        XCTAssertEqual(idle.idle, true)
        let all = try await ExtensionNotificationService.answer("notifications.getAll", [:], owner: owner, name: "Ext") as? [String: Bool]
        XCTAssertEqual(all, [:])
    }

    func testAClickDuringReconcileIsHandedOutNotLeftQueued() async throws {
        let owner = "\(UUID())/ext"
        let saved = (WebNotificationService.post, ExtensionNotificationService.delivered)
        defer {
            ExtensionNotificationService.forget(owner: owner)
            (WebNotificationService.post, ExtensionNotificationService.delivered) = saved
        }
        WebNotificationService.post = { _, _ in true }
        let created = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T"]],
                                                              owner: owner, name: "Ext") as? String
        let id = try XCTUnwrap(created)
        // The click lands while Notification Center is asked, and takes the last live one.
        ExtensionNotificationService.delivered = {
            ExtensionNotificationService.responded(owner: owner, id: id, action: "clicked")
            return nil
        }
        let reply = try await ExtensionNotificationService.answer("notifications.next", [:], owner: owner, name: "Ext") as? [String: Any]
        XCTAssertEqual(reply?["idle"] as? Bool, false)
        XCTAssertEqual((reply?["events"] as? [[String: Any]])?.first?["type"] as? String, "clicked")
    }

    func testAClickHandedToAnUnloadedWorkerReachesTheNextOne() async throws {
        let owner = "\(UUID())/ext"
        let post = WebNotificationService.post
        defer { ExtensionNotificationService.forget(owner: owner); WebNotificationService.post = post }
        WebNotificationService.post = { _, _ in true }
        var woke = 0
        func next(_ worker: String) async throws -> [String] {
            let reply = try await ExtensionNotificationService.answer("notifications.next", ["worker": worker], owner: owner,
                                                                name: "Ext") as? [String: Any]
            return (reply?["events"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        }
        let created = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T"]],
                                                              owner: owner, name: "Ext", wake: { woke += 1 }) as? String
        let first = try XCTUnwrap(created)
        _ = try await ExtensionNotificationService.answer("notifications.create", ["options": ["title": "T"]], owner: owner, name: "Ext")
        // Worker A's poll is held, then WebKit unloads A: the click's reply goes nowhere.
        let dead = Task { try await next("A") }
        for _ in 0..<20 { await Task.yield() }
        ExtensionNotificationService.responded(owner: owner, id: first, action: "clicked")
        let lost = try await dead.value
        XCTAssertEqual(lost, [first])
        XCTAssertEqual(woke, 1, "releasing a held poll still loads the background")
        let again = try await next("B")
        XCTAssertEqual(again, [first], "the fresh worker gets it again")
        // B polls again: it had them, so they are not handed out a third time (and B is held).
        let held = Task { try await next("B") }
        for _ in 0..<20 { await Task.yield() }
        ExtensionNotificationService.forget(owner: owner)
        let none = try await held.value
        XCTAssertEqual(none, [])
    }
}
