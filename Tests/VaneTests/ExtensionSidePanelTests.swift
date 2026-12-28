import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// `chrome.sidePanel` is Vane's own: a request the host intercepts must belong to the extension that sent it.
@MainActor final class ExtensionSidePanelTests: XCTestCase {
    func testBridgeRequestsBelongToTheOwningExtensionOnly() throws {
        let base = URL(string: "webkit-extension://abc/")!
        let request = try XCTUnwrap(ExtensionSidePanelAPI.Request(
            URL(string: "webkit-extension://abc/__vane_side_panel__?op=setOptions&path=panel.html%3FtabId%3D4&enabled=false"), base: base))
        XCTAssertEqual(request.operation, .setOptions)
        XCTAssertEqual(request.options, .init(path: "panel.html?tabId=4", enabled: false))
        XCTAssertFalse(request.gesture)
        XCTAssertTrue(try XCTUnwrap(ExtensionSidePanelAPI.Request(
            URL(string: "webkit-extension://abc/__vane_side_panel__?op=open&gesture=true"), base: base)).gesture)
        XCTAssertNil(ExtensionSidePanelAPI.Request(URL(string: "webkit-extension://other/__vane_side_panel__?op=open"), base: base))
        XCTAssertNil(ExtensionSidePanelAPI.Request(URL(string: "https://abc/__vane_side_panel__?op=open"), base: base))
        XCTAssertNil(ExtensionSidePanelAPI.Request(URL(string: "webkit-extension://abc/panel.html?op=open"), base: base))
        XCTAssertNil(ExtensionSidePanelAPI.Request(URL(string: "webkit-extension://abc/__vane_side_panel__?op=erase"), base: base))

        XCTAssertEqual(ExtensionSidePanelAPI.page("panel.html?tabId=4", base: base)?.absoluteString,
                       "webkit-extension://abc/panel.html?tabId=4")
        XCTAssertEqual(ExtensionSidePanelAPI.page("/ui/panel.html", base: base)?.absoluteString,
                       "webkit-extension://abc/ui/panel.html")
        for outside in ["https://example.com/panel.html", "//example.com/panel.html", "__vane_side_panel__?op=open", ""] {
            XCTAssertNil(ExtensionSidePanelAPI.page(outside, base: base), outside)
        }
    }

    /// A page of an extension's own with nothing but `ExtensionPageUI` behind it, as an options window has.
    /// Not `own`: a website in its place.
    private func optionsPage(own: Bool = true, over delegate: (any WKUIDelegate)? = nil, openLink: @escaping (URL) -> Void = { _ in },
                             saveFile: @escaping (WKDownload, WKWebView) -> Void = { _, _ in }) async throws -> (WKWebView, ExtensionPageUI) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("options-page-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Options", "version": "1.0"]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        if own { context.baseURL = URL(string: "webkit-extension://options.test/")! }
        addTeardownBlock { @MainActor in withExtendedLifetime(context) {} }   // the page holds it weakly; its host keeps it
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.uiDelegate = delegate
        let ui = ExtensionPageUI(web: web, context: context, isEnabled: { true }, openLink: openLink, saveFile: saveFile)
        web.uiDelegate = ui
        web.navigationDelegate = ui
        web.loadHTMLString("<title>Options</title>", baseURL: URL(string: "https://options.test/"))
        while web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        return (web, ui)
    }

    func testANewWindowLinkInAnOptionsPageReachesTheBrowser() async throws {
        var opened: [URL] = []
        let (web, ui) = try await optionsPage(openLink: { opened.append($0) })
        _ = try await web.evaluateJavaScript("window.open('https://example.test/help'); 1")
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/help"])
        let (site, siteUI) = try await optionsPage(own: false, openLink: { opened.append($0) })
        _ = try await site.evaluateJavaScript("window.open('https://example.test/other'); 1")
        XCTAssertEqual(opened.count, 1, "a website in the window opens nothing")
        withExtendedLifetime((ui, siteUI)) {}
    }

    /// Stands for WebKit's own delegate of an action popup, which opens a browser window each time.
    private final class PopupWindows: NSObject, WKUIDelegate {
        var asked: [URL?] = []
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            asked.append(action.request.url)
            return nil
        }
    }

    func testAnActionPopupsPlainNewWindowIsATab() async throws {
        var opened: [URL] = []
        let windows = PopupWindows()
        let (web, ui) = try await optionsPage(over: windows, openLink: { opened.append($0) })
        _ = try await web.evaluateJavaScript("window.open('https://example.test/help'); window.open('https://example.test/sign-in', '', 'width=400,height=500'); 1")
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/help"])
        XCTAssertEqual(windows.asked.map { $0?.absoluteString }, ["https://example.test/sign-in"])
        withExtendedLifetime(ui) {}
    }

    /// A website in a frame of the popup: each page it opened was a browser window, asked for or not.
    func testAWebsiteInAnActionPopupOpensATabAndOnlyBehindAClick() async throws {
        var opened: [URL] = []
        let windows = PopupWindows()
        let (web, ui) = try await optionsPage(own: false, over: windows, openLink: { opened.append($0) })
        // Script run from here counts as a click.
        _ = try await web.evaluateJavaScript("window.open('https://example.test/help'); window.open('https://example.test/sign-in', '', 'width=400,height=500'); 1")
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/help"])
        XCTAssertEqual(windows.asked.map { $0?.absoluteString }, ["https://example.test/sign-in"])
        web.loadHTMLString("<script>window.open('https://example.test/unasked'); window.open('https://example.test/unasked', '', 'width=400,height=500')</script>",
                           baseURL: URL(string: "https://options.test/"))
        while web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(windows.asked.count, 1)
        withExtendedLifetime(ui) {}
    }

    func testAnExportedFileInAnOptionsPageIsSavedAndThePageStays() async throws {
        let saved = expectation(description: "the file reaches the downloads")
        let (web, ui) = try await optionsPage(saveFile: { download, _ in
            download.cancel { _ in }
            saved.fulfill()
        })
        _ = try await web.evaluateJavaScript("""
            const link = document.createElement('a');
            link.download = 'settings.json';
            link.href = URL.createObjectURL(new Blob(['{}'], {type: 'application/json'}));
            link.click(); 1
            """)
        await fulfillment(of: [saved], timeout: 15)
        XCTAssertEqual(web.url?.host(), "options.test")
        withExtendedLifetime(ui) {}
    }
}
