import AppKit
import Security
import SwiftUI
import XCTest
@testable import vane
@testable import VanePasswords

@MainActor final class PasswordManagerSearchTests: XCTestCase {
    func testSearchCombinesSiteAndUsernameAndIgnoresExtraWhitespace() {
        let logins = [Passwords.Login(host: "mail.example", account: "ada@example.com"),
                      Passwords.Login(host: "mail.example", account: "bob@example.com"),
                      Passwords.Login(host: "bank.example", account: "bob")]
        XCTAssertEqual(PasswordsPane.groups(logins, query: " mail\n BOB ").flatMap(\.logins),
                       [logins[1]])
        XCTAssertTrue(PasswordsPane.groups(logins, query: "bank ada").isEmpty)
        XCTAssertEqual(PasswordsPane.groups(logins, query: "\n\t ").flatMap(\.logins).count, 3)
    }

    func testSortingUsesAccountNamesAndLastUseWithStableWebsiteTies() {
        let a = Passwords.Login(host: "a.example", account: "zoe")
        let b = Passwords.Login(host: "b.example", account: "ada")
        XCTAssertEqual(PasswordsPane.groups([a, b], query: "", sort: .username).map(\.host), ["b.example", "a.example"])
        let capital = Passwords.Login(host: "b.example", account: "Zoe")
        XCTAssertEqual(PasswordsPane.groups([capital, b], query: "").flatMap(\.logins), [b, capital])
        let c = Passwords.Login(host: "c.example", account: "İrem")
        XCTAssertEqual(PasswordsPane.groups([a, b, c], query: "irem").map(\.host), ["c.example"])
        XCTAssertEqual(PasswordsPane.groups([a, b], query: "", sort: .recent, used: [b.id: .now]).map(\.host), ["b.example", "a.example"])
        XCTAssertEqual(PasswordsPane.groups([b, a], query: "", sort: .recent).map(\.host), ["a.example", "b.example"])
    }

    func testNeverSavedSearchUsesTheSameWhitespaceRules() {
        XCTAssertEqual(PasswordsPane.matching(["mail.example", "bank.example"], query: " mail\nexample "),
                       ["mail.example"])
    }
}

@MainActor final class PasswordPopupPresentationTests: XCTestCase {
    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
    }

    private func render<V: View>(_ view: V, width: CGFloat, name: String? = nil) throws -> NSBitmapImageRep {
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .light).frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        hosting.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer { window.close() }
        window.orderFront(nil)
        hosting.frame.size = CGSize(width: width, height: hosting.fittingSize.height)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        hosting.frame.size = CGSize(width: width, height: hosting.fittingSize.height)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(hosting.bounds.width), pixelsHigh: Int(ceil(hosting.bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = hosting.bounds.size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["VANE_PASSWORD_SNAPSHOTS"], let name {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        return bitmap
    }

    private func offer(_ password: String, update: Bool = false, host: String = "accounts.example.com",
                       account: String = "ada@example.com") -> PasswordOfferCard {
        PasswordOfferCard(offer: PendingSave(host: host, account: account, password: password, update: update),
                          profileID: ProfileManager.defaultID, dismiss: {}, save: {}, never: {})
    }

    func testSaveOfferMasksBothThePasswordAndItsLength() throws {
        let short = try render(offer("x"), width: 340, name: "save-password")
        let long = try render(offer(String(repeating: "secret", count: 30)), width: 340, name: "concealed-long")
        XCTAssertEqual(short.representation(using: .png, properties: [:]),
                       long.representation(using: .png, properties: [:]),
                       "A concealed credential must render identically regardless of its secret")
    }

    func testFailedKeychainSaveKeepsTheOfferOpenAndReportsTheProblem() throws {
        let profile = UUID()
        let host = "password-popup-fixture-\(UUID().uuidString.lowercased()).invalid"
        let account = "fixture"
        let foreign: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: host,
            kSecAttrAccount as String: account,
            kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecAttrSecurityDomain as String: try XCTUnwrap(Passwords.namespace(profileID: profile,
                                                                              dataDir: Store.overrideDirectory)),
            kSecAttrCreator as String: NSNumber(value: 0x5465_7374),
        ]
        var item = foreign
        item[kSecValueData as String] = Data("foreign-fixture".utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw XCTSkip("Fixture Keychain unavailable: \(status)") }
        defer { SecItemDelete(foreign as CFDictionary) }
        let tab = Tab(profileID: profile)
        let pending = PendingSave(host: host, account: account, password: "new-fixture")
        tab.pendingSave = pending
        tab.confirmSave()
        XCTAssertEqual(tab.pendingSave, pending)
        XCTAssertNotNil(tab.passwordSaveProblem)
        XCTAssertNil(Passwords.password(host: host, account: account, profileID: profile))
    }

    func testClosingSettingsClearsSecretsAndInvalidatesPendingAuthentication() throws {
        SettingsWindow.show(tab: "general")
        let window = try XCTUnwrap(NSApp.windows.first(where: { SettingsWindow.holds($0) }))
        window.setFrameOrigin(CGPoint(x: -10000, y: -10000))
        let secrets = PasswordManagerSecrets()
        secrets.watchSettingsClose()
        defer { secrets.stopWatching(); window.close() }
        secrets.adding = true
        secrets.editing = "fixture"
        secrets.draftAccount = "fixture"
        secrets.draftPassword = "draft-fixture"
        secrets.revealed["fixture"] = "revealed-fixture"
        let pending = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(60)) }
        secrets.forgetting["fixture"] = pending
        let context = secrets.secretContext
        window.close()
        XCTAssertFalse(secrets.adding)
        XCTAssertNil(secrets.editing)
        XCTAssertTrue(secrets.draftAccount.isEmpty)
        XCTAssertTrue(secrets.draftPassword.isEmpty)
        XCTAssertTrue(secrets.revealed.isEmpty)
        XCTAssertTrue(secrets.forgetting.isEmpty)
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNotEqual(secrets.secretContext, context,
                          "A pending authentication must not restore a secret after Settings closes")
    }
}
