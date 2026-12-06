import AppKit
import SwiftUI
import XCTest
@testable import vane

final class Feel05ThumbnailTests: XCTestCase {
    func testMissingAndReplacedFilesInvalidateDecodedAndFailedResults() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("picture.png")
        let loader = Feel05ThumbnailLoader()
        let missing = await loader.load(file, knownSignature: nil)
        XCTAssertNil(missing.image)
        func write(width: Int) throws {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 10,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file, options: .atomic)
        }
        try write(width: 20)
        let first = await loader.load(file, knownSignature: missing.signature)
        XCTAssertNotNil(first.image)
        XCTAssertFalse(first.unchanged)
        let cached = await loader.load(file, knownSignature: first.signature)
        XCTAssertTrue(cached.unchanged)
        try write(width: 40)
        let replaced = await loader.load(file, knownSignature: first.signature)
        XCTAssertFalse(replaced.unchanged)
        XCTAssertNotEqual(replaced.signature, first.signature)
        XCTAssertEqual(replaced.image?.size.width, 40)
        try FileManager.default.removeItem(at: file)
        let removed = await loader.load(file, knownSignature: replaced.signature)
        XCTAssertNil(removed.image)
        XCTAssertFalse(removed.unchanged)
    }

    func testMoreDecodesThanTheLimitAllFinish() async throws {
        // Ten at once against a limit of three: a waiter that is never woken hangs this test.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 400,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let files = try (0..<10).map { index in
            let file = dir.appendingPathComponent("wall-\(index).png")
            try png.write(to: file)
            return file
        }
        let loader = Feel05ThumbnailLoader()
        let decoded = await withTaskGroup(of: Bool.self) { group in
            for file in files { group.addTask { await loader.load(file, knownSignature: nil).image != nil } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        XCTAssertEqual(decoded, 10)
    }

    func testCancelledQueuedDecodeSkipsImageIO() async throws {
        let loader = Feel05ThumbnailLoader()
        let gate = Feel05DecodeGate()
        let blocking = Task.detached { await loader.hold(gate) }
        let entered = await Task.detached { gate.waitForEntry() }.value
        XCTAssertEqual(entered, .success)
        defer { gate.release.signal() }
        let queued = Task { await loader.load(URL(fileURLWithPath: "/nonexistent/feel05.png"), knownSignature: nil) }
        queued.cancel()
        gate.release.signal()
        await blocking.value
        let result = await queued.value
        XCTAssertTrue(result.unchanged, "Cancellation must skip metadata and ImageIO, not cache a missing-file result")
    }

}


private final class Feel05DecodeGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func waitForEntry() -> DispatchTimeoutResult { entered.wait(timeout: .now() + 5) }
}

private extension Feel05ThumbnailLoader {
    func hold(_ gate: Feel05DecodeGate) {
        gate.entered.signal()
        _ = gate.release.wait(timeout: .now() + 10)
    }
}
