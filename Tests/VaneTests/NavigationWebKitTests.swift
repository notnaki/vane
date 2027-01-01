import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools

/// Real WebKit plus deterministic replay of callbacks retained from actual loads.
@MainActor final class NavigationWebKitTests: XCTestCase {
    var server: NavigationHTTPFixture!
    var tab: Tab!
    private var nativeFixtureProfiles: Set<UUID> = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        tab = Tab(popup: config, isPrivate: false, profileID: UUID())
        nativeFixtureProfiles.insert(tab.profileID)
    }

    override func tearDown() async throws {
        tab.tearDown()
        tab = nil
        server.stop()
        server = nil
        let profiles = nativeFixtureProfiles
        nativeFixtureProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(profiles)
    }

    @discardableResult func load(_ path: String) async throws -> WKNavigation {
        let navigation = try XCTUnwrap(tab.web.load(URLRequest(url: try server.url(path))))
        try await compatibilityWait { self.tab.web.url == (try self.server.url(path)) && !self.tab.loading && !self.tab.web.isLoading }
        return navigation
    }

    /// Password fill stood aside for the load Stop had ended, on a page that never left.
    func testStopEndsTheLoadThePageWasLeavingFor() async throws {
        server.pages["/login"] = "<title>Login</title><a id='slow' href='/held'>Slow</a>"
        try await load("/login")
        server.heldPaths.insert("/held")
        defer { server.heldPaths.remove("/held") }
        let elsewhere = try server.url("/elsewhere"), login = try server.url("/login")
        _ = try await tab.web.evaluateJavaScript("document.getElementById('slow').click()")
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /held ") } && self.tab.loading }
        XCTAssertFalse(tab.leftPage(elsewhere), "a load is under way")
        tab.stop()
        try await compatibilityWait { self.tab.leftPage(elsewhere) }
        XCTAssertEqual(tab.address, login.absoluteString)
        XCTAssertFalse(tab.leftPage(login))
    }

    /// Back between two addresses of one page loads nothing, so nothing said it was over, and
    /// password fill stood aside until the next real page.
    func testBackWithinAPageLeavesNothingPending() async throws {
        try await load("/one")
        let one = try server.url("/one"), two = try server.url("/two")
        (tab.web as? LinkContextWebView)?.steps.input()    // the user clicked for it: Back passes over what a page does alone
        _ = try await tab.web.evaluateJavaScript("history.pushState({}, '', '/two'); void 0")
        try await compatibilityWait { self.tab.currentURL == two }
        tab.back()
        try await compatibilityWait { self.tab.currentURL == one && self.tab.leftPage(two) }
        XCTAssertEqual(tab.address, one.absoluteString)
    }

    /// A waking tab names its page before anything of it has arrived. Stopped there, WebKit has
    /// no url left, and a tab without one is not saved.
    func testStopKeepsTheAddressOfATabThatWasWaking() async throws {
        let sleeper = try server.url("/sleeper")
        try await load("/sleeper")
        tab.suspend()
        XCTAssertTrue(tab.suspended)
        server.heldPaths.insert("/sleeper")
        defer { server.heldPaths.remove("/sleeper") }
        tab.resume()
        try await compatibilityWait { self.server.requests.filter { $0.hasPrefix("GET /sleeper ") }.count == 2 && self.tab.loading }
        tab.stop()
        try await compatibilityWait { !self.tab.web.isLoading && self.tab.web.url == nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tab.currentURL, sleeper)
        XCTAssertEqual(tab.address, sleeper.absoluteString)
    }

    /// Woken with no network, a tab shows the error page. Try Again brings back the tab that slept,
    /// not the error page's own place in the Back list.
    func testTryAgainAfterAFailedWakeKeepsTheBackList() async throws {
        let first = try server.url("/first"), sleeper = try server.url("/sleeper")
        try await load("/first")
        try await load("/sleeper")
        tab.suspend()
        server.heldPaths.insert("/sleeper")
        tab.resume()
        try await compatibilityWait { self.tab.loading && self.server.requests.filter { $0.hasPrefix("GET /sleeper ") }.count == 2 }
        tab.webView(tab.web, didFailProvisionalNavigation: tab.navigationState.active,
                    withError: URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: sleeper]))
        try await compatibilityWait { self.tab.displayingNavigationError && !self.tab.loading }
        server.heldPaths.remove("/sleeper")
        _ = try? await tab.web.evaluateJavaScript("location.reload(); void 0")
        try await compatibilityWait { self.tab.title == "Page /sleeper" && !self.tab.displayingNavigationError && !self.tab.loading }
        XCTAssertEqual(tab.web.backForwardList.backList.map(\.url), [first])
    }

    /// Stop while a tab wakes, then Reload, did nothing: WebKit has no page to reload yet.
    func testReloadAfterStoppingAWakingTabKeepsTheBackList() async throws {
        let first = try server.url("/first")
        try await load("/first")
        try await load("/sleeper")
        tab.suspend()
        server.heldPaths.insert("/sleeper")
        tab.resume()
        try await compatibilityWait { self.tab.loading && self.server.requests.filter { $0.hasPrefix("GET /sleeper ") }.count == 2 }
        tab.stop()
        try await compatibilityWait { !self.tab.web.isLoading && self.tab.web.url == nil }
        server.heldPaths.remove("/sleeper")
        tab.reload()
        try await compatibilityWait {
            self.server.requests.filter { $0.hasPrefix("GET /sleeper ") }.count == 3 && !self.tab.loading && !self.tab.web.isLoading
        }
        XCTAssertEqual(tab.web.backForwardList.backList.map(\.url), [first])
    }

    /// Go Back on a certificate warning cancels the load. In a new tab that left no address.
    func testACancelledFirstLoadKeepsItsAddress() throws {
        let asked = try server.url("/asked")
        let load = try XCTUnwrap(tab.web.load(URLRequest(url: asked)))
        tab.webView(tab.web, didFailProvisionalNavigation: load, withError: URLError(.cancelled))
        XCTAssertEqual(tab.address, asked.absoluteString)
        XCTAssertEqual(tab.currentURL, asked)
    }

    func testPOSTReloadRequiresConsentInsteadOfRepeatingSubmission() async throws {
        server.pages["/form"] = "<title>Form</title><form method='post' action='/submit'><input name='value' value='once'></form>"
        try await load("/form")
        _ = try await tab.web.evaluateJavaScript("document.forms[0].submit()")
        try await compatibilityWait { self.server.submissions.count == 1 && !self.tab.web.isLoading && !self.tab.loading }
        let probe = NavigationActionProbe(tab: tab)
        tab.web.navigationDelegate = probe
        tab.reload()
        try await Task.sleep(for: .milliseconds(500))
        print("NAVIGATION POST reload actions: \(probe.actions)")
        XCTAssertEqual(server.submissions.count, 1, "An invisible tab cannot consent to resubmitting a POST")
        tab.hardReload()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.submissions.count, 1, "Reload from origin also needs consent")
        try await load("/after-form")
        tab.back()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.submissions.count, 1, "History may restore a cached form result but cannot silently send it again")
        let location = try await tab.web.evaluateJavaScript("location.href") as? String
        XCTAssertEqual(tab.address, location)
    }

    /// The error page has the form's address and nothing you typed: Try Again asked the site for
    /// that address and lost the form.
    func testAFormThatCouldNotBeSentIsKeptForTryAgain() async throws {
        server.pages["/form"] = "<title>Form</title><form method='post' action='http://127.0.0.1:2/submit'><input name='value' value='once'></form>"
        try await load("/form")
        _ = try await tab.web.evaluateJavaScript("document.forms[0].submit()")
        try await compatibilityWait { self.tab.displayingNavigationError && !self.tab.loading }
        XCTAssertEqual(tab.failedForm?.httpMethod, "POST")
        XCTAssertEqual(tab.failedForm?.httpBody, Data("value=once".utf8))
        try await load("/after-form")
        XCTAssertNil(tab.failedForm)
    }

    /// A typed name whose server is down on both: Try Again asked http ever after.
    func testATypedNameThatFailsOnBothIsTriedAgainOnBoth() async throws {
        let suite = "vane.plain-try-tests.\(UUID())", original = HTTPSOnly.defaults
        HTTPSOnly.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { HTTPSOnly.defaults = original; UserDefaults.dropScratchSuite(suite) }
        HTTPSOnly.enabled = false
        let typed = try XCTUnwrap(URL(string: "https://127.0.0.1:2/")), http = try XCTUnwrap(URL(string: "http://127.0.0.1:2/"))
        try await load("/one")
        tab.show(URLError(.cannotConnectToHost), in: tab.web, requested: typed, typed: true)
        XCTAssertEqual(tab.web.url, http)
        try await compatibilityWait { self.tab.displayingNavigationError && !self.tab.loading }
        XCTAssertEqual(tab.web.url, typed)
        var asked: [URL?] = []
        let watch = tab.web.observe(\.url, options: [.new]) { web, _ in MainActor.assumeIsolated { asked.append(web.url) } }
        defer { watch.invalidate() }
        _ = try await tab.web.evaluateJavaScript("setTimeout(() => location.reload()); 0")
        try await compatibilityWait { asked.contains(http) }
        try await compatibilityWait { self.tab.displayingNavigationError && !self.tab.loading && self.tab.web.url == typed }
        XCTAssertEqual(tab.typedFailure, typed, "the next Try Again asks for both as well")
        tab.go(try XCTUnwrap(URL(string: "http://localhost:2/")))
        XCTAssertEqual(tab.typedFailure, typed, "the error page stands until another page comes")
        tab.go(typed)
        XCTAssertNil(tab.typedFailure, "https was asked for by name")
        tab.show(URLError(.notConnectedToInternet), in: tab.web, requested: typed, typed: true)
        XCTAssertEqual(tab.typedFailure, typed, "back online, the site may be one without https")
    }

    /// Under memory pressure WebKit stops a site's service worker as soon as its last page
    /// goes, which a cross-site redirect does mid-load: the load fails with an error that
    /// names no URL. That left a blank tab with an empty address and nothing to reload.
    func testARedirectThatKillsItsServiceWorkerStillLoads() async throws {
        // What memory pressure does, without having to create any.
        let type = try XCTUnwrap(NSClassFromString("_WKWebsiteDataStoreConfiguration") as? NSObject.Type)
        let settings = try XCTUnwrap(type.init().perform(NSSelectorFromString("initNonPersistentConfiguration"))?
            .takeUnretainedValue() as? NSObject)
        try XCTSkipUnless(settings.responds(to: NSSelectorFromString("setServiceWorkerProcessTerminationDelayEnabled:")))
        settings.setValue(false, forKey: "serviceWorkerProcessTerminationDelayEnabled")
        let raw = (WKWebsiteDataStore.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = try XCTUnwrap(raw?.perform(NSSelectorFromString("_initWithConfiguration:"), with: settings)?
            .takeUnretainedValue() as? WKWebsiteDataStore)
        tab.tearDown()
        tab = Tab(popup: config, isPrivate: false, profileID: UUID())
        nativeFixtureProfiles.insert(tab.profileID)

        server.contentTypes["/sw.js"] = "text/javascript"
        server.pages["/sw.js"] = """
        addEventListener('install', () => skipWaiting());
        addEventListener('activate', e => e.waitUntil(clients.claim()));
        addEventListener('fetch', e => e.respondWith(fetch(e.request)));
        """
        server.pages["/register"] = """
        <title>Registering</title><script>navigator.serviceWorker.register('/sw.js')
          .then(() => navigator.serviceWorker.ready).then(() => document.title = 'Ready')</script>
        """
        server.pages["/landed"] = "<title>Landed</title>"
        let landed = try server.url("/landed")
        server.redirects["/start"] = landed
        tab.go(try server.url("/register", host: "localhost"))
        try await compatibilityWait { self.tab.title == "Ready" && !self.tab.loading }
        // A new tab, so the worker's only page is the one being redirected away from it.
        let fresh = WKWebViewConfiguration()
        fresh.websiteDataStore = config.websiteDataStore
        tab.tearDown()
        tab = Tab(popup: fresh, isPrivate: false, profileID: UUID())
        nativeFixtureProfiles.insert(tab.profileID)

        tab.go(try server.url("/start", host: "localhost"))
        try await compatibilityWait { self.tab.title == "Landed" && !self.tab.loading }
        XCTAssertEqual(tab.address, landed.absoluteString)
        XCTAssertFalse(tab.displayingNavigationError)
    }

    func testSimulatedHTTPSFailureNeverClaimsSecureConnection() async throws {
        let failed = URL(string: "https://unreachable.invalid/page")!
        tab.kind = .pinned
        tab.replaceHome(with: failed)
        tab.show(URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: failed]), in: tab.web)
        try await compatibilityWait { self.tab.title == "Connection refused" && !self.tab.loading }
        let model = SiteControlModel(tab)
        XCTAssertNotEqual(model.glyph, "lock")
        XCTAssertNotEqual(model.connection, "Connection is secure")
        XCTAssertFalse(tab.history.recent().contains { $0.url == failed.absoluteString })
        // Nor is the page called that, on disk or as a pin.
        XCTAssertEqual(tab.snapshot.title, "")
        XCTAssertNil(TidyTitles.pinnedName(for: failed, in: tab.profileID))
    }

    func testALocalPageCannotCopyAnotherLocalFileIntoDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-local-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Downloads.manager(for: tab.profileID).destinationDirectory = root
        defer { Downloads.forget(tab.profileID); try? FileManager.default.removeItem(at: root) }
        let page = root.appendingPathComponent("page.html"), secret = root.appendingPathComponent("History.sqlite")
        try Data("SQLite format 3\u{0}".utf8).write(to: secret)
        try Data("<title>Local</title><a href='History.sqlite'>x</a>".utf8).write(to: page)
        tab.go(page)
        try await compatibilityWait { self.tab.title == "Local" && !self.tab.loading }
        _ = try await tab.web.evaluateJavaScript("location.href = 'History.sqlite'; void 0")
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertTrue(Downloads.manager(for: tab.profileID).items.isEmpty)
        // Typed, it is refused as well, and the page that stays keeps its name.
        tab.go(secret)
        XCTAssertEqual(tab.title, "Local")
    }

    func testADownloadLinkDownloadsOncePerInputWithoutLoading() async throws {
        server.pages["/report"] = "<title>Report</title>report"
        server.pages["/links"] = """
        <title>Links</title><a id="report" href="/report" download="report.txt">Report</a>
        """
        try await load("/links")
        let manager = Downloads.manager(for: tab.profileID)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-download-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manager.destinationDirectory = root
        defer { manager.items.forEach { manager.cancel($0) }; Downloads.forget(tab.profileID); try? FileManager.default.removeItem(at: root) }
        let saved = AutoDownloads.lastInput
        defer { AutoDownloads.lastInput = saved }
        AutoDownloads.lastInput = saved + 1
        _ = try await tab.web.evaluateJavaScript("""
        const link = document.getElementById('report');
        link.click(); setTimeout(() => link.click(), 100); setTimeout(() => link.click(), 200); void 0
        """)
        try await compatibilityWait { !manager.items.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(manager.items.count, 1, "The page's own window is not on screen, so the second one is refused")
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /report ") }.count, 1)
        XCTAssertEqual(tab.web.url, try server.url("/links"))
    }

    func testPopupWithNoGestureIsBlockedAndOfferedUnlessTheSiteAllowsIt() async throws {
        var opened = 0
        var blocked: [URL?] = []
        tab.onPopup = { _, _, _ in opened += 1; return nil }
        tab.onPopupBlocked = { url, _ in blocked.append(url) }
        defer { tab.onPopup = nil; tab.onPopupBlocked = nil; SitePermissions.resetAll(profileID: tab.profileID) }
        tab.web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = Popup.readsGesture
        let page = "<title>Opener</title><script>window.open('/popup')</script>"
        let base = try server.url("/opener")
        // Block before anything has loaded: once Ask has shown a toast, the toast's own rate
        // limit would hide a Block that wrongly showed one too.
        let scope = try XCTUnwrap(SitePermissions.Scope(url: base, profileID: tab.profileID))
        SitePermissions.set(scope: scope, type: .popups, answer: false)
        tab.web.loadHTMLString(page, baseURL: base)
        try await compatibilityWait { self.tab.title == "Opener" && !self.tab.loading }
        XCTAssertEqual(opened, 0)
        XCTAssertTrue(blocked.isEmpty, "Block drops the popup without a toast")

        SiteControl.set(.popups, to: nil, on: tab)
        tab.web.loadHTMLString(page, baseURL: base)
        try await compatibilityWait { !blocked.isEmpty }
        XCTAssertEqual(blocked, [try server.url("/popup")])
        XCTAssertEqual(opened, 0)

        SiteControl.set(.popups, to: true, on: tab)
        tab.web.loadHTMLString(page, baseURL: base)
        try await compatibilityWait { opened == 1 }
        XCTAssertEqual(blocked.count, 1)
    }

    /// The click that opened the page is not one on it, and neither is one in another window.
    func testAPopupNeedsInputTheOpenPageHadItself() async throws {
        var opened = 0
        var blocked = 0
        let input = AutoDownloads.lastInput
        let windows = (0..<2).map { _ in
            NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        }
        windows.forEach { $0.isReleasedWhenClosed = false }
        windows[0].contentView?.addSubview(tab.web)
        var stamp = max(input, ProcessInfo.processInfo.systemUptime)
        func press(in window: NSWindow) throws {
            stamp += 1
            AutoDownloads.note(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10),
                modifierFlags: [], timestamp: stamp, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        tab.onPopup = { _, _, _ in opened += 1; return nil }
        tab.onPopupBlocked = { _, _ in blocked += 1 }
        defer {
            tab.onPopup = nil; tab.onPopupBlocked = nil; AutoDownloads.lastInput = input
            tab.web.removeFromSuperview(); windows.forEach { $0.close() }
            SitePermissions.resetAll(profileID: tab.profileID)
        }
        tab.web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = Popup.readsGesture
        try press(in: windows[0])    // the click that opens the page
        let base = try server.url("/opener")
        tab.web.loadHTMLString("""
            <title>Opening</title><p>Text</p><script>
            let left = 5;
            const timer = setInterval(() => {
              window.open('/popup');
              if (!--left) { clearInterval(timer); document.title = 'Opener'; }
            }, 50);
            </script>
            """, baseURL: base)
        try await compatibilityWait { self.tab.title == "Opener" && !self.tab.loading && blocked + opened > 0 }
        XCTAssertEqual(opened, 0)

        let open = "window.open('/popup'); void 0"
        _ = try? await tab.web.evaluateJavaScript(open)
        XCTAssertEqual(opened, 0, "nothing was pressed since the page opened")
        try press(in: windows[1])
        _ = try? await tab.web.evaluateJavaScript(open)
        XCTAssertEqual(opened, 0, "nor by a click in another window")
        try press(in: windows[0])
        _ = try? await tab.web.evaluateJavaScript(open)
        XCTAssertEqual(opened, 1, "a click after it opened counts")
        tab.userInputAt = .now
        try press(in: windows[1])
        _ = try? await tab.web.evaluateJavaScript(open)
        XCTAssertEqual(opened, 2)
    }

    func testPageLeavingForAnAllowedSiteCannotBorrowItsPopupAllow() async throws {
        var opened = 0
        var blocked: [(URL?, SitePermissions.Scope?)] = []
        tab.onPopup = { _, _, _ in opened += 1; return nil }
        tab.onPopupBlocked = { blocked.append(($0, $1)) }
        defer {
            tab.onPopup = nil; tab.onPopupBlocked = nil
            server.heldPaths.remove("/held")
            SitePermissions.resetAll(profileID: tab.profileID)
        }
        tab.web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = Popup.readsGesture
        let destination = try server.url("/held")
        let allowed = try XCTUnwrap(SitePermissions.Scope(url: destination, profileID: tab.profileID))
        SitePermissions.set(scope: allowed, type: .popups, answer: true)
        server.heldPaths.insert("/held")
        try await attemptPopupBehindHeldNavigation(leaving: URL(string: "https://leaving.example/")!,
                                                   destination: destination)
        XCTAssertEqual(tab.web.url, destination, "the outgoing document is running behind a provisional destination")
        XCTAssertTrue(server.requests.contains { $0.hasPrefix("GET /held ") })
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(blocked.first?.1?.host, "leaving.example", "the toast names, and its Allow saves, the page that asked")
    }

    func testPageLeavingForAnotherOriginKeepsItsSilentPopupBlock() async throws {
        var opened = 0
        var blocked = 0
        tab.onPopup = { _, _, _ in opened += 1; return nil }
        tab.onPopupBlocked = { _, _ in blocked += 1 }
        defer {
            tab.onPopup = nil; tab.onPopupBlocked = nil
            server.heldPaths.remove("/held")
            SitePermissions.resetAll(profileID: tab.profileID)
        }
        tab.web.configuration.preferences.javaScriptCanOpenWindowsAutomatically = Popup.readsGesture
        let leaving = try server.url("/blocked-opener")
        let destination = try server.url("/held", host: "localhost")
        let scope = try XCTUnwrap(SitePermissions.Scope(url: leaving, profileID: tab.profileID))
        SitePermissions.set(scope: scope, type: .popups, answer: false)
        server.heldPaths.insert("/held")
        try await attemptPopupBehindHeldNavigation(leaving: leaving, destination: destination)
        XCTAssertEqual(tab.web.url, destination, "the outgoing document is running behind a provisional destination")
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(blocked, 0, "the outgoing document's Block remains silent while another origin loads")
    }

    /// One original compatibility budget covers document admission, navigation and the attempt.
    /// The page owns both timers: public native JavaScript evaluation carries a user gesture,
    /// so it may only write flags, never create a timer or invoke the action under test.
    private func attemptPopupBehindHeldNavigation(leaving: URL, destination: URL) async throws {
        let owner = tab!
        let web = owner.web
        let token = UUID().uuidString
        let deadline = ContinuousClock.now + .seconds(10)
        let navigation = NavigationActionProbe(tab: owner)
        let popup = NavigationPopupProbe(tab: owner)
        web.navigationDelegate = navigation
        web.uiDelegate = popup
        defer {
            web.navigationDelegate = owner
            web.uiDelegate = owner
        }
        func wait(_ phase: String, until condition: () async throws -> Bool) async throws {
            while ContinuousClock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Outgoing popup fixture timed out at \(phase); url=\(web.url?.absoluteString ?? "nil"), loading=\(web.isLoading), heldRequests=\(server.requests.filter { $0.hasPrefix("GET /held ") }.count), SDKAttempts=\(popup.attempts.count)")
            throw NSError(domain: "CompatibilityTimeout", code: 1)
        }
        let page = """
        <script>
        const fixture = window.__outgoingPopupFixture = {
            token: '\(token)', navigate: false, popup: false, attempts: 0
        };
        const navigationTimer = setInterval(() => {
            if (!fixture.navigate) return;
            clearInterval(navigationTimer);
            location.href = '\(destination.absoluteString)';
        }, 20);
        const popupTimer = setInterval(() => {
            if (!fixture.popup) return;
            clearInterval(popupTimer);
            fixture.attempts++;
            window.open('/popup');
            document.title = 'Popup attempted';
        }, 20);
        </script>
        """
        web.loadHTMLString(page, baseURL: leaving)
        let untouchedOutgoingDocument = "window.__outgoingPopupFixture?.token === '\(token)' && location.href === '\(leaving.absoluteString)' && window.__outgoingPopupFixture.attempts === 0"
        try await wait("outgoing document") {
            guard self.tab === owner, owner.existingWeb === web, web.url == leaving,
                  owner.currentURL == leaving, !owner.loading, !web.isLoading else { return false }
            return try await web.evaluateJavaScript(untouchedOutgoingDocument) as? Bool == true
        }
        _ = try await web.evaluateJavaScript("window.__outgoingPopupFixture.navigate = true")
        try await wait("held provisional navigation") {
            guard self.tab === owner, owner.existingWeb === web, self.server.heldPaths.contains("/held"),
                  self.server.requests.contains(where: { $0.hasPrefix("GET /held ") }),
                  web.url == destination, owner.loading, web.isLoading else { return false }
            return try await web.evaluateJavaScript(untouchedOutgoingDocument) as? Bool == true
        }
        XCTAssertTrue(popup.attempts.isEmpty, "no popup may precede navigation admission")
        _ = try await web.evaluateJavaScript("window.__outgoingPopupFixture.popup = true")
        try await wait("page-owned popup and SDK callback") {
            owner.title == "Popup attempted" && !popup.attempts.isEmpty
        }
        XCTAssertEqual(popup.attempts.count, 1, "a real SDK request must reach Vane even when Block is silent")
        let attempt = try XCTUnwrap(popup.attempts.first)
        XCTAssertFalse(attempt.gesture, "the page-owned timer must not inherit native evaluation's user gesture")
        XCTAssertTrue(attempt.mainFrame)
        XCTAssertEqual(attempt.scheme, leaving.scheme)
        XCTAssertEqual(attempt.host, leaving.host)
        XCTAssertEqual(attempt.port, leaving.port ?? 0)
        XCTAssertEqual(attempt.provisionalURL, destination)
        XCTAssertTrue(attempt.loading)
        let exactOutgoingDocument = "window.__outgoingPopupFixture?.token === '\(token)' && location.href === '\(leaving.absoluteString)' && window.__outgoingPopupFixture.attempts === 1"
        let outgoing = try await web.evaluateJavaScript(exactOutgoingDocument) as? Bool
        XCTAssertEqual(outgoing, true)
        print("NAVIGATION_POPUP_ADMITTED requested=true outgoing=\(leaving.absoluteString) sdkSource=\(attempt.scheme)://\(attempt.host):\(attempt.port) gesture=\(attempt.gesture) sdkURL=\(attempt.provisionalURL?.absoluteString ?? "nil") loading=\(attempt.loading) attempts=\(popup.attempts.count)")
    }

    func testHeldCrossSiteNavigationRejectsEarlyAndRetiredURLUpdates() async throws {
        let old = try await load("/old")
        let shown = try server.url("/old")
        let destination = try server.url("/held", host: "localhost")
        server.heldPaths.insert("/held")
        tab.go(destination)
        try await compatibilityWait {
            self.server.requests.contains { $0.hasPrefix("GET /held ") } && self.tab.web.url == destination
        }
        let location = try await tab.web.evaluateJavaScript("location.href") as? String
        XCTAssertEqual(location, shown.absoluteString, "The provisional destination has no document yet")
        XCTAssertEqual(tab.address, shown.absoluteString)
        for callback in ["start", "commit", "finish"] {
            switch callback {
            case "start": tab.webView(tab.web, didStartProvisionalNavigation: old)
            case "commit": tab.webView(tab.web, didCommit: old)
            default: tab.webView(tab.web, didFinish: old)
            }
            XCTAssertEqual(tab.address, shown.absoluteString, "Retired \(callback) must not publish a provisional URL")
            XCTAssertEqual(tab.currentURL, shown, "Retired \(callback) must not change the saved page")
            XCTAssertTrue(tab.loading)
        }
        server.heldPaths.remove("/held")
        try await compatibilityWait { self.tab.title == "Page /held" && !self.tab.loading }
        XCTAssertEqual(tab.address, destination.absoluteString)
        XCTAssertEqual(tab.currentURL, destination)
    }

    /// Ownership handed mid-load to a navigation WebKit never finishes (a same-document
    /// policy answer) used to drop the real load's didFinish and leave the page "loading".
    func testLoadStrandedByUnfinishedOwnedNavigationStillSettles() async throws {
        // Committed, still loading a held image: past the response policy, so only the
        // didFinish is dropped (as on a loaded page whose bar never cleared).
        server.pages["/slow"] = "<title>Slow</title><img src='/held'>"
        server.heldPaths.insert("/held")
        tab.go(try server.url("/slow"))
        try await compatibilityWait {
            self.tab.loading && self.tab.web.title == "Slow"
                && self.server.requests.contains { $0.hasPrefix("GET /held ") }
        }
        // A real navigation (a bare WKNavigation() traps when weakly retired) whose
        // callbacks go to another view, so this tab never sees it finish.
        let elsewhere = WKWebView()
        tab.expectNavigation(elsewhere.loadHTMLString("", baseURL: nil))
        server.heldPaths.remove("/held")
        try await compatibilityWait { !self.tab.web.isLoading }
        try await compatibilityWait { !self.tab.loading }
    }

    /// The same before the load commits: its commit is dropped too, or on macOS 27 the load is
    /// refused. Either way the address is that of the page on screen, and nothing is pending.
    func testAddressFollowsAStrandedLoad() async throws {
        try await load("/shown")
        let destination = try server.url("/held")
        server.heldPaths.insert("/held")
        tab.go(destination)
        try await compatibilityWait { self.tab.loading && self.server.requests.contains { $0.hasPrefix("GET /held ") } }
        let elsewhere = WKWebView()
        tab.expectNavigation(elsewhere.loadHTMLString("", baseURL: nil))
        server.heldPaths.remove("/held")
        let another = try XCTUnwrap(URL(string: "https://another.example/"))
        try await compatibilityWait { !self.tab.loading && !self.tab.web.isLoading && self.tab.leftPage(another) }
        XCTAssertEqual(tab.currentURL, tab.web.url)
        XCTAssertEqual(tab.address, tab.web.url?.absoluteString)
    }

    func testFirstHeldLoadSurvivesSessionSnapshotAndPinning() async throws {
        let profile = UUID()
        nativeFixtureProfiles.insert(profile)
        let space = Space(name: "First navigation fixture", profileID: profile)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile))
        let store = TabStore(profileID: profile, space: space, session: [])
        var stores = [store]
        defer {
            for owner in stores {
                owner.tabs.forEach { $0.tearDown() }
                owner.dropStashes()
                TabStore.all.removeAll { $0 === owner }
                SharedTabs.release(owner.tabs)
            }
            ExtensionHost.forget(profile)
        }
        let destination = try server.url("/first-held")
        server.heldPaths.insert("/first-held")
        let first = store.newBlankTab(loading: destination)
        XCTAssertEqual(first.currentURL, destination, "An explicit initial request must be restorable before policy runs")
        XCTAssertEqual(first.address, destination.absoluteString, "A tab without a document should identify its requested page")
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /first-held ") } }
        XCTAssertTrue(Session.save())
        let file = ProfileManager.sessionURL(for: profile, in: Store.directory)
        var entries = Session.decode(try Data(contentsOf: file)).flatMap { $0 }
        XCTAssertEqual(entries.map(\.url), [destination.absoluteString])
        first.kind = .pinned
        store.savePins()
        XCTAssertEqual(first.homeURL, destination)
        XCTAssertTrue(Session.save())
        entries = Session.decode(try Data(contentsOf: file)).flatMap { $0 }
        XCTAssertEqual(entries.map(\.url), [destination.absoluteString])
        XCTAssertEqual(entries.first?.home, destination.absoluteString)
        XCTAssertEqual(ProfileManager.shared.spaces(for: profile).first?.pinnedTabURLs, [destination])
        first.tearDown()
        store.dropStashes()
        TabStore.all.removeAll { $0 === store }
        SharedTabs.release(store.tabs)
        let restored = TabStore(profileID: profile, space: space, session: entries)
        stores.append(restored)
        XCTAssertEqual(restored.tabs.count, 1)
        XCTAssertEqual(restored.tabs.first?.currentURL, destination)
        XCTAssertEqual(restored.tabs.first?.homeURL, destination)
        let restoredFirst = try XCTUnwrap(restored.tabs.first)
        restoredFirst.resume()
        server.heldPaths.remove("/first-held")
        try await compatibilityWait { restoredFirst.title == "Page /first-held" && !restoredFirst.loading }
        XCTAssertEqual(restoredFirst.currentURL, destination)
    }

    func testHeldCrossSiteHistoryRedirectKeepsCommittedAddress() async throws {
        // Force history traversal to fetch, rather than restoring a cached document.
        let preferences = tab.web.configuration.preferences
        guard preferences.responds(to: NSSelectorFromString("_setUsesPageCache:")) else {
            throw XCTSkip("WebKit page-cache control unavailable for held history fixture")
        }
        preferences.setValue(false, forKey: "usesPageCache")
        for menuJump in [false, true] {
            let suffix = menuJump ? "menu" : "back"
            let firstPath = "/history-first-\(suffix)"
            let heldPath = "/history-held-\(suffix)"
            server.pages[firstPath] = "<title>History first</title>"
            tab.go(try server.url(firstPath))
            try await compatibilityWait { self.tab.title == "History first" && !self.tab.loading }
            let item = try XCTUnwrap(tab.web.backForwardList.currentItem)
            let shown = try server.url("/history-other-\(suffix)", host: "localhost")
            tab.go(shown)
            try await compatibilityWait { self.tab.web.url == shown && !self.tab.loading && !self.tab.web.isLoading }
            let destination = try server.url(heldPath)
            server.redirects[firstPath] = destination
            server.heldPaths.insert(heldPath)
            if menuJump { _ = tab.web.go(to: item) }
            else { tab.back() }
            XCTAssertEqual(tab.currentURL, shown, "A history command must not publish its destination synchronously")
            try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET \(heldPath) ") } }
            XCTAssertEqual(tab.address, shown.absoluteString)
            XCTAssertEqual(tab.currentURL, shown)
            server.heldPaths.remove(heldPath)
            try await compatibilityWait { self.tab.title == "Page \(heldPath)" && !self.tab.loading }
            XCTAssertEqual(tab.currentURL, destination)
            XCTAssertEqual(tab.address, destination.absoluteString)
        }
    }

    func testOldDocumentHistoryMutationCannotUnlockHeldNavigation() async throws {
        try await load("/live-document")
        let shown = try server.url("/live-document")
        let destination = try server.url("/first-held", host: "localhost")
        server.redirects["/first-held"] = try server.url("/second-held", host: "localhost")
        server.heldPaths = ["/first-held", "/second-held"]
        tab.go(destination)
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /first-held ") } }
        _ = try await tab.web.evaluateJavaScript("history.pushState({}, '', '/mutated#section')")
        server.heldPaths.remove("/first-held")
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /second-held ") } }
        XCTAssertEqual(tab.currentURL?.host, shown.host)
        XCTAssertEqual(URL(string: tab.address)?.host, shown.host)
        tab.stop()
        let actual = try await tab.web.evaluateJavaScript("location.href") as? String
        try await compatibilityWait { self.tab.address == actual }
        XCTAssertEqual(tab.currentURL?.absoluteString, actual)
        XCTAssertEqual(actual, try server.url("/mutated#section").absoluteString)
    }

    func testPageInitiatedCrossSiteNavigationKeepsDisplayedOrigin() async throws {
        try await load("/initiator")
        let shown = try server.url("/initiator")
        let destination = try server.url("/page-held", host: "localhost")
        server.heldPaths.insert("/page-held")
        _ = try await tab.web.evaluateJavaScript("location.href = '\(destination.absoluteString)'; void 0")
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /page-held ") } }
        XCTAssertEqual(tab.address, shown.absoluteString)
        XCTAssertEqual(tab.currentURL, shown)
        server.heldPaths.remove("/page-held")
        try await compatibilityWait { self.tab.title == "Page /page-held" && !self.tab.loading }
        XCTAssertEqual(tab.currentURL, destination)
    }

    /// A link clicked before the page had finished put the link's address in History, under the
    /// title of the page it was on, before anything of it had arrived.
    func testLinkClickedBeforeThePageFinishedIsNotAVisitYet() async throws {
        server.pages["/unfinished"] = "<title>Unfinished</title><img src='/held-image'>"
        server.heldPaths = ["/held-image", "/not-yet"]
        defer { server.heldPaths = [] }
        let destination = try server.url("/not-yet", host: "localhost")
        tab.go(try server.url("/unfinished"))
        try await compatibilityWait {
            self.tab.loading && self.tab.web.title == "Unfinished"
                && self.server.requests.contains { $0.hasPrefix("GET /held-image ") }
        }
        _ = try await tab.web.evaluateJavaScript("location.href = '\(destination.absoluteString)'; void 0")
        try await compatibilityWait { self.server.requests.contains { $0.hasPrefix("GET /not-yet ") } }
        _ = await tab.history.flushPendingWrites()
        XCTAssertFalse(tab.history.recent().contains { $0.url == destination.absoluteString })
    }

    func testNewNavigationDismissesPendingHTTPAuthentication() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.orderFront(nil)
        defer { window.close() }
        server.authPaths.insert("/auth")
        tab.go(try server.url("/auth"))
        try await compatibilityWait { window.attachedSheet != nil }
        tab.go(try server.url("/after-auth"))
        try await compatibilityWait { self.tab.title == "Page /after-auth" && !self.tab.loading && window.attachedSheet == nil }
        XCTAssertEqual(tab.address, try server.url("/after-auth").absoluteString)
        XCTAssertFalse(server.requests.contains { $0.lowercased().contains("authorization:") })
    }

    func testRestoringSimulatedHTTPSFailureDoesNotRegainSecureClaim() async throws {
        // Refused at once: a made-up name fails only as fast as the machine's DNS says no.
        let failed = URL(string: "https://127.0.0.1:2/restore")!
        tab.show(URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: failed]), in: tab.web)
        try await compatibilityWait { self.tab.title == "Connection refused" && !self.tab.loading }
        let restored = Tab(isPrivate: true, profileID: UUID())
        defer { restored.tearDown() }
        restored.park(url: failed, tab.snapshot)
        restored.resume()
        try await compatibilityWait { !restored.web.isLoading && !restored.loading && restored.title != "New Tab" }
        print("NAVIGATION restored failure: title=\(restored.title), connection=\(SiteControlModel(restored).connection)")
        XCTAssertNotEqual(SiteControlModel(restored).glyph, "lock")
        XCTAssertNotEqual(SiteControlModel(restored).connection, "Connection is secure")
    }

}

