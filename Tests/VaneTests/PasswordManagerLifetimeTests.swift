import AppKit
import Combine
import XCTest
@testable import vane
@testable import VanePasswords

@MainActor final class PasswordManagerLifetimeTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare() }

    func testExpiredAuthorizationRejectsSaveAndClearsDraft() {
        let secrets = PasswordManagerSecrets()
        secrets.beginEditing("fixture", account: "ada", password: "secret")
        XCTAssertTrue(secrets.authorizesEdit("fixture"))
        let context = secrets.secretContext
        XCTAssertFalse(secrets.authorizesEdit("fixture", now: .now + .seconds(301)))
        XCTAssertNil(secrets.editing)
        XCTAssertTrue(secrets.draftPassword.isEmpty)
        XCTAssertNotEqual(context, secrets.secretContext)
    }

    func testExpiryClearsDraftWithoutAnotherInteraction() async throws {
        let secrets = PasswordManagerSecrets()
        secrets.beginEditing("fixture", account: "ada", password: "secret", lifetime: .milliseconds(30))
        try await compatibilityWait { secrets.editing == nil }
        XCTAssertTrue(secrets.draftPassword.isEmpty)
    }

    private let workspace = NotificationCenter(), distributed = NotificationCenter()
    private var sessionLock: AnyPublisher<Notification, Never> {
        SessionLock.publisher(workspace: workspace, distributed: distributed)
    }
    private var sessionEvents: [(NotificationCenter, Notification.Name)] {
        [(distributed, SessionLock.screenIsLocked),
         (workspace, NSWorkspace.screensDidSleepNotification),
         (workspace, NSWorkspace.willSleepNotification),
         (workspace, NSWorkspace.sessionDidResignActiveNotification)]
    }

    func testSessionLockHidesARevealedPasswordAndDropsALateAnswer() {
        let previous = Passwords.authenticator
        defer { Passwords.authenticator = previous }
        var answers: [@MainActor (Bool) -> Void] = []
        Passwords.authenticator = { _, done in answers.append(done) }
        let reveal = PasswordReveal(sessionLock: sessionLock)
        for (center, name) in sessionEvents {
            reveal.toggle("show")
            answers.removeLast()(true)
            XCTAssertTrue(reveal.revealed)
            center.post(name: name, object: nil)
            XCTAssertFalse(reveal.revealed, "\(name.rawValue) must hide the password")

            reveal.toggle("show")
            center.post(name: name, object: nil)
            answers.removeLast()(true)
            XCTAssertFalse(reveal.revealed, "A prompt from before \(name.rawValue) must not reveal")
        }
    }

    func testScreenLockClearsDraftsButAppSwitchKeepsThem() {
        let secrets = PasswordManagerSecrets(sessionLock: sessionLock)
        secrets.watchSettingsClose()
        defer { secrets.stopWatching() }
        secrets.editing = "fixture"
        secrets.draftPassword = "secret"
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertEqual(secrets.editing, "fixture", "Switching apps mid-edit must keep the draft")
        for (center, name) in sessionEvents {
            secrets.editing = "fixture"
            secrets.draftPassword = "secret"
            secrets.revealed["fixture"] = "secret"
            let context = secrets.secretContext
            center.post(name: name, object: nil)
            XCTAssertNil(secrets.editing)
            XCTAssertTrue(secrets.draftPassword.isEmpty)
            XCTAssertTrue(secrets.revealed.isEmpty)
            XCTAssertNotEqual(secrets.secretContext, context)
        }
    }
}
