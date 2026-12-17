import AppKit
import WebKit
import SwiftUI
import XCTest
@testable import vane
@testable import VaneReader
@testable import VaneEasel

@MainActor final class Feel07CreativeTests: XCTestCase {
    func testIdleResizePreservesExactStrokeCoordinates() {
        let item = EaselItem(kind: .drawing, points: [.init(x: 0.35, y: 0.7)], width: 280, height: 200)
        XCTAssertEqual(EaselItemLayout.resized(item, corner: .bottomTrailing, translation: .zero, zoom: 0.75), item)
    }

    func testImageReuseAndCropReplacement() throws {
        let original = try png(.red), cropped = try png(.blue)
        let decoded = Feel07EaselImage(data: original)
        let first = try XCTUnwrap(decoded.image)
        decoded.update(original)
        XCTAssertTrue(decoded.image === first)
        decoded.update(cropped)
        XCTAssertFalse(decoded.image === first)
        XCTAssertEqual(decoded.data, cropped)
        decoded.update(nil)
        XCTAssertNil(decoded.image)
    }

    func testPreparationRejectsChangedRevisionAndOtherRepository() async throws {
        TestEnvironment.prepare()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReadingQueueStore(profileID: UUID(), directory: root)
        var article = makeReadingArticle(); article.profileID = store.profileID
        try await store.publish(.init(article: article, images: [:]))
        let preparation = Feel07ArticlePreparation()
        await preparation.prepare(article.id, repository: store)
        XCTAssertEqual(preparation.take(article.id, repository: store)?.article, article)
        XCTAssertNil(preparation.take(article.id, repository: store), "Preparation is consumed once")
        await preparation.prepare(article.id, repository: store)
        try await store.setRead(true, id: article.id)
        XCTAssertNil(preparation.take(article.id, repository: store))
        await preparation.prepare(article.id, repository: store)
        let other = try ReadingQueueStore(profileID: store.profileID, directory: root.appendingPathComponent("other"))
        XCTAssertNil(preparation.take(article.id, repository: other))
        await preparation.prepare(article.id, repository: store)
        preparation.clear()
        XCTAssertNil(preparation.take(article.id, repository: store))
    }

    func testOpenDuringPreparationReusesTheInFlightRead() async throws {
        TestEnvironment.prepare()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReadingQueueStore(profileID: UUID(), directory: root)
        var article = makeReadingArticle(); article.profileID = store.profileID
        try await store.publish(.init(article: article, images: [:]))
        var resume: CheckedContinuation<Void, Never>?
        var reads = 0
        let preparation = Feel07ArticlePreparation { id, repository in
            reads += 1
            await withCheckedContinuation { resume = $0 }
            return try await repository.candidate(id)
        }
        let preparing = Task { await preparation.prepare(article.id, repository: store) }
        try await compatibilityWait { resume != nil }
        var openingStarted = false
        let opening = Task {
            openingStarted = true
            return await preparation.takeOrWait(article.id, repository: store)
        }
        try await compatibilityWait { openingStarted }
        preparing.cancel() // Leaving the queue must not cancel the explicit open's read.
        preparation.clear()
        resume?.resume(); resume = nil
        await preparing.value
        let opened = await opening.value
        XCTAssertEqual(opened?.article, article, "Opening must reuse the pending local read")
        XCTAssertEqual(reads, 1)
        XCTAssertNil(preparation.take(article.id, repository: store))
    }

    func testClearingPreparationCancelsItsUnconsumedRead() async throws {
        TestEnvironment.prepare()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReadingQueueStore(profileID: UUID(), directory: root)
        var article = makeReadingArticle(); article.profileID = store.profileID
        try await store.publish(.init(article: article, images: [:]))
        var resume: CheckedContinuation<Void, Never>?
        var cancelled = false
        let preparation = Feel07ArticlePreparation { id, repository in
            await withCheckedContinuation { resume = $0 }
            cancelled = Task.isCancelled
            return try await repository.candidate(id)
        }
        let preparing = Task { await preparation.prepare(article.id, repository: store) }
        try await compatibilityWait { resume != nil }
        preparation.clear()
        resume?.resume(); resume = nil
        await preparing.value
        XCTAssertTrue(cancelled, "Leaving an unopened queue cancels its speculative work")
        XCTAssertNil(preparation.take(article.id, repository: store))
    }

