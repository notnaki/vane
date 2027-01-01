import Foundation
import XCTest
@testable import VaneCore
@testable import VaneMenu
@testable import vane

/// The installer's choice of which existing apps an install may replace, and its check of the
/// template it copies. Nothing built here is ever launched.
final class WebAppBundleTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    private func fakeApp(_ name: String, id: String, scope: String?, more: [String: Any] = [:]) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var plist = more
        plist["CFBundleIdentifier"] = id
        if let scope { plist[WebAppRules.scopeKey] = scope }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    /// Settings' Install button: the service runs the `vane` inside its own Vane, and passes on
    /// how things are or why it couldn't.
    func testTheInstallerRunsItsOwnVanesInstall() throws {
        let helpers = folder.appendingPathComponent("Vane.app/Contents/Helpers"), host = folder.appendingPathComponent("Vane.app")
        XCTAssertNotNil(WebAppBundle.agentTools(in: host, install: nil).error, "no vane in this copy")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        func vane(_ script: String) throws {
            let file = helpers.appendingPathComponent("vane")
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let ran = folder.appendingPathComponent("ran")
        try vane("echo \"$*\" >> '\(ran.path)'; echo outdated: general")
        XCTAssertEqual(WebAppBundle.agentTools(in: host, install: nil).line, "outdated: general")
        XCTAssertEqual(try String(contentsOf: ran, encoding: .utf8), "install --check\n", "looking installs nothing")
        for (pick, said) in [((true, true), "general,claude-code"), ((true, false), "claude-code"), ((false, true), "general"), ((false, false), "none")] {
            try? FileManager.default.removeItem(at: ran)
            XCTAssertEqual(WebAppBundle.agentTools(in: host, install: pick).line, "outdated: general", "what a second look says, not what was hoped for")
            XCTAssertEqual(try String(contentsOf: ran, encoding: .utf8), "install --only \(said)\ninstall --check\n")
        }
        try vane("echo 'another program is there' >&2; exit 1")
        let refused = WebAppBundle.agentTools(in: host, install: (true, true))
        XCTAssertNil(refused.line)
        XCTAssertEqual(refused.error, "another program is there")
        try vane("kill -9 $$")
        XCTAssertEqual(WebAppBundle.agentTools(in: host, install: (true, true)).error?.isEmpty, false, "stopped without a word still gets a reason")
    }

    /// Settings reads the line `vane install --check` prints.
    func testWhatTheCommandSaysIsReadByAgent() {
        typealias Tools = ControlHooks.AgentTools
        XCTAssertEqual(Tools("installed: general, claude-code"), Tools(state: .installed, agents: [.claudeCode, .others]))
        XCTAssertEqual(Tools("outdated: general"), Tools(state: .outdated, agents: [.others]))
        XCTAssertEqual(Tools("installed: no agents"), Tools(state: .installed, agents: []))
        XCTAssertNil(Tools("something else"))
    }

    func testWebAppIDsHaveThePrefixAndExactlyTheHexDigits() {
        let prefix = WebAppRules.bundlePrefix
        XCTAssertTrue(WebAppBundle.isWebAppID(prefix + String(repeating: "a", count: 32), hexDigits: 32))
        XCTAssertTrue(WebAppBundle.isWebAppID(prefix + "0123456789ab", hexDigits: 12))
        XCTAssertFalse(WebAppBundle.isWebAppID(prefix + "0123456789ab", hexDigits: 32))
        XCTAssertFalse(WebAppBundle.isWebAppID(prefix + "0123456789AB", hexDigits: 12))
        XCTAssertFalse(WebAppBundle.isWebAppID(prefix + "0123456789a\"", hexDigits: 12))
        XCTAssertFalse(WebAppBundle.isWebAppID("com.example." + "0123456789ab", hexDigits: 12))
        XCTAssertTrue(WebAppBundle.isWebAppID(WebAppRules.newBundleID(), hexDigits: 32))
    }

    func testOnlyTheSameIDAndScopeIsReplaceable() throws {
        let id = WebAppRules.newBundleID(), other = WebAppRules.newBundleID()
        let scope = URL(string: "https://example.com/")!
        let same = try fakeApp("Same", id: id, scope: scope.absoluteString)
        let otherScope = try fakeApp("Other Scope", id: id, scope: "https://other.example/")
        let noScope = try fakeApp("No Scope", id: id, scope: nil)
        let otherID = try fakeApp("Other ID", id: other, scope: scope.absoluteString)
        XCTAssertTrue(WebAppBundle.replaceable(same, ids: [id], scope: scope))
        XCTAssertFalse(WebAppBundle.replaceable(otherScope, ids: [id], scope: scope))
        XCTAssertFalse(WebAppBundle.replaceable(noScope, ids: [id], scope: scope))
        XCTAssertFalse(WebAppBundle.replaceable(otherID, ids: [id], scope: scope))
        XCTAssertTrue(WebAppBundle.replaceable(otherID, ids: [id, other], scope: scope))
    }

    func testAnotherSitesAppUnderTheSameIDFailsTheInstall() throws {
        let id = WebAppRules.newBundleID()
        let theirs = try fakeApp("Theirs", id: id, scope: "https://other.example/")
        let request = ["name": "Mine", "bundleID": id, "startURL": "https://example.com/", "scope": "https://example.com/"]
        let icon = Data(count: 1024 * 1024 * 4)
        XCTAssertThrowsError(try WebAppBundle.build(template: folder.appendingPathComponent("missing.app"),
                                                    templateRequirement: "", request: request,
                                                    icon: icon, entitlements: folder, into: folder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: theirs.path))
    }

    func testMalformedReplacedIDsFailTheInstall() throws {
        let request = ["name": "Mine", "bundleID": WebAppRules.newBundleID(), "startURL": "https://example.com/",
                       "scope": "https://example.com/", "replaces": "com.apple.Safari"]
        XCTAssertThrowsError(try WebAppBundle.build(template: folder, templateRequirement: "", request: request,
                                                    icon: Data(count: 1024 * 1024 * 4), entitlements: folder, into: folder))
    }

    func testOnlyAppsFromBeforePerInstallIDsAreOutdated() throws {
        let old = WebAppRules.legacyBundleID(scope: URL(string: "https://example.com/")!, profile: "p")
        try fakeApp("Old", id: old, scope: "https://example.com/")
        try fakeApp("New", id: WebAppRules.newBundleID(), scope: "https://example.com/")
        try fakeApp("No Scope", id: old, scope: nil)
        try fakeApp("Other", id: "com.example.app", scope: "https://example.com/")
        let found = WebAppBundle.outdated(in: folder)
        XCTAssertEqual(found.map(\.name), ["Old"])
        XCTAssertEqual(found.map(\.id), [old])
    }

    /// File ▸ Update Dock Apps…: what is listed, and that it is made again as it was.
    @MainActor func testAppsMadeByAnOlderHostAreOfferedAnUpdate() throws {
        let mine = UUID(), gone = UUID(), scope = URL(string: "https://example.com/app/")!
        func made(_ name: String, host: String, profile: UUID, start: String) throws -> WebApps.Installed {
            let id = WebAppRules.newBundleID()
            let app = try fakeApp(name, id: id, scope: scope.absoluteString,
                                  more: [WebAppRules.versionKey: host, WebAppRules.startKey: start])
            return .init(scope: scope, id: id, url: app, name: "Recorded name", profile: profile.uuidString)
        }
        let old = try made("Renamed", host: "1", profile: mine, start: "https://example.com/app/inbox")
        let new = try made("Current", host: "2", profile: mine, start: "https://example.com/app/")
        let orphan = try made("Orphan", host: "1", profile: gone, start: "https://example.com/app/")
        let trashed = try made("Trashed", host: "1", profile: mine, start: "https://example.com/app/")
        try FileManager.default.removeItem(at: trashed.url)
        let first = WebAppRules.legacyBundleID(scope: scope, profile: mine.uuidString)
        try fakeApp("First", id: first, scope: scope.absoluteString, more: [WebAppRules.startKey: "https://elsewhere.example/"])
        try fakeApp("Not Ours", id: WebAppRules.legacyBundleID(scope: scope, profile: gone.uuidString), scope: scope.absoluteString)

        // The same app twice, as Finder's Duplicate leaves it.
        let copy = WebApps.Installed(scope: scope, id: old.id, url: folder.appendingPathComponent("Renamed copy.app"),
                                     name: "Recorded name", profile: mine.uuidString)
        try FileManager.default.copyItem(at: old.url, to: copy.url)

        let installed = [old, copy, new, orphan, trashed]
        let found = AddToDock.oldApps(before: 2, installed: installed, in: folder, profiles: [mine])
        XCTAssertEqual(found.map(\.name), ["First", "Renamed"])
        XCTAssertEqual(found.map(\.id), [first, old.id])
        // A start page outside the app's own site would open the browser at launch.
        XCTAssertEqual(found.map(\.start.absoluteString), [scope.absoluteString, "https://example.com/app/inbox"])
        XCTAssertEqual(found.map(\.profile), [mine, mine])
        XCTAssertEqual(AddToDock.oldApps(before: 0, installed: installed, in: folder, profiles: [mine]), [])
    }

    func testTheTemplateMustHaveTheServicesSignerOrItsOwnHash() {
        let signer = " and anchor apple generic and certificate leaf[subject.OU] = ABCDE12345"
        XCTAssertEqual(WebAppBundle.templateRequirement(service: "identifier \"\(WebAppBundle.serviceName)\"" + signer,
                                                        template: "cdhash H\"00\""),
                       "identifier \"io.github.notnaki.vane.webapp.template\"" + signer)
        XCTAssertEqual(WebAppBundle.templateRequirement(service: "cdhash H\"11\"", template: "cdhash H\"00\""), "cdhash H\"00\"")
        XCTAssertNil(WebAppBundle.templateRequirement(service: "cdhash H\"11\"", template: nil))
    }

    func testOnlyAnUnchangedTemplateIsInstalled() throws {
        let fm = FileManager.default
        let template = folder.appendingPathComponent("Template.app")
        let macOS = template.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        let host = macOS.appendingPathComponent("Host")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: host)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)
        let plist: [String: Any] = ["CFBundleIdentifier": WebAppRules.bundlePrefix + "template",
                                    "CFBundleExecutable": "Host", "CFBundlePackageType": "APPL"]
        let plistURL = template.appendingPathComponent("Contents/Info.plist")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL)
        let sign = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", template.path])
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let requirement = try XCTUnwrap(AppIconPersistence.signingRequirement(for: template))

        let entitlements = folder.appendingPathComponent("Test.entitlements")
        try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0).write(to: entitlements)
        let id = WebAppRules.newBundleID()
        let request = ["name": "Mine", "bundleID": id, "startURL": "https://example.com/", "scope": "https://example.com/"]
        let icon = Data(count: 1024 * 1024 * 4)
        let apps = folder.appendingPathComponent("Applications")
        let built = try WebAppBundle.build(template: template, templateRequirement: requirement, request: request,
                                           icon: icon, entitlements: entitlements, into: apps)
        XCTAssertTrue(AppIconPersistence.verified(built.app, requirement: "identifier \"\(id)\" and (\(built.signature))"))

        var changed = plist
        changed["CFBundleExecutable"] = "Other"
        try PropertyListSerialization.data(fromPropertyList: changed, format: .xml, options: 0).write(to: plistURL)
        let second = folder.appendingPathComponent("Second")
        XCTAssertThrowsError(try WebAppBundle.build(template: template, templateRequirement: requirement, request: request,
                                                    icon: icon, entitlements: entitlements, into: second))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: second.path), [])
    }
}
