import XCTest
import AppKit
import WebKit
import SwiftUI
@testable import vane
@testable import VaneEasel

@MainActor final class EaselTests: XCTestCase {
    func testCaptureImportPreservesNativePixelsRatherThanCanvasThumbnail() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3600, pixelsHigh: 1800,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = NSSize(width: 1800, height: 900)
        let image = NSImage(size: bitmap.size); image.addRepresentation(bitmap)
        let item = try EaselWindow.imageItem(image, source: "https://capture.test/article")
        let saved = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(item.image)))
        XCTAssertEqual(saved.pixelsWide, 3600); XCTAssertEqual(saved.pixelsHigh, 1800)
        XCTAssertEqual(item.width, 520); XCTAssertEqual(item.source, "https://capture.test/article")
    }
    func testAnnotationUsesExistingObjectsAndPreservesCaptureAcrossUndoAndReload() throws {
        let repository = repository(); let session = EaselSession(repository); session.create()
        let image = try imageItem(); XCTAssertTrue(session.add(image)); session.toggleLive(image.id)
        XCTAssertTrue(session.prepareAnnotation(image.id)); XCTAssertFalse(session.liveItems.contains(image.id))
        XCTAssertTrue(session.add(EaselItem(kind: .arrow, points: [EaselPoint(x: 5, y: 5), EaselPoint(x: 80, y: 60)], color: "red", x: image.x, y: image.y)))
        let id = try XCTUnwrap(session.selected)
        XCTAssertEqual(session.board?.items.first?.image, image.image)
        session.undo(); XCTAssertEqual(session.board?.items.count, 1)
        session.redo(); XCTAssertEqual(session.board?.items.count, 2)
        let reopened = EaselStore(profileID: repository.profileID, directory: repository.directory)
        XCTAssertEqual(reopened.board(id)?.items.first?.source, image.source)
        XCTAssertEqual(reopened.board(id)?.items.first?.image, image.image)
        XCTAssertEqual(reopened.board(id)?.items.last?.kind, .arrow)
        let other = EaselStore(profileID: UUID(), directory: repository.directory)
        XCTAssertNil(other.board(id)); XCTAssertFalse(EaselSession(other).prepareAnnotation(image.id))
        XCTAssertFalse(session.prepareAnnotation(UUID()))
    }
    func testAPhotoTooLargeForPNGIsKept() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1500,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 7200, bitsPerPixel: 24))
        arc4random_buf(try XCTUnwrap(bitmap.bitmapData), 7200 * 1500)
        let image = NSImage(size: bitmap.size); image.addRepresentation(bitmap)
        let bytes = try XCTUnwrap(EaselWindow.imageItem(image).image)
        XCTAssertLessThanOrEqual(bytes.count, EaselStore.imageLimit)
        XCTAssertEqual(NSBitmapImageRep(data: bytes)?.pixelsWide, 2400)
    }
    func testAWholeLongPageIsKeptSmallerRatherThanRefused() throws {
        // 1400 points wide and 22,000 long: what Capture Full Page makes at its own limit.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2000, pixelsHigh: 31_000,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 6000, bitsPerPixel: 24))
        bitmap.size = NSSize(width: 1400, height: 21_700)
        let image = NSImage(size: bitmap.size); image.addRepresentation(bitmap)
        let session = EaselSession(repository()); session.create()
        XCTAssertTrue(session.add(try EaselWindow.imageItem(image)))
        let kept = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(session.board?.items.first?.image)))
        XCTAssertLessThanOrEqual(kept.pixelsHigh, 16_000)
        XCTAssertGreaterThan(kept.pixelsHigh, 15_900)
        XCTAssertEqual(Double(kept.pixelsWide) / Double(kept.pixelsHigh), 2000.0 / 31_000.0, accuracy: 0.001)
    }
    func testPastingAFileTakesThePictureNotItsIcon() throws {
        let repository = repository(); let session = EaselSession(repository); session.create()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try XCTUnwrap(imageItem().image).write(to: file)
        let icon = try XCTUnwrap(RasterImage.make(size: NSSize(width: 8, height: 8)) { bounds in
            NSColor.blue.setFill()
            bounds.fill()
        })
        let copied = NSPasteboardItem()
        copied.setString(file.absoluteString, forType: .fileURL)
        copied.setData(try XCTUnwrap(icon.tiffRepresentation), forType: .tiff)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally(); try? FileManager.default.removeItem(at: file) }
        clipboard.clearContents()
        XCTAssertTrue(clipboard.writeObjects([copied]))
        session.paste(from: clipboard)
        let pasted = try XCTUnwrap(session.board?.items.first)
        XCTAssertEqual(pasted.text, file.lastPathComponent)
        XCTAssertEqual(NSBitmapImageRep(data: try XCTUnwrap(pasted.image))?.pixelsWide,
                       NSBitmapImageRep(data: try XCTUnwrap(imageItem().image))?.pixelsWide)
        // A file that is no picture is its name, not its icon.
        let report = NSPasteboardItem()
        report.setString("file:///tmp/report.docx", forType: .fileURL)
        report.setString("report.docx", forType: .string)
        report.setData(try XCTUnwrap(icon.tiffRepresentation), forType: .tiff)
        clipboard.clearContents()
        XCTAssertTrue(clipboard.writeObjects([report]))
        session.paste(from: clipboard)
        XCTAssertEqual(session.board?.items.last?.kind, .note)
        XCTAssertEqual(session.board?.items.last?.text, "report.docx")
    }
    func testUndoWhileTypingIsTheTextsBeforeItIsTheBoards() throws {
        TestEnvironment.prepare()
        let repository = repository(); let session = EaselSession(repository); session.create()
        XCTAssertTrue(session.add(EaselItem(kind: .rectangle)))
        let browser = TabStore(isPrivate: true, session: [])
        defer { TabStore.all.removeAll { $0 === browser }; SharedTabs.release(browser.tabs) }
        let host = EaselHostingView(rootView: EaselWorkspace(session: session, browser: browser))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40)); text.allowsUndo = true
        host.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        text.insertText("typed", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))  // AppKit closes the undo group between events
        host.undo(nil)
        XCTAssertEqual(text.string, "")
        XCTAssertEqual(session.board?.items.count, 1, "⌘Z in a text box must not take back a board edit")
        host.undo(nil)
        XCTAssertEqual(session.board?.items.count, 0)
        XCTAssertFalse(window.firstResponder is NSTextView)
    }
    func testAnEditMadeAfterAClosedTabIsWhatUndoTakesBack() {
        let repository = repository(); let session = EaselSession(repository); session.create()
        let before = Date.now.addingTimeInterval(-1)
        XCTAssertFalse(session.canUndo(since: before), "A new board has nothing to undo")
        XCTAssertTrue(session.add(EaselItem(kind: .rectangle)))
        XCTAssertTrue(session.canUndo(since: before))
        XCTAssertFalse(session.canUndo(since: Date.now.addingTimeInterval(1)))
    }
    func testZeroOpacityHidesTheEntireNoteInPNGExport() throws {
        var note = EaselItem(kind: .note, text: "Hidden", x: 100, y: 100)
        note.style = EaselObjectStyle(opacity: 0)
        let hidden = try XCTUnwrap(NSBitmapImageRep(data: EaselWindow.png(for: EaselBoard(items: [note]), profileID: UUID())))
        let empty = try XCTUnwrap(NSBitmapImageRep(data: EaselWindow.png(for: EaselBoard(), profileID: UUID())))
        let pixel = try XCTUnwrap(hidden.colorAt(x: 200, y: 200)?.usingColorSpace(.deviceRGB))
        let paper = try XCTUnwrap(empty.colorAt(x: 200, y: 200)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(pixel.redComponent, paper.redComponent, accuracy: 0.01)
        XCTAssertEqual(pixel.greenComponent, paper.greenComponent, accuracy: 0.01)
        XCTAssertEqual(pixel.blueComponent, paper.blueComponent, accuracy: 0.01)
    }
    private func repository() -> EaselStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return EaselStore(profileID: UUID(), directory: root)
    }
    private func imageItem() throws -> EaselItem {
        let image = try XCTUnwrap(RasterImage.make(size: NSSize(width: 32, height: 32)) { bounds in
            NSColor.red.setFill()
            bounds.fill()
        })
        return try EaselWindow.imageItem(image, source: "https://example.com")
    }
    func testFailedSaveReturnsFailureAndPreservesCommittedContent() throws {
        let repository = repository()
        let session = EaselSession(repository)
        session.create()
        XCTAssertTrue(session.add(EaselItem(kind: .note, text: "Saved")))
        try FileManager.default.removeItem(at: repository.directory)
        try Data().write(to: repository.directory)
        XCTAssertFalse(session.edit { $0.items[0].text = "Keep this draft" })
        XCTAssertEqual(session.board?.items.first?.text, "Saved")
        XCTAssertNotNil(session.message)
    }
    func testLiveNavigationHonorsHTTPSPolicyAndPreventsDowngradeLoops() {
        let suite = "vane.easel.https-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let previous = HTTPSOnly.defaults; HTTPSOnly.defaults = defaults
        defer { HTTPSOnly.defaults = previous; UserDefaults.dropScratchSuite(suite) }
        let delegate = EaselLiveView.Delegate(profileID: UUID())
        let plain = URL(string: "http://example.com/a")!
        XCTAssertEqual(delegate.policy(url: plain, mainFrame: true), .upgrade(URL(string: "https://example.com/a")!))
        XCTAssertEqual(delegate.policy(url: plain, mainFrame: true), .cancel)
        delegate.finished(url: URL(string: "https://example.com/a")!)
        XCTAssertEqual(delegate.policy(url: URL(string: "http://example.com/next")!, mainFrame: true),
                       .upgrade(URL(string: "https://example.com/next")!))
        XCTAssertEqual(delegate.policy(url: URL(string: "http://localhost:8080")!, mainFrame: true), .allow)
        XCTAssertEqual(delegate.policy(url: URL(string: "javascript:alert(1)")!, mainFrame: true), .cancel)
        HTTPSOnly.allow(host: "allowed.example", profileID: delegate.profileID)
        XCTAssertEqual(delegate.policy(url: URL(string: "http://allowed.example")!, mainFrame: true), .allow)
    }
    func testLiveViewKeepsToTheSiteItSettledOn() {
        let page = URL(string: "https://www.example.com/board")!
        XCTAssertFalse(EaselLiveView.Delegate.leaves(URL(string: "https://login.other.test")!, committed: nil),
                       "redirects before the first page are the source's own")
        XCTAssertFalse(EaselLiveView.Delegate.leaves(URL(string: "https://docs.example.com/next")!, committed: page))
        XCTAssertTrue(EaselLiveView.Delegate.leaves(URL(string: "https://bank.test/")!, committed: page))
    }
    func testPNGExportIncludesItemsAtTheFarCanvasEdge() throws {
        let board = EaselBoard(items: [EaselItem(kind: .note, text: "Edge", x: 5400, y: 3400)])
        let png = try EaselWindow.png(for: board, profileID: UUID())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(bitmap.pixelsWide, 4096)
        let scale = 4096.0 / 5720.0
        let pixel = try XCTUnwrap(bitmap.colorAt(x: Int(5500 * scale), y: Int(3520 * scale))?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(pixel.redComponent, 0.95)
        XCTAssertGreaterThan(pixel.greenComponent, 0.85, "Export must render the note, without a native-view placeholder")
        XCTAssertLessThan(pixel.blueComponent, 0.8, "The far-edge note must be rendered, not clipped to empty paper")
    }

    func testCanvasObjectsSurviveSaveExportAndImport() throws {
        let repository = repository()
        for kind in ["text", "ellipse", "rectangle", "diamond", "arrow", "line"] {
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(EaselItem(kind: .note))) as? [String: Any])
            payload["kind"] = kind
            payload["color"] = "cyan"
            payload["fontSize"] = 36
            payload["strokeWidth"] = 4
            payload["fillColor"] = "blue"
            payload["style"] = ["fontFamily": "handwritten", "textAlignment": "right", "stroke": "dashed", "fill": "crosshatch", "edges": "round", "roughness": 2, "opacity": 0.5]
            let item = try JSONDecoder().decode(EaselItem.self, from: JSONSerialization.data(withJSONObject: payload))
            var board = try repository.create(title: kind)
            board.items = [item]
            try repository.save(board)
            let copied = try repository.importBoard(JSONEncoder().encode(board))
            let reopened = EaselStore(profileID: repository.profileID, directory: repository.directory)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.kind.rawValue, kind)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.color, "cyan")
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.fontSize, 36)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.strokeWidth, 4)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.fillColor, "blue")
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.style?.fontFamily, .handwritten)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.style?.edges, .round)
            XCTAssertEqual(reopened.board(copied.id)?.items.first?.style?.opacity, 0.5)
        }
    }

    func testInvalidTextSizeCannotReplaceSavedBoard() throws {
        let repository = repository()
        let board = try repository.create()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(EaselItem(kind: .note))) as? [String: Any])
        payload["fontSize"] = 1000
        var changed = board
        changed.items = [try JSONDecoder().decode(EaselItem.self, from: JSONSerialization.data(withJSONObject: payload))]
        XCTAssertThrowsError(try repository.save(changed))
        XCTAssertEqual(repository.board(board.id), board)
    }

    func testFailedDeletionKeepsTheBoardAndUndoHistory() throws {
        let repository = repository()
        var board = try repository.create()
        board.title = "Keep me"
        try repository.save(board)
        try FileManager.default.removeItem(at: repository.directory)
        try Data().write(to: repository.directory)
        XCTAssertThrowsError(try repository.delete(board.id))
        XCTAssertEqual(repository.board(board.id)?.title, "Keep me")
        XCTAssertTrue(repository.canUndo(board.id))
    }

    func testInvalidShapeStyleCannotReplaceSavedBoard() throws {
        let repository = repository()
        let board = try repository.create()
        for item in [EaselItem(kind: .rectangle, strokeWidth: .nan), EaselItem(kind: .rectangle, strokeWidth: 100), EaselItem(kind: .rectangle, fillColor: "invalid")] {
            var changed = board; changed.items = [item]
            XCTAssertThrowsError(try repository.save(changed))
            XCTAssertEqual(repository.board(board.id), board)
        }
    }

    func testFractionalResizeKeepsBoundaryPointsValid() throws {
        let width = 2292.1306576537336
        let item = EaselItem(kind: .line, points: [EaselPoint(x: width, y: 100)], x: 0, y: 0, width: width, height: 100)
        let resized = EaselItemLayout.resized(item, corner: .bottomTrailing,
            translation: CGSize(width: 3999.548176939395 - width, height: 0), zoom: 1)
        try EaselStore.validate(EaselBoard(items: [resized]))
        XCTAssertLessThanOrEqual(try XCTUnwrap(resized.points.first?.x), resized.width)
    }

    func testInvalidOpacityAndRoughnessDoNotReplaceTheSavedBoard() throws {
        let repository = repository()
        let board = try repository.create()
        // Validate model styles before they reach JSON serialization or publication.
        for style in [EaselObjectStyle(roughness: .nan), EaselObjectStyle(roughness: 3), EaselObjectStyle(opacity: 1.1), EaselObjectStyle(opacity: -1)] {
            var changed = board; changed.items = [EaselItem(kind: .rectangle, style: style)]
            XCTAssertThrowsError(try repository.save(changed))
            XCTAssertEqual(repository.board(board.id), board)
        }
    }

    func testCustomColorsValidateAndSurviveImport() throws {
        let repository = repository()
        let board = EaselBoard(items: [EaselItem(kind: .rectangle, color: "#123ABC", fillColor: "#abcdef")])
        let imported = try repository.importBoard(JSONEncoder().encode(board))
        XCTAssertEqual(imported.items.first?.color, "#123ABC")
        XCTAssertEqual(imported.items.first?.fillColor, "#abcdef")
        for value in ["#123", "#12345Z", "unknown"] { XCTAssertFalse(EaselItem.validColor(value)) }
    }
}
