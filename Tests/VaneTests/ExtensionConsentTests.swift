import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class ExtensionConsentTests: XCTestCase {
    private var ownedProfiles = Set<UUID>()

    override func tearDown() async throws {
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    func testEveryPermissionVaneProvidesIsReviewedInItsOwnWords() {
        for permission in ExtensionAccess.vaneProvided {
            XCTAssertNotEqual(ExtensionAccess.phrase(permission), permission, permission)
            XCTAssertNotNil(ExtensionAccess.symbol(permission).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }, permission)
        }
        XCTAssertEqual(ExtensionAccess.vaneProvided(by: ["manifest_version": 3, "permissions": ["history", "storage", "proxy"],
                                                         "optional_permissions": ["bookmarks"]]), ["history", "proxy"])
        XCTAssertEqual(ExtensionAccess.vaneProvided(by: ["manifest_version": 2, "permissions": ["history", "debugger"]]), ["debugger"],
                       "the stand-ins are MV3-only")
    }

    func testOnlyWhatTheAcceptedVersionUsedSkipsASecondReview() {
        let saved = ExtensionAccess(permissions: ["storage"], sites: [])
        let requested = ExtensionAccess(permissions: ["storage", "downloads", "history"], sites: [])
        // The accepted version already used downloads, which Vane answered before the review named it.
        let kept = ExtensionAccess.grandfathered(saved, declared: ["storage", "downloads"])
        XCTAssertEqual(kept.map { requested.additions(over: $0).permissions }, ["history"])
        // An update newly asking for downloads is reviewed.
        let fresh = ExtensionAccess.grandfathered(saved, declared: ["storage"])
        XCTAssertEqual(fresh.map { requested.additions(over: $0).permissions }, ["downloads", "history"])
        XCTAssertNil(ExtensionAccess.grandfathered(nil, declared: ["downloads"]), "a new install has nothing to keep")
    }

    func testCancellingInstallationDoesNotRememberTheFolder() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = UUID()
        ownedProfiles.insert(profile)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vane-extension-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Consent Fixture","version":"1.0","permissions":["tabs"],"host_permissions":["https://example.com/*"]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        defer {
            ExtensionHost.forget(profile)
            ScopedPaths.remove(path: folder.path, from: ExtensionHost.key(for: profile))
            try? FileManager.default.removeItem(at: folder)
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSApplication.shared.modalWindow != nil {
                    NSApplication.shared.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try await ExtensionHost.host(for: profile).install(folder: folder)
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: profile)).isEmpty,
                      "Cancelled installation must not persist a bookmark before consent")
    }
}

