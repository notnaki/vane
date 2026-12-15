import XCTest
import Darwin
@testable import vane
@testable import VaneExtensions
@testable import VaneEasel

@MainActor final class ScreenshotsTests: XCTestCase {
    func testPicksNewScreenshotsOnlyAndListsEachOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, created: Date, screenshot: Bool) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: url)
            try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
            if screenshot {
                let flag = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
                XCTAssertEqual(flag.withUnsafeBytes { setxattr(url.path, Screenshots.attribute, $0.baseAddress, flag.count, 0, 0) }, 0)
            }
            return url
        }
        let mark = Date(timeIntervalSince1970: 1_000_000)
        _ = try file("old.png", created: mark.addingTimeInterval(-60), screenshot: true)
        _ = try file("photo.png", created: mark.addingTimeInterval(60), screenshot: false)
        let second = try file("second.png", created: mark.addingTimeInterval(120), screenshot: true)
        let first = try file("first.png", created: mark.addingTimeInterval(30), screenshot: true)

        let found = Screenshots.captures(in: folder, after: mark)
        XCTAssertEqual(found.map(\.url.lastPathComponent), [first, second].map(\.lastPathComponent))

        let downloads = Downloads(directory: folder.appendingPathComponent("store"), sandboxed: true)
        for shot in found + found { downloads.addScreenshot(shot.url, created: shot.created, grant: nil) }
        XCTAssertEqual(downloads.items.map(\.name), ["second.png", "first.png"])
        XCTAssertEqual(downloads.items.first?.status, .done)
        XCTAssertEqual(downloads.items.first?.total, 3)
        XCTAssertTrue(ExtensionDownloads.visible(downloads.items).isEmpty, "extensions see downloads, not screenshots")
    }
}
