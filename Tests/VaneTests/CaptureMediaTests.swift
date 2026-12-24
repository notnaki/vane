import XCTest
@testable import vane
@testable import VaneDownloads
@testable import VaneEasel
@testable import VaneExtensions

@MainActor final class CaptureMediaTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vane-capture-media-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    /// The browser's key monitor runs before AppKit could offer the overlay its own keys.
    func testAFinishedCaptureKeepsItsOwnCommandKeys() throws {
        TestEnvironment.prepare()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: false)     // never shown; a deferred one has no number
        window.isReleasedWhenClosed = false
        let overlay = CaptureResultOverlay(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(overlay)
        let toggle = Keybindings.actions[.toggleSidebar]
        defer { Keybindings.actions[.toggleSidebar] = toggle; overlay.removeFromSuperview() }
        var saved = 0, toggled = 0
        overlay.saveCapture = { saved += 1 }
        Keybindings.actions[.toggleSidebar] = { toggled += 1 }
        let press = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "s",
            charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        XCTAssertTrue(window.makeFirstResponder(overlay))
        XCTAssertTrue(Keybindings.handle(press))
        XCTAssertEqual([saved, toggled], [1, 0])
        window.makeFirstResponder(nil)
        XCTAssertTrue(Keybindings.handle(press))
        XCTAssertEqual([saved, toggled], [1, 1], "anywhere else it is still Toggle Sidebar")
    }

    func testSavedCaptureAppearsInExistingMediaAndSurvivesRelaunch() async throws {
        let root = try directory(), profile = UUID()
        let downloads = Downloads(profileID: profile, directory: root, sandboxed: true)
        let library = DownloadLibrary(managers: [downloads])
        let item = try await downloads.saveCapture(png, title: "Example / page", source: URL(string: "https://capture.test"))
        XCTAssertTrue(library.items.contains { $0 === item })
        let presentation = Feel05DownloadPresentation(library)
        XCTAssertTrue(presentation.media(query: "Example").contains { $0 === item })
        XCTAssertEqual(item.status, .done)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(item.url)), png)
        let restored = Downloads(profileID: profile, directory: root, sandboxed: true)
        XCTAssertEqual(restored.items.first?.id, item.id)
        XCTAssertEqual(restored.items.first?.status, .done)
        XCTAssertEqual(restored.items.first?.source?.host, "capture.test")
        let others = DownloadLibrary(managers: [Downloads(profileID: UUID(), directory: root, sandboxed: true)])
        XCTAssertTrue(others.items.isEmpty)
    }
    func testACapturesFileGoesWithItsRow() async throws {
        let root = try directory(), downloads = Downloads(profileID: UUID(), directory: root, sandboxed: true)
        var trashed: [URL] = []
        let trash = Downloads.trash
        Downloads.trash = { trashed.append($0) }
        defer { Downloads.trash = trash }
        let first = try await downloads.saveCapture(png, title: "One", source: nil)
        let second = try await downloads.saveCapture(png, title: "Two", source: nil)
        ExtensionBrowsingDataAPI.forgetDownloads(in: downloads, since: .distantPast)
        XCTAssertEqual(downloads.items.count, 2, "not an extension's to clear")
        downloads.forget(first)
        XCTAssertEqual(trashed, [try XCTUnwrap(first.url)])
        downloads.clearHistory()
        XCTAssertEqual(trashed.count, 1, "Clear Downloads leaves saved captures alone")
        XCTAssertTrue(downloads.items.contains { $0 === second })
    }
    func testPrivateCapturesNeverEnterMediaOrPersistFiles() async throws {
        let root = try directory()
        let downloads = Downloads(profileID: Profile.incognito.id, directory: root, sandboxed: true)
        do { _ = try await downloads.saveCapture(png, title: "Private", source: nil); XCTFail("Private captures must stay temporary") }
        catch { }
        XCTAssertTrue(downloads.items.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
    func testFailedIndexWriteDoesNotPublishCaptureOrLeavePixelsBehind() async throws {
        let root = try directory(), profile = UUID()
        let downloads = Downloads(profileID: profile, directory: root, sandboxed: true)
        try FileManager.default.createDirectory(at: Downloads.listURL(for: profile, in: root), withIntermediateDirectories: true)
        do { _ = try await downloads.saveCapture(png, title: "Should fail", source: nil); XCTFail("An unwritable index must fail the save") }
        catch { }
        XCTAssertTrue(downloads.items.isEmpty)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
        XCTAssertFalse(files.contains { $0.pathExtension == "png" })
    }
}