    func testPendingOpenRejectsARevisionChangedWhileWaiting() async throws {
        TestEnvironment.prepare()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReadingQueueStore(profileID: UUID(), directory: root)
        var article = makeReadingArticle(); article.profileID = store.profileID
        try await store.publish(.init(article: article, images: [:]))
        var resume: CheckedContinuation<Void, Never>?
        let preparation = Feel07ArticlePreparation { id, repository in
            await withCheckedContinuation { resume = $0 }
            return try await repository.candidate(id)
        }
        let preparing = Task { await preparation.prepare(article.id, repository: store) }
        try await compatibilityWait { resume != nil }
        var openingStarted = false
        let opening = Task {
            openingStarted = true
            return await preparation.takeOrWait(article.id, repository: store)
        }
        try await compatibilityWait { openingStarted }
        try await store.setRead(true, id: article.id)
        resume?.resume(); resume = nil
        await preparing.value
        let stale = await opening.value
        XCTAssertNil(stale, "A changed owner revision needs the ordinary fresh load")
    }

    func testSavedImagesReserveTheirValidatedGeometry() throws {
        TestEnvironment.prepare()
        var article = makeReadingArticle()
        let raster = try XCTUnwrap(ReadingQueueImages.raster(png(.red)))
        article.resources = [raster.resource]
        article.nodes.append(.init(e: "img", a: ["src": "images/" + raster.resource.name]))
        let html = SavedReaderDocument.html(article: article)
        XCTAssertTrue(html.contains("width=\"12\" height=\"8\""))
        XCTAssertEqual(article.nodes.last?.a?.count, 1, "Presentation must not mutate the saved payload")
    }

    func testResizePreviewAndCommitAgreeAtEveryZoomAndCorner() {
        let item = EaselItem(kind: .drawing, points: [.init(x: 20, y: 30)], x: 120, y: 140, width: 280, height: 200)
        for zoom in [0.25, 0.75, 1, 2] {
            for corner in EaselItemLayout.Corner.allCases {
                for delta in [CGSize(width: 71, height: -39), CGSize(width: -9000, height: 9000)] {
                    let preview = EaselItemLayout.resizeFrame(item, corner: corner, translation: delta, zoom: zoom)
                    let committed = EaselItemLayout.resized(item, corner: corner, translation: delta, zoom: zoom)
                    XCTAssertEqual(preview, CGRect(x: committed.x, y: committed.y, width: committed.width, height: committed.height))
                }
            }
        }
    }

    func testCachedImageStillRendersInPNGExport() throws {
        TestEnvironment.prepare()
        let image = try png(.red)
        let item = EaselItem(kind: .image, image: image, x: 100, y: 100, width: 240, height: 204)
        let data = try EaselWindow.png(for: .init(items: [item]), profileID: UUID())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        let pixel = try XCTUnwrap(bitmap.colorAt(x: 200, y: 180)?.usingColorSpace(.deviceRGB))
        let source = try XCTUnwrap(NSBitmapImageRep(data: image)?.colorAt(x: 6, y: 4)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(pixel.redComponent, source.redComponent, accuracy: 0.02)
        XCTAssertEqual(pixel.greenComponent, source.greenComponent, accuracy: 0.02)
        XCTAssertEqual(pixel.blueComponent, source.blueComponent, accuracy: 0.02)
    }

    private func png(_ color: NSColor) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        color.setFill(); NSBezierPath(rect: .init(x: 0, y: 0, width: 12, height: 8)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