@MainActor private final class NavigationActionProbe: NSObject, WKNavigationDelegate {
    let tab: Tab
    var actions: [String] = []
    init(tab: Tab) { self.tab = tab }
    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        actions.append("type=\(action.navigationType.rawValue) method=\(action.request.httpMethod ?? "nil")")
        tab.webView(web, decidePolicyFor: action, decisionHandler: decisionHandler)
    }
    func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        tab.webView(web, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webView(_ web: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) { tab.webView(web, didReceiveServerRedirectForProvisionalNavigation: navigation) }
    func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { tab.webView(web, didStartProvisionalNavigation: navigation) }
    func webView(_ web: WKWebView, didCommit navigation: WKNavigation!) { tab.webView(web, didCommit: navigation) }
    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) { tab.webView(web, didFinish: navigation) }
    func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { tab.webView(web, didFailProvisionalNavigation: navigation, withError: error) }
}

/// Observe the public WebKit action and forward it unchanged through production policy.
@MainActor private final class NavigationPopupProbe: NSObject, WKUIDelegate {
    struct Attempt {
        let gesture: Bool
        let mainFrame: Bool
        let scheme: String
        let host: String
        let port: Int
        let provisionalURL: URL?
        let loading: Bool
    }
    let tab: Tab
    var attempts: [Attempt] = []
    init(tab: Tab) { self.tab = tab }
    func webView(_ web: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let source = action.sourceFrame.securityOrigin
        attempts.append(Attempt(gesture: Popup.userInitiated(action), mainFrame: action.sourceFrame.isMainFrame,
                                scheme: source.protocol, host: source.host, port: source.port,
                                provisionalURL: web.url, loading: web.isLoading))
        return tab.webView(web, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures)
    }
}
