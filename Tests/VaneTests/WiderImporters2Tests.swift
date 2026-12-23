import Foundation
import XCTest
@testable import vane
@testable import VaneImport

/// Import lists browser profiles by the names the browser shows. Made-up files only.
final class WiderImporters2Tests: XCTestCase {
    func testProfilesShowTheBrowsersOwnNames() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("importers2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let support = home.appendingPathComponent("Library/Application Support")
        func touch(_ path: String, _ text: String = "") throws {
            let url = support.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try touch("Google/Chrome/Local State", #"{"profile":{"info_cache":{"Profile 1":{"name":"Work"},"Profile 2":{"name":"","gaia_name":"Home"},"Profile 3":{"name":"Work"}}}}"#)
        for dir in ["Profile 1", "Profile 2", "Profile 3", "Profile 4"] { try touch("Google/Chrome/\(dir)/History") }
        try touch("Firefox/profiles.ini", "[Profile0]\nName=Personal\nIsRelative=1\nPath=Profiles/ab12.default-release\n")
        try touch("Firefox/Profiles/ab12.default-release/places.sqlite")

        let found = BrowserImport.discover(home: home, allowed: ["Chrome", "Firefox"]).profiles
        let chrome = Dictionary(uniqueKeysWithValues: found.filter { $0.browser == "Chrome" }.map { ($0.profile, $0.label) })
        XCTAssertEqual(chrome, ["Profile 1": "Work (Profile 1)", "Profile 2": "Home",
                                "Profile 3": "Work (Profile 3)", "Profile 4": "Profile 4"])
        let firefox = try XCTUnwrap(found.first { $0.browser == "Firefox" })
        XCTAssertEqual(firefox.label, "Personal")
        XCTAssertEqual(firefox.profile, "ab12.default-release")
    }
}
