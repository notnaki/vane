import AppKit
import WebKit
import XCTest
@testable import vane

/// Opt-in: VANE_PAGE_LOAD_PROFILE=1. Bare vs production content controller, one page + N iframes.
@MainActor final class PageLoadProbeTests: XCTestCase {
    final class Server: NSObject, WKURLSchemeHandler {
        let frames: Int
        init(frames: Int) { self.frames = frames }
        func webView(_ w: WKWebView, start task: WKURLSchemeTask) {
            let url = task.request.url!
            let body: String
            if url.path == "/" {
                let iframes = (0..<frames).map { "<iframe src='/f\($0)' width=200 height=100></iframe>" }.joined()
                let filler = String(repeating: "<p>Lorem <a href='#'>ipsum</a> dolor <span>sit</span> amet.</p>", count: 400)
                body = "<!doctype html><html><head><title>t</title></head><body>\(filler)\(iframes)</body></html>"
            } else {
                body = "<!doctype html><html><body><p>frame <a href='#'>x</a></p><input></body></html>"
            }
            let data = Data(body.utf8)
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html", "Content-Length": "\(data.count)"])!)
            task.didReceive(data); task.didFinish()
        }
        func webView(_ w: WKWebView, stop task: WKURLSchemeTask) {}
    }
    final class Done: NSObject, WKNavigationDelegate {
        var finished = false
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { finished = true }
    }

    private func once(controller: WKUserContentController, frames: Int) async throws -> (wall: Double, js: Double) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController = controller
        cfg.setURLSchemeHandler(Server(frames: frames), forURLScheme: "vperf")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: cfg)
        let done = Done(); web.navigationDelegate = done
        let start = Date.now
        web.load(URLRequest(url: URL(string: "vperf://h/")!))
        let deadline = Date.now.addingTimeInterval(10)
        while !done.finished {
            if Date.now > deadline { throw NSError(domain: "PageLoadProbeTimeout", code: 1) }
            try await Task.sleep(for: .milliseconds(1))
        }
        let wall = Date.now.timeIntervalSince(start) * 1000
        let js = try await web.evaluateJavaScript("(() => { const n = performance.getEntriesByType('navigation')[0]; return n.loadEventStart - n.startTime })()") as? Double ?? -1
        web.stopLoading()
        return (wall, js)
    }

    func testPageLoadDiagnostics() async throws {
        guard ProcessInfo.processInfo.environment["VANE_PAGE_LOAD_PROFILE"] == "1" else { throw XCTSkip("Opt-in") }
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = Profile.incognito.id
        for frames in [0, 30] {
            var bare: [(Double, Double)] = [], prod: [(Double, Double)] = []
            _ = try await once(controller: WKUserContentController(), frames: frames)   // warm
            _ = try await once(controller: Tab.contentController(profileID: profile), frames: frames)
            for _ in 0..<12 {
                bare.append(try await once(controller: WKUserContentController(), frames: frames))
                prod.append(try await once(controller: Tab.contentController(profileID: profile), frames: frames))
            }
            func med(_ a: [Double]) -> Double { a.sorted()[a.count / 2] }
            print("PAGELOAD frames=\(frames) bare wall=\(med(bare.map(\.0))) js=\(med(bare.map(\.1))) | prod wall=\(med(prod.map(\.0))) js=\(med(prod.map(\.1)))")
            // Leave-one-out attribution on the production script list.
            if frames == 30 {
                let all = Tab.contentController(profileID: profile).userScripts
                print("PAGELOAD scripts=\(all.count) bytes=\(all.reduce(0) { $0 + $1.source.utf8.count })")
                for (i, s) in all.enumerated() {
                    var samples: [Double] = []
                    for _ in 0..<7 {
                        let c = WKUserContentController()
                        for (j, t) in all.enumerated() where j != i { c.addUserScript(t) }
                        samples.append(try await once(controller: c, frames: frames).1)
                    }
                    print("PAGELOAD without[\(i)] main=\(s.isForMainFrameOnly) start=\(s.injectionTime == .atDocumentStart) bytes=\(s.source.utf8.count) js=\(med(samples)) head=\(s.source.prefix(60).replacingOccurrences(of: "\n", with: " "))")
                }
            }
        }
    }
}
