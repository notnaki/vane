import AppKit
import Network
import WebKit
import XCTest
@testable import vane

@MainActor final class BlockerWebKitTests: XCTestCase {
    func testCaseAndNarrowedResourceOptionsActuallyControlScriptLoading() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let server = try BlockerFixtureServer()
        let base = try await server.start()
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        for (source, expectedLoaded) in [("/ad.js$match-case,script,image,~image", false),
                                          ("/Ad.js$match-case", true), ("/Ad.js", false),
                                          (#"/\/ad[a-z]*\.js$/$script"#, false),
                                          (#"/\/Ad[a-z]*\.js$/$script,match-case"#, true),
                                          (#"/\/ad[0-9]+\.js$/$script"#, true),
                                          (#"/^http:\/\/127\.0\.0\.1:[0-9]+\/ad\.js$/$script"#, false),
                                          (#"/\/a[d]?\.js$/$script"#, false),
                                          (#"/\/a[^x]+\.js$/$script"#, false),
                                          (#"/\/a[^d]+\.js$/$script"#, true),
                                          ("/ad.js$script\n/ad.js$script,badfilter", true),
                                          ("/ad.js$script\n/ad.js$image,badfilter", false),
                                          ("/ad.js$script\n@@/ad.js$script\n@@/ad.js$script,badfilter", false),
                                          ("/ad.js$script\n@@/ad.js$script,1p\n@@/ad.js$script,~third-party,badfilter", false),
                                          ("/ad.js$script\n@@/ad.js$script\n/ad.js$script,badfilter", true),
                                          ("/ad.js$script\n/ad.js$script,badfilter\n.js$script", false)] {
            let conversion = Blocker.convert(source + "\n||unused.invalid^")
            XCTAssertGreaterThan(conversion.rules, 0)
            XCTAssertEqual(conversion.skipped, 0)
            let compiled = try await store.compileContentRuleList(
                forIdentifier: UUID().uuidString, encodedContentRuleList: conversion.json)
            let rules = try XCTUnwrap(compiled)
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(rules)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: configuration)
            let delegate = BlockerNavigationFixture()
            web.navigationDelegate = delegate
            defer { web.stopLoading(); web.navigationDelegate = nil }
            web.load(URLRequest(url: base))
            let deadline = Date().addingTimeInterval(10)
            while !delegate.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(delegate.finished, source)
            let loaded = try await web.evaluateJavaScript("window.adLoaded === true") as? Bool
            XCTAssertEqual(loaded, expectedLoaded, source)
            try await store.removeContentRuleList(forIdentifier: rules.identifier)
        }
    }

    func testChunkedPoliciesBlockRequestsAndHideElementsWhilePreservingCrossListExceptions() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let server = try BlockerFixtureServer()
        let base = try await server.start()
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        for (override, excepted, expected) in [("", false, [false, false]),
                                               ("@@/ad.js$script", false, [true, false]),
                                               ("/ad.js$script,badfilter", false, [true, false]),
                                               ("@@/unrelated$script", false, [false, false]),
                                               ("", true, [true, true])] {
            let conversion = Blocker.convertSources(["/ad.js$script\n##.ad\n||unused.invalid^\n||another.invalid^", override],
                                                    excludingHosts: excepted ? ["127.0.0.1"] : [])
            let lists = try await Blocker.compileRuleLists(conversion.json, store: store, ruleLimit: 2)
            XCTAssertGreaterThan(lists.count, 1)
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            lists.forEach(configuration.userContentController.add)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: configuration)
            let navigation = BlockerNavigationFixture()
            web.navigationDelegate = navigation
            let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = web
            defer { web.stopLoading(); web.navigationDelegate = nil; window.close() }
            web.load(URLRequest(url: base))
            let deadline = Date().addingTimeInterval(10)
            while !navigation.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(navigation.finished)
            let result = try await web.evaluateJavaScript("[window.adLoaded === true, getComputedStyle(document.querySelector('.ad')).display !== 'none']") as? [Bool]
            XCTAssertEqual(result, expected, "override \(override), site exception \(excepted)")
            for list in lists { try await store.removeContentRuleList(forIdentifier: list.identifier) }
        }
    }

    func testRepresentativeRulesFromAllFourSubscriptionsBlockActualRequests() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let paths = ["/88/tag.min.js", "/__utm.js", "/1_cookie.js", "/adscript.js"]
        let server = try BlockerFixtureServer(scriptPaths: paths + ["/control.js"])
        let base = try await server.start()
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        // Network samples from EasyList, EasyPrivacy, Cookie Notices and Liste FR.
        var texts = paths
        texts.append("###ACCETTA_COOKIES")
        if let sourceDirectory = ProcessInfo.processInfo.environment["VANE_FILTER_LIST_DIRECTORY"] {
            texts = try ["easylist", "easyprivacy", "easylist-cookie", "liste-fr"].map {
                try BlockerFiles.readText(URL(fileURLWithPath: sourceDirectory).appendingPathComponent($0 + ".txt"))
            }
        }
        let conversion = try Blocker.convertBoundedSources(texts)
        let lists = try await Blocker.compileRuleLists(conversion.json, store: store,
                                                       ruleLimit: texts.count == 5 ? 2 : 150_000)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        lists.forEach(configuration.userContentController.add)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: configuration)
        let navigation = BlockerNavigationFixture()
        web.navigationDelegate = navigation
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        defer { web.stopLoading(); web.navigationDelegate = nil; window.close() }
        web.load(URLRequest(url: base))
        let deadline = Date().addingTimeInterval(10)
        while !navigation.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(navigation.finished)
        let loaded = try await web.evaluateJavaScript("window.fixtureLoaded") as? [String]
        XCTAssertEqual(loaded, ["/control.js"])
        let hidden = try await web.evaluateJavaScript("getComputedStyle(document.getElementById('ACCETTA_COOKIES')).display === 'none'") as? Bool
        XCTAssertEqual(hidden, true)
        for path in paths { XCTAssertEqual(server.requestCount(path), 0, path) }
        XCTAssertEqual(server.requestCount("/control.js"), 1)
        for list in lists { try await store.removeContentRuleList(forIdentifier: list.identifier) }
    }

    func testExactSiteExceptionAllowsBlockedRequestsAndCosmeticsOnlyOnThatHost() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let server = try BlockerFixtureServer()
        let base = try await server.start()
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let source = "|\(base.absoluteString)/ad.js|\n##.ad"
        for (host, excepted, expectedLoaded) in [("127.0.0.1", false, false), ("127.0.0.1", true, true), ("localhost", true, false)] {
            let conversion = Blocker.convert(source, excludingHosts: excepted ? ["127.0.0.1"] : [])
            let compiled = try await store.compileContentRuleList(forIdentifier: UUID().uuidString, encodedContentRuleList: conversion.json)
            let rules = try XCTUnwrap(compiled)
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(rules)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: configuration)
            let delegate = BlockerNavigationFixture()
            web.navigationDelegate = delegate
            let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = web
            defer { web.stopLoading(); web.navigationDelegate = nil; window.close() }
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            components.host = host
            web.load(URLRequest(url: components.url!))
            let deadline = Date().addingTimeInterval(10)
            while !delegate.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(delegate.finished)
            let result = try await web.evaluateJavaScript("[window.adLoaded === true, getComputedStyle(document.querySelector('.ad')).display !== 'none']") as? [Bool]
            XCTAssertEqual(result, [expectedLoaded, expectedLoaded], "Host \(host), exception \(excepted)")
            try await store.removeContentRuleList(forIdentifier: rules.identifier)
        }
    }
}