@MainActor final class ExtensionAccessLifecycleTests: XCTestCase {
    private var profiles = Set<UUID>()
    private var folders: [URL] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
    }

    override func tearDown() async throws {
        for profile in profiles {
            ExtensionHost.forget(profile)
            for folder in folders {
                ScopedPaths.remove(path: folder.path, from: ExtensionHost.key(for: profile))
                ExtensionConsent.remove(for: folder, profileID: profile)
            }
        }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
        let released = profiles
        profiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    private func host() -> ExtensionHost {
        let profile = UUID()
        profiles.insert(profile)
        return ExtensionHost.host(for: profile)
    }

    private func folder(permissions: [String] = ["tabs"], sites: [String] = ["https://example.com/*"],
                        version: Int = 3) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vane-access-\(UUID())")
        folders.append(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest(folder, permissions: permissions, sites: sites, version: version)
        return folder
    }

    private func manifest(_ folder: URL, permissions: [String], sites: [String], version: Int = 3) throws {
        var value: [String: Any] = ["manifest_version": version, "name": "Access Fixture", "version": "1.0"]
        value["permissions"] = version == 2 ? permissions + sites : permissions
        if version == 3 { value["host_permissions"] = sites }
        try JSONSerialization.data(withJSONObject: value).write(to: folder.appendingPathComponent("manifest.json"))
    }

    func testDeclineNeverLoadsOrPersistsMV2OrMV3() async throws {
        for version in [2, 3] {
            let host = host(), folder = try folder(version: version)
            let accepted = try await host.load(folder, installing: true) { review in
                XCTAssertEqual(review.requested.permissions, ["tabs"])
                XCTAssertEqual(review.requested.sites, ["https://example.com/*"])
                XCTAssertTrue(host.controller.extensionContexts.isEmpty)
                XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
                return false
            }
            XCTAssertFalse(accepted)
            XCTAssertTrue(host.installed.isEmpty)
            XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
            XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
        }
    }

    func testApprovedAccessIsGrantedAndRestoredWithoutAnotherPrompt() async throws {
        let host = host(), folder = try folder()
        let accepted = try await host.load(folder, installing: true) { _ in true }
        XCTAssertTrue(accepted)
        let context = try XCTUnwrap(host.installed.first)
        XCTAssertEqual(Set(context.grantedPermissions.keys.map(\.rawValue)), ["tabs"])
        XCTAssertEqual(Set(context.grantedPermissionMatchPatterns.keys.map(\.string)), ["https://example.com/*"])
        XCTAssertEqual(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).count, 1)
        ExtensionHost.forget(host.profileID)
        let restored = ExtensionHost.host(for: host.profileID)
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSApplication.shared.modalWindow != nil {
                    NSApplication.shared.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let deadline = ContinuousClock.now + .seconds(5)
        while restored.installed.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(restored.installed.count, 1, "An unchanged approval must restore on launch")
        let restoredContext = try XCTUnwrap(restored.installed.first)
        XCTAssertEqual(Set(restoredContext.grantedPermissions.keys.map(\.rawValue)), ["tabs"])
        XCTAssertEqual(Set(restoredContext.grantedPermissionMatchPatterns.keys.map(\.string)), ["https://example.com/*"])
    }

    func testExpandedAccessRequiresApprovalAndDeclinePreservesOldConsent() async throws {
        let host = host(), folder = try folder()
        let old = ExtensionAccess(permissions: ["tabs"], sites: ["https://example.com/*"])
        try ExtensionConsent.save(old, for: folder, profileID: host.profileID)
        try manifest(folder, permissions: ["tabs", "cookies"], sites: ["<all_urls>"])
        let accepted = try await host.load(folder, installing: false) { review in
            XCTAssertEqual(review.previous, old)
            XCTAssertEqual(review.requested.additions(over: old).permissions, ["cookies"])
            XCTAssertEqual(review.requested.additions(over: old).sites, ["<all_urls>"])
            return false
        }
        XCTAssertFalse(accepted)
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertEqual(ExtensionConsent.saved(for: folder, profileID: host.profileID), old)
        let retry = try await host.load(folder, installing: true) { _ in true }
        XCTAssertTrue(retry)
        XCTAssertEqual(ExtensionConsent.saved(for: folder, profileID: host.profileID)?.sites, ["<all_urls>"])
    }

    func testPermissionOnlyAndSiteOnlyExpansionsEachRequireReview() async throws {
        for (permissions, sites) in [(["tabs", "cookies"], ["https://example.com/*"]),
                                     (["tabs"], ["https://*.example.com/*"])] {
            let host = host(), folder = try folder(permissions: permissions, sites: sites)
            try ExtensionConsent.save(ExtensionAccess(permissions: ["tabs"], sites: ["https://example.com/*"]),
                                      for: folder, profileID: host.profileID)
            var reviewed = false
            let accepted = try await host.load(folder, installing: false) { _ in
                reviewed = true
                return false
            }
            XCTAssertTrue(reviewed)
            XCTAssertFalse(accepted)
            XCTAssertTrue(host.installed.isEmpty)
        }
    }

    func testShrinkingAccessDropsOldGrantsAndReadditionRequiresReview() async throws {
        let host = host(), folder = try folder(permissions: [], sites: [])
        try ExtensionConsent.save(ExtensionAccess(permissions: ["tabs"], sites: ["<all_urls>"]),
                                  for: folder, profileID: host.profileID)
        let accepted = try await host.load(folder, installing: false) { review in
            XCTAssertTrue(review.updating, "Legacy code is reviewed before adopting a managed copy")
            XCTAssertTrue(review.requested.isEmpty)
            return true
        }
        XCTAssertTrue(accepted)
        let context = try XCTUnwrap(host.installed.first)
        XCTAssertTrue(context.grantedPermissions.isEmpty)
        XCTAssertTrue(context.grantedPermissionMatchPatterns.isEmpty)
        let saved = try XCTUnwrap(ExtensionConsent.saved(for: folder, profileID: host.profileID))
        XCTAssertTrue(saved.isEmpty)
        XCTAssertTrue(ExtensionConsent.Review(name: "Readded", requested: ExtensionAccess(permissions: ["tabs"], sites: []),
                                              previous: saved, installing: false).needsApproval)
    }

    func testLegacyInstallationAndDifferentProfilesNeedTheirOwnConsent() async throws {
        let first = host(), second = host(), folder = try folder()
        _ = try await first.load(folder, installing: true) { _ in true }
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: second.profileID))
        var reviewed = false
        let accepted = try await second.load(folder, installing: false) { review in
            reviewed = true
            XCTAssertNil(review.previous)
            return false
        }
        XCTAssertTrue(reviewed)
        XCTAssertFalse(accepted)
    }

    func testRemovalDeletesConsentAndBookmarksAndReinstallAsksAgain() async throws {
        let host = host(), folder = try folder()
        _ = try await host.load(folder, installing: true) { _ in true }
        host.remove(try XCTUnwrap(host.installed.first))
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
        var reviewed = false
        _ = try await host.load(folder, installing: true) { review in
            reviewed = true
            XCTAssertNil(review.previous)
            return false
        }
        XCTAssertTrue(reviewed)
    }

    func testProfileDeletionDuringReviewCannotCommitAnInstallation() async throws {
        let host = host(), folder = try folder()
        do {
            _ = try await host.load(folder, installing: true) { _ in
                ExtensionHost.forget(host.profileID)
                return true
            }
            XCTFail("A forgotten host must fail closed")
        } catch is CancellationError { }
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
    }

    func testCancelledTaskCannotStartInstallation() async throws {
        let host = host(), folder = try folder()
        let task = Task {
            try await host.load(folder, installing: true) { _ in
                XCTFail("Cancelled task should not prompt")
                return true
            }
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError { }
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
    }

    func testInvalidManifestIsNotRememberedAndCanBeRetried() async throws {
        let host = host(), folder = try folder(version: 99)
        do {
            _ = try await host.load(folder, installing: true) { _ in XCTFail("Invalid manifest must not prompt"); return true }
            XCTFail("Invalid manifest must fail")
        } catch is ExtensionHost.Failure { }
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
        try manifest(folder, permissions: ["tabs"], sites: [])
        let retried = try await host.load(folder, installing: true) { _ in true }
        XCTAssertTrue(retried)
    }

    func testContentScriptExpansionIsIncludedInConsent() async throws {
        let host = host(), folder = try folder(permissions: [], sites: [])
        try Data("window.vaneConsentFixture = true".utf8).write(to: folder.appendingPathComponent("script.js"))
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Script Fixture", "version": "1.0",
            "content_scripts": [["matches": ["https://example.com/*"], "js": ["script.js"]]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try ExtensionConsent.save(ExtensionAccess(permissions: [], sites: []), for: folder, profileID: host.profileID)
        var reviewed = false
        let accepted = try await host.load(folder, installing: false) { review in
            reviewed = true
            XCTAssertEqual(review.requested.sites, ["https://example.com/*"])
            return false
        }
        XCTAssertTrue(reviewed, "Wider content script injection must require review")
        XCTAssertFalse(accepted)
        XCTAssertTrue(host.installed.isEmpty)
    }

    func testApprovedContentScriptSitesAreGranted() async throws {
        let host = host(), folder = try folder(permissions: [], sites: [])
        try Data("window.vaneConsentFixture = true".utf8).write(to: folder.appendingPathComponent("script.js"))
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Script Fixture", "version": "1.0",
            "content_scripts": [["matches": ["https://example.com/*"], "js": ["script.js"]]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        XCTAssertEqual(Set(context.grantedPermissionMatchPatterns.keys.map(\.string)), ["https://example.com/*"])
    }

    func testCorruptConsentRequiresReview() async throws {
        let host = host(), folder = try folder()
        let key = ProfileManager.defaultsKey(ExtensionConsent.baseKey, host.profileID)
        UserDefaults.vane.set([folder.path: Data("corrupt".utf8)], forKey: key)
        var reviewed = false
        let accepted = try await host.load(folder, installing: false) { review in
            reviewed = true
            XCTAssertNil(review.previous)
            return false
        }
        XCTAssertTrue(reviewed)
        XCTAssertFalse(accepted)
        XCTAssertTrue(host.installed.isEmpty)
    }

    func testCancellationDuringReviewCannotPersistAccess() async throws {
        let host = host(), folder = try folder()
        do {
            _ = try await host.load(folder, installing: true) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
            XCTFail("Cancellation during review must fail closed")
        } catch is CancellationError { }
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: host.profileID))
        XCTAssertTrue(ScopedPaths.paths(ExtensionHost.key(for: host.profileID)).isEmpty)
    }

    func testIncognitoCannotInstallExtensions() async throws {
        let host = ExtensionHost.host(for: Profile.incognito.id), folder = try folder()
        do {
            _ = try await host.load(folder, installing: true) { _ in XCTFail("Private installation must not prompt"); return true }
            XCTFail("Private installation must fail closed")
        } catch is CancellationError { }
        XCTAssertTrue(host.installed.isEmpty)
        XCTAssertNil(ExtensionConsent.saved(for: folder, profileID: Profile.incognito.id))
    }

    func testOptionalAccessIsNotAutomaticallyGranted() async throws {
        let host = host(), folder = try folder(permissions: [], sites: [])
        let manifest: [String: Any] = ["manifest_version": 3, "name": "Optional Fixture", "version": "1.0",
                                      "optional_permissions": ["cookies"], "optional_host_permissions": ["<all_urls>"]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let accepted = try await host.load(folder, installing: true) { review in
            XCTAssertTrue(review.requested.isEmpty)
            return true
        }
        XCTAssertTrue(accepted)
        let context = try XCTUnwrap(host.installed.first)
        XCTAssertTrue(context.grantedPermissions.isEmpty)
        XCTAssertTrue(context.grantedPermissionMatchPatterns.isEmpty)
    }

    func testInvalidFirstRestoreDoesNotEraseALaterValidExtensionsPin() async throws {
        let profile = UUID()
        profiles.insert(profile)
        let invalid = try folder(version: 99)
        let valid = try folder(permissions: [], sites: [])
        XCTAssertTrue(ScopedPaths.add(invalid, to: ExtensionHost.key(for: profile)))
        XCTAssertTrue(ScopedPaths.add(valid, to: ExtensionHost.key(for: profile)))
        try ExtensionConsent.save(ExtensionAccess(permissions: [], sites: []), for: valid, profileID: profile)
        UserDefaults.vane.set([valid.path], forKey: ProfileManager.defaultsKey(ExtensionPins.key, profile))
        defer { UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey(ExtensionPins.key, profile)) }
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSApplication.shared.modalWindow != nil {
                    NSApplication.shared.stopModal(withCode: .alertFirstButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let host = ExtensionHost.host(for: profile)
        let deadline = ContinuousClock.now + .seconds(5)
        while host.installed.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(host.installed.count, 1)
        XCTAssertEqual(host.pins, [valid.path], "An earlier failed restore must not prune a still-pending pin")
    }

    func testInstallAndUpdateNeverGrantAccessOnReturn() {
        for installing in [true, false] {
            var review = ExtensionConsent.Review(name: "Fixture", requested: .init(permissions: ["tabs"], sites: []),
                                                 previous: nil, installing: installing)
            review.updating = !installing
            let alert = ExtensionConsent.makePrompt(review)
            XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"], "Return must not grant; Escape denies")
        }
    }

    func testReviewShowsNewAndFullAccessAndExplicitEmptyAccess() throws {
        let old = ExtensionAccess(permissions: ["tabs"], sites: ["https://example.com/*"])
        let review = ExtensionConsent.Review(name: "Fixture", requested: ExtensionAccess(permissions: ["tabs", "cookies"], sites: ["<all_urls>"]),
                                             previous: old, installing: false)
        let alert = ExtensionConsent.makePrompt(review)
        XCTAssertNotNil(alert.accessory)
        let sections = ExtensionConsent.sections(for: review)
        XCTAssertEqual(sections.map(\.title), ["New capabilities", "New website access",
                                                "All requested capabilities", "All requested website access"])
        XCTAssertEqual(sections[0].rows.map(\.detail), ["cookies"], "New access lists only the additions")
        XCTAssertEqual(sections[1].rows, [ExtensionReviewRow(symbol: "globe", title: "All websites", detail: "<all_urls>")])
        XCTAssertEqual(sections[2].rows.map(\.detail), ["cookies", "tabs"])
        XCTAssertEqual(alert.buttons.map(\.title), ["Allow and Enable", "Don’t Allow"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
        XCTAssertEqual(ExtensionAccess(permissions: [], sites: []).sections().flatMap(\.rows).map(\.title),
                       ["None requested", "None requested"])
    }

    func testUnsupportedCapabilitiesShowOneWarningAboveTheList() throws {
        var review = ExtensionConsent.Review(name: "Fixture", requested: .init(permissions: ["tabs"], sites: []),
                                             previous: nil, installing: true)
        XCTAssertNil(ExtensionConsent.warning(for: review))
        review.limitations = ["webRequestBlocking: system WebKit cannot cancel or redirect requests."]
        XCTAssertFalse(review.hasUnsupportedCapabilities, "Partial support is not an unsupported capability")
        for limitation in ["tabCapture: this WebKit version does not recognize this capability.",
                           "nativeMessaging: Vane does not provide connections to native messaging hosts."] {
            review.limitations = [limitation, "identity: this WebKit version does not recognize this capability."]
            XCTAssertEqual(ExtensionConsent.warning(for: review), ExtensionConsent.unsupportedWarning, "One warning above the list, not one per capability")
            XCTAssertFalse(ExtensionConsent.makePrompt(review).informativeText.contains(ExtensionConsent.unsupportedWarning))
            let limitations = try XCTUnwrap(ExtensionConsent.sections(for: review).last)
            XCTAssertEqual(limitations.title, "Compatibility limitations")
            XCTAssertTrue(limitations.warning)
            let (name, reason) = (String(limitation.prefix { $0 != ":" }), String(limitation.drop { $0 != ":" }.dropFirst(2)))
            XCTAssertTrue(limitations.rows.contains { $0.title == name && $0.detail == reason && $0.warning }, "The existing list stays")
        }
        review.limitations = ["contextMenus: Vane does not provide extension items in page menus."]
        review.newlySupportedCapabilities = ["contextMenus"]
        XCTAssertFalse(review.hasUnsupportedCapabilities, "A stale line for a newly supported capability is not a missing feature")
    }
}
