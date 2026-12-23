import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneDownloads
@testable import VaneExtensions

/// What an extension may name and how Vane's rows read to it: no WebKit, no window.
@MainActor final class ExtensionDownloadsAPITests: XCTestCase {
    func testFilenamesStayInsideTheDownloadFolder() {
        XCTAssertEqual(ExtensionDownloadsAPI.relativePath("report.pdf"), ["report.pdf"])
        XCTAssertEqual(ExtensionDownloadsAPI.relativePath("Reports/2026/q3.csv"), ["Reports", "2026", "q3.csv"])
        for refused in ["", ".hidden", ".git/hooks/post-checkout", "Library/.config/x", "/etc/hosts", "../escape.txt", "a/../../escape.txt", "./a.txt", "a/./b.txt", "a//b.txt", "a/",
                        "~/escape.txt", "back\\slash.txt", "colon:name.txt", "star*.txt", "line\nbreak.txt", "nul\0.txt",
                        "trailing.", "trailing ", " leading", "invoice\u{202E}fdp.exe", String(repeating: "a", count: 256)] {
            XCTAssertNil(ExtensionDownloadsAPI.relativePath(refused), refused.debugDescription)
        }
    }

    func testClearingDownloadsLeavesRowsTheExtensionCannotSee() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = Downloads(profileID: UUID(), directory: directory, sandboxed: true)
        downloads.add(Downloads.Record(name: "file.zip", state: "done"))
        downloads.add(Downloads.Record(name: "shot.png", state: "done", screenshot: true))
        ExtensionBrowsingDataAPI.forgetDownloads(in: downloads, since: .distantPast)
        XCTAssertEqual(downloads.items.map(\.name), ["shot.png"])
    }

    func testRowsReadAsChromesStates() {
        XCTAssertTrue(ExtensionDownloadsAPI.state(.running, reason: "") == ("in_progress", false, nil))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.paused, reason: "Paused") == ("in_progress", true, nil))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.paused, reason: "Pausing…") == ("in_progress", true, nil))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.paused, reason: "Interrupted — The network connection was lost.. Resume available.")
                      == ("interrupted", false, "NETWORK_FAILED"))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.done, reason: "") == ("complete", false, nil))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.missing, reason: Downloads.missingText) == ("complete", false, nil))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.failed, reason: Downloads.cancelledText) == ("interrupted", false, "USER_CANCELED"))
        XCTAssertTrue(ExtensionDownloadsAPI.state(.failed, reason: "The network connection was lost.") == ("interrupted", false, "NETWORK_FAILED"))
    }

    func testUnsafeHeadersAreRefused() {
        for name in ["Cookie", "host", "Origin", "Referer", "Proxy-Authorization", "Sec-Fetch-Site", "Content-Length"] {
            XCTAssertTrue(ExtensionDownloadsAPI.unsafeHeader(name), name)
        }
        for name in ["Authorization", "X-Requested-With", "Accept"] { XCTAssertFalse(ExtensionDownloadsAPI.unsafeHeader(name), name) }
    }

    func testDeclaredOnlyAsARequiredPermission() {
        XCTAssertTrue(ExtensionDownloadsAPI.declared(["permissions": ["downloads"]]))
        XCTAssertFalse(ExtensionDownloadsAPI.declared(["optional_permissions": ["downloads"]]))
        XCTAssertFalse(ExtensionDownloadsAPI.declared(["permissions": ["downloads"]], ExtensionDownloadsAPI.openPermission))
    }

    func testDestinationRefusesClosedFoldersUnderAHomeDownloadFolder() throws {
        let fm = FileManager.default
        let made = fm.temporaryDirectory.appendingPathComponent("extension-home-\(UUID())")
        try fm.createDirectory(at: made.appendingPathComponent("Library"), withIntermediateDirectories: true)
        // Real, as the rules' home is: /private/var/folders, not /var/folders.
        let home = URL(fileURLWithPath: try XCTUnwrap(FileAccessDisk.real(made.path)))
        defer { try? fm.removeItem(at: home) }
        let rules = FileAccessDisk.rules(home: home.path)
        XCTAssertNil(Downloads.extensionDestination(["Library", "LaunchAgents", "x.plist"], in: home, overwrite: false, rules: rules))
        XCTAssertNil(Downloads.extensionDestination(["LIBRARY", "x.plist"], in: home, overwrite: false, rules: rules))
        XCTAssertNotNil(Downloads.extensionDestination(["Reports", "q3.csv"], in: home, overwrite: false, rules: rules))
        // A link inside the folder that leads into a closed one.
        try fm.createDirectory(at: home.appendingPathComponent("Library/LaunchAgents"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appendingPathComponent("Agents"), withDestinationURL: home.appendingPathComponent("Library/LaunchAgents"))
        XCTAssertNil(Downloads.extensionDestination(["Agents", "x.plist"], in: home, overwrite: false, rules: rules))
        XCTAssertNil(Downloads.extensionDestination(["Agents", "sub", "x.plist"], in: home, overwrite: false, rules: rules))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Library/LaunchAgents/sub").path))
        try fm.removeItem(at: home.appendingPathComponent("Agents"))
        try fm.removeItem(at: home.appendingPathComponent("Library/LaunchAgents"))
        // Chosen by the user inside a closed folder: still theirs to fill.
        let chosen = home.appendingPathComponent("Library")
        XCTAssertNotNil(Downloads.extensionDestination(["x.txt"], in: chosen, overwrite: false, rules: rules))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Library/LaunchAgents").path))
    }

    func testDestinationMakesFoldersButNeverLeavesTheDownloadFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("extension-downloads-\(UUID())")
        let root = base.appendingPathComponent("Downloads"), outside = base.appendingPathComponent("Outside")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let nested = try XCTUnwrap(Downloads.extensionDestination(["a", "b", "file.txt"], in: root, overwrite: false))
        XCTAssertEqual(nested.file.path, root.appendingPathComponent("a/b/file.txt").path)
        XCTAssertNil(nested.replaces)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("a/b").path))

        // Overwrite downloads beside the old file, which stays until the new one is complete.
        let taken = root.appendingPathComponent("taken.txt")
        try Data("old".utf8).write(to: taken)
        XCTAssertEqual(Downloads.extensionDestination(["taken.txt"], in: root, overwrite: false)?.file.lastPathComponent, "taken 2.txt")
        XCTAssertNil(Downloads.extensionDestination(["taken.txt"], in: root, overwrite: false)?.replaces)
        let overwrite = try XCTUnwrap(Downloads.extensionDestination(["taken.txt"], in: root, overwrite: true))
        XCTAssertEqual(overwrite.file.lastPathComponent, "taken 2.txt")
        XCTAssertEqual(overwrite.replaces, "taken.txt")
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "old")
        try Data("new".utf8).write(to: overwrite.file)
        XCTAssertEqual(Downloads.replace(taken, with: overwrite.file)?.path, taken.path)
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "new")
        XCTAssertFalse(fm.fileExists(atPath: overwrite.file.path))

        // A path another download is writing is never replaced, then or at the end.
        XCTAssertNil(Downloads.extensionDestination(["taken.txt"], in: root, overwrite: true, reserved: [taken])?.replaces)
        try Data("other".utf8).write(to: overwrite.file)
        XCTAssertNil(Downloads.replace(taken, with: overwrite.file, reserved: [taken]))
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "new")

        // A folder is never overwritten, only stepped around.
        try fm.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        XCTAssertEqual(Downloads.extensionDestination(["folder"], in: root, overwrite: true)?.file.lastPathComponent, "folder 2")
        XCTAssertNil(Downloads.extensionDestination(["folder"], in: root, overwrite: true)?.replaces)

        // A missing download folder is not made again.
        let gone = base.appendingPathComponent("Gone")
        XCTAssertNil(Downloads.extensionDestination(["a", "file.txt"], in: gone, overwrite: false))
        XCTAssertFalse(fm.fileExists(atPath: gone.path))

        // A symlink inside the folder that leads out of it is refused, and nothing is made there.
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertNil(Downloads.extensionDestination(["link", "escape.txt"], in: root, overwrite: false))
        XCTAssertNil(Downloads.extensionDestination(["link", "deeper", "escape.txt"], in: root, overwrite: false))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
    }

    /// A paused row's partial file has left `pendingDestinations` but is still being
    /// written: overwrite steps around it, then and at the end, so its resume survives.
    func testOverwriteNeverReplacesAPausedDownloadsPartialFile() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("extension-downloads-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let partial = root.appendingPathComponent("big.iso")
        try Data("half".utf8).write(to: partial)
        let manager = Downloads(profileID: UUID(), directory: root, sandboxed: true)
        _ = manager.add(.init(name: "big.iso", destination: partial, total: 100, received: 4, state: "paused", reason: "Paused"))
        XCTAssertTrue(manager.writing.contains(partial))

        let chosen = try XCTUnwrap(Downloads.extensionDestination(["big.iso"], in: root, overwrite: true, reserved: manager.writing))
        XCTAssertEqual(chosen.file.lastPathComponent, "big 2.iso")
        XCTAssertNil(chosen.replaces)
        try Data("other".utf8).write(to: chosen.file)
        XCTAssertNil(Downloads.replace(partial, with: chosen.file, reserved: manager.writing))
        XCTAssertEqual(try String(contentsOf: partial, encoding: .utf8), "half")

        // APFS ignores case: `Big.iso` is the paused `big.iso` too.
        let other = try XCTUnwrap(Downloads.extensionDestination(["Big.iso"], in: root, overwrite: true, reserved: manager.writing))
        XCTAssertNil(other.replaces)
        try Data("other".utf8).write(to: other.file)
        XCTAssertNil(Downloads.replace(root.appendingPathComponent("Big.iso"), with: other.file, reserved: manager.writing))
        XCTAssertEqual(try String(contentsOf: partial, encoding: .utf8), "half")
        XCTAssertEqual(Downloads.pathKey(root.appendingPathComponent("Cafe\u{301}.iso")), Downloads.pathKey(root.appendingPathComponent("café.ISO")))
    }

    func testRemoveFileTrashesOnlyAFinishedFileAndKeepsItsRow() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("extension-downloads-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let manager = Downloads(profileID: UUID(), directory: root, sandboxed: true)
        let file = root.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        // Never the real Trash.
        var trashed: [URL] = []
        let trash = { (url: URL) in trashed.append(url); try fm.removeItem(at: url) }
        let live = manager.add(.init(name: "a.txt", destination: file, state: "paused", reason: "Paused"))
        XCTAssertThrowsError(try ExtensionDownloads.removeFile(live, in: manager, trash: trash))
        XCTAssertTrue(trashed.isEmpty)
        let done = manager.add(.init(name: "a.txt", destination: file, state: "done"))
        try ExtensionDownloads.removeFile(done, in: manager, trash: trash)
        XCTAssertEqual(trashed.map(\.lastPathComponent), ["a.txt"])
        XCTAssertEqual(done.status, .missing)
        XCTAssertTrue(manager.items.contains { $0 === done })
        XCTAssertThrowsError(try ExtensionDownloads.removeFile(done, in: manager, trash: trash), "Already deleted")
        XCTAssertEqual(trashed.count, 1)
    }

    /// `chrome.downloads` listeners wake at the next save, not at the end of their wait.
    func testNextChangeReturnsAtTheNextSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-downloads-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(profileID: UUID(), directory: root, sandboxed: true)
        var woke = false
        let waiter = Task { await manager.nextChange(within: .seconds(25)); woke = true }
        let deadline = ContinuousClock.now + .seconds(3)
        while !woke, ContinuousClock.now < deadline {
            manager.save()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(woke)
        await waiter.value
    }

    /// The folder going away and coming back leaves a paused row's own reason as it was.
    func testAFolderDetourKeepsTheInterruptedReason() async throws {
        final class Gone: @unchecked Sendable { var on = true }
        let gone = Gone()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-downloads-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Downloads(profileID: UUID(), directory: root, sandboxed: true, destinationProbe: { request in
            .init(request: request, url: request.record.destination, readable: true, unavailable: gone.on)
        })
        let interrupted = "Interrupted — The network connection was lost. Resume available."
        let row = manager.add(.init(name: "a.bin", destination: root.appendingPathComponent("a.bin"), total: 10, received: 4,
                                    state: "paused", reason: interrupted))
        manager.refreshMissing()
        await manager.waitForDestinationRefresh()
        XCTAssertEqual(row.state, .failed("Download folder unavailable. Reconnect it to resume."))
        gone.on = false
        manager.refreshMissing()
        await manager.waitForDestinationRefresh()
        XCTAssertEqual(row.state, .failed(interrupted))
    }

    /// `downloads.open` counts a click or key only if it went to the extension's own page.
    func testTheOpenGestureMustHaveGoneToTheExtensionsOwnPage() {
        let base = URL(string: "webkit-extension://abc/")!
        let now = ContinuousClock.now
        XCTAssertTrue(ExtensionHost.isOwnPageGesture((now, URL(string: "webkit-extension://abc/page.html")), base: base, now: now))
        XCTAssertFalse(ExtensionHost.isOwnPageGesture((now, URL(string: "https://example.com/")), base: base, now: now),
                       "typed into a website while the extension's page took focus")
        XCTAssertFalse(ExtensionHost.isOwnPageGesture((now, URL(string: "webkit-extension://other/page.html")), base: base, now: now))
        XCTAssertFalse(ExtensionHost.isOwnPageGesture((now, nil), base: base, now: now))
        XCTAssertFalse(ExtensionHost.isOwnPageGesture((now - .seconds(6), URL(string: "webkit-extension://abc/page.html")), base: base, now: now))
        XCTAssertFalse(ExtensionHost.isOwnPageGesture(nil, base: base, now: now))
        ExtensionHost.notePageGesture(to: URL(string: "https://example.com/"))
        XCTAssertFalse(ExtensionHost.isOwnPageGesture(ExtensionHost.lastPageGesture, base: base))
    }
}