@MainActor private final class BlockerNavigationFixture: NSObject, WKNavigationDelegate {
    var finished = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
}

private final class BlockerFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "vane-blocker-fixture")
    private var base: String = ""
    private let lock = NSLock()
    private var requests: [String: Int] = [:]
    func requestCount(_ path: String) -> Int { lock.withLock { requests[path, default: 0] } }
    init(scriptPaths: [String] = ["/ad.js"]) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                self.lock.withLock { self.requests[path, default: 0] += 1 }
                let script = scriptPaths.contains(path)
                let scripts = scriptPaths.map { "<script src='\(self.base)\($0)'></script>" }.joined()
                let encodedPath = String(decoding: try! JSONEncoder().encode(path), as: UTF8.self)
                let body = script ? "window.adLoaded = true; (window.fixtureLoaded ??= []).push(\(encodedPath));" : "<!doctype html><html><body><div class='ad'>Ad</div><div id='ACCETTA_COOKIES'>Cookies</div>\(scripts)</body></html>"
                let type = script ? "application/javascript" : "text/html"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let self, let port = self.listener.port else { return }
                    self.base = "http://127.0.0.1:\(port.rawValue)"
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: self.base)!)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
    func stop() { listener.cancel() }
}

extension BlockerWebKitTests {
    func testLinkedSettingsOperationsPublishPersistedSnapshotsIntoActualWebKitLoads() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let defaults = UserDefaults.vane
        let saved = defaults.object(forKey: LocalFilterSources.snapshotsKey)
        func restore() {
            if let saved { defaults.set(saved, forKey: LocalFilterSources.snapshotsKey) }
            else { defaults.removeObject(forKey: LocalFilterSources.snapshotsKey) }
        }
        defer { restore() }
        defaults.removeObject(forKey: LocalFilterSources.snapshotsKey)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("filters.txt")
        try Data("/ad.js$script".utf8).write(to: file)
        let manager = LocalFilterSources(defaults: defaults, directory: root.appendingPathComponent("grants"),
            transaction: { try await Blocker.commitLinkedSources($0) })
        try await manager.link(file)
        let id = manager.items[0].id
        let server = try BlockerFixtureServer()
        let base = try await server.start()
        defer { server.stop() }
        for operation in 0..<4 {
            if operation == 1 {
                // An atomic source replacement must reach the installed WebKit list.
                try Data("/different.js$script".utf8).write(to: file, options: .atomic)
                await manager.refresh(id)
            } else if operation == 2 {
                try Data("/ad.js$script".utf8).write(to: file, options: .atomic)
                await manager.refresh(id)
                await manager.setEnabled(id, enabled: false)
            } else if operation == 3 { await manager.remove(id) }
            await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            Blocker.apply(to: config)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: config)
            let navigation = BlockerNavigationFixture()
            web.navigationDelegate = navigation
            web.load(URLRequest(url: base))
            let deadline = Date().addingTimeInterval(10)
            while !navigation.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(navigation.finished)
            let loaded = try await web.evaluateJavaScript("window.adLoaded === true") as? Bool
            XCTAssertEqual(loaded, operation != 0, "Linked operation \(operation)")
            web.stopLoading(); web.navigationDelegate = nil
        }
        XCTAssertTrue(manager.items.isEmpty)
        restore()
        await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
    }
}

