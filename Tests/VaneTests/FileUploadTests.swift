import AppKit
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import vane

@MainActor final class FileUploadTests: XCTestCase {
    private var tab: Tab!
    private var window: NSWindow!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        tab = Tab(isPrivate: true)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.makeKeyAndOrderFront(nil)
    }

    override func tearDown() async throws {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        tab.tearDown()
        window.close()
        tab = nil; window = nil
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the upload fixture", file: file, line: line)
        if !condition() { throw NSError(domain: "UploadFixtureTimeout", code: 1) }
    }

    private func loadInput(_ attributes: String = "") async throws {
        tab.web.loadHTMLString("<title>Upload fixture</title><input id='file' type='file' \(attributes)>",
                              baseURL: URL(string: "https://upload.example"))
        try await wait { self.tab.web.title == "Upload fixture" && !self.tab.web.isLoading }
    }

    private func openPicker() async throws -> NSOpenPanel {
        _ = try await tab.web.evaluateJavaScript("document.getElementById('file').click()")
        try await wait { self.window.attachedSheet != nil }
        return try XCTUnwrap(window.attachedSheet as? NSOpenPanel)
    }

    func testThePanelOffersTheFilesThePageAccepts() {
        func offers(_ file: String, _ mimeTypes: [String], _ extensions: [String] = [], known: [String] = []) -> Bool {
            let types = FileUploads.types(accepting: mimeTypes, extensions: extensions, known: known)
            guard let type = UTType(filenameExtension: file) else { return false }
            return types.isEmpty || types.contains { type.conforms(to: $0) }
        }
        XCTAssertTrue(offers("heic", ["image/*"]))
        XCTAssertFalse(offers("pdf", ["image/*"]))
        XCTAssertTrue(offers("jfif", ["image/jpeg"]), "a kind macOS doesn't know")
        XCTAssertTrue(offers("mkv", ["video/*"]))
        XCTAssertFalse(offers("mkv", ["image/*"]))
        XCTAssertTrue(offers("heic", ["image/jpeg"], known: ["jpg", "heic"]))
        XCTAssertTrue(offers("csv", [], [".csv"]))
        XCTAssertTrue(offers("fig", [], [".fig"]), "a kind only its extension tells")
        XCTAssertFalse(offers("png", [], [".csv"]))
        XCTAssertTrue(offers("png", []))
        XCTAssertTrue(offers("png", ["*/*"], [".csv"]))
        XCTAssertTrue(offers("png", [], [".*"]))
        XCTAssertTrue(offers("srt", ["text/plain"]), "macOS doesn't know most text for text")
        XCTAssertTrue(offers("fig", ["application/x-figma-file"], [".pdf"]), "macOS can't tell which files these are")
    }

    func testNavigationDismissesOldDocumentPicker() async throws {
        try await loadInput()
        _ = try await openPicker()
        tab.web.loadHTMLString("<title>Next document</title><input id='file' type='file'>", baseURL: nil)
        try await wait { self.window.attachedSheet == nil && self.tab.web.title == "Next document" }
        let panel = try await openPicker()
        panel.cancel(nil)
    }
}