extension BlockerWebKitTests {
    /// CI: the scriptlet script runs at document start in the page world, so the page's
    /// first inline script already sees the constant; a site exception skips it entirely.
    func testScriptletsRunBeforeTheFirstInlineScriptAndRespectSiteExceptions() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let table = Blocker.convert("scriptlet.example##+js(set, vaneFlag, true)\nscriptlet.example##+js(rc, ad, #box)\n"
            + "other.example##+js(set, vaneOther, 1)").scriptlets
        let html = "<html><head><script>window.seen = [window.vaneFlag === true, window.vaneOther === undefined];</script></head>"
            + "<body><div id='box' class='ad keep'></div></body></html>"
        for (excepted, expected) in [(false, "true,true,keep"), (true, "false,true,ad keep")] {
            let source = try XCTUnwrap(Scriptlets.source(table: table, siteExceptions: excepted ? ["scriptlet.example"] : []))
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                                           forMainFrameOnly: false, in: .page))
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            let delegate = BlockerNavigationFixture()
            web.navigationDelegate = delegate
            defer { web.stopLoading(); web.navigationDelegate = nil }
            web.loadHTMLString(html, baseURL: URL(string: "https://scriptlet.example/")!)
            let deadline = Date().addingTimeInterval(10)
            var result: String?
            while Date() < deadline {
                if delegate.finished {
                    result = try await web.evaluateJavaScript("[...seen, document.getElementById('box').className].join()") as? String
                    if result == expected { break }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(delegate.finished, "excepted \(excepted)")
            XCTAssertEqual(result, expected, "excepted \(excepted)")
        }
    }
}
