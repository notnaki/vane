import AppKit
import SwiftUI
import XCTest
@testable import vane
@testable import VanePasswords

/// Settings → Passwords at the default Settings window size, light and dark, with a names-only
/// fixture list (no Keychain) and a stubbed lock (no Touch ID). Set
/// `VANE_PASSWORD_SNAPSHOTS=<dir>` to write the PNGs for visual sign-off.
@MainActor final class PasswordManagerSnapshotTests: XCTestCase {
    private let profile = ProfileManager.defaultID
    private let fixture = [
        Passwords.Login(host: "mail.example", account: "ada@example.com"),
        Passwords.Login(host: "mail.example", account: "work@example.com"),
        Passwords.Login(host: "bank.example", account: "ada"),
        Passwords.Login(host: "github.com", account: "ada-lovelace"),
        Passwords.Login(host: "news.example", account: ""),
        Passwords.Login(host: "shop.example", account: "ada+shop@example.com"),
    ]

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        UserDefaults.vane.removeObject(forKey: PasswordPaneLock.requiredKey)
    }

    /// Settings in front and, unless `inline`, the macOS sheet: the pane prompts as it
    /// would in the app, into a stub.
    private func prompting(_ lock: PasswordPaneLock, inline: Bool = false) -> PasswordPaneLock {
        lock.mayPrompt = { true }
        lock.biometricsAvailable = { inline }
        return lock
    }

    private func unlockedLock() -> PasswordPaneLock {
        let lock = PasswordPaneLock(distributed: NotificationCenter(), authenticate: { _, done in done(true); return nil })
        lock.unlock(profile)
        return lock
    }

    private func pane(lock: PasswordPaneLock, deletion: PasswordPendingDeletion = .init(delete: { _, _ in }),
                      secrets: PasswordManagerSecrets? = nil, openHost: String? = nil,
                      logins: [Passwords.Login]? = nil) -> some View {
        let logins = logins ?? fixture
        // The window's content area and SettingsView's chrome above a profile pane.
        return VStack(alignment: .leading, spacing: 0) {
            Label("Back to Profiles", systemImage: "chevron.left").foregroundStyle(Color.accentColor)
                .padding(.top, 20)
            Text("Personal").font(Look.caption).foregroundStyle(.secondary).padding(.top, 8)
            PasswordsPane(settingsProfileID: profile, lock: lock, deletion: deletion,
                          fetch: { _ in logins }, secrets: secrets, openHost: openHost)
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.horizontal, 64).padding(.bottom, 24)
        .frame(width: 760, height: 560, alignment: .top)
        .font(Look.text)
        .toggleStyle(.switch)
    }

    @discardableResult
    private func render<V: View>(_ view: V, name: String? = nil, width: CGFloat? = nil, dark: Bool) throws -> NSBitmapImageRep {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: width ?? 760, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        hosting.appearance = appearance
        window.contentView = hosting
        defer { window.close() }
        window.orderFront(nil)
        // Fetches, the lock and the toast all settle on the main actor.
        for _ in 0..<4 {
            hosting.frame.size = CGSize(width: width ?? 760, height: max(1, hosting.fittingSize.height))
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        }
        hosting.displayIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["VANE_PASSWORD_SNAPSHOTS"], let name {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
        return bitmap
    }

    /// The locked pane draws no login names at all, and asks once on appearance: what it
    /// draws must not depend on which logins are saved, while the unlocked list does.
    func testLockedPaneHidesTheListAndPromptsOnAppear() throws {
        var asked = 0
        let lock = prompting(PasswordPaneLock(distributed: NotificationCenter(), authenticate: { _, _ in asked += 1; return nil }))
        let png = { (bitmap: NSBitmapImageRep) in bitmap.representation(using: .png, properties: [:]) }
        let locked = try render(pane(lock: lock), dark: false)
        XCTAssertEqual(asked, 1, "Opening the pane must ask for authentication")
        let lockedEmpty = try render(pane(lock: lock, logins: []), dark: false)
        XCTAssertEqual(png(locked), png(lockedEmpty), "A locked pane must not draw anything of the saved logins")
        let open = try render(pane(lock: unlockedLock()), dark: false)
        let openEmpty = try render(pane(lock: unlockedLock(), logins: []), dark: false)
        XCTAssertNotEqual(png(open), png(openEmpty), "The unlocked list must show, or the check above proves nothing")
        XCTAssertNotEqual(png(locked), png(open))
    }

    /// A revealed password reads as plain text in the row, and copy feedback is the pane's
    /// bottom pill (as it appears after Copy), not loose text in the corner.
    func testRevealedPasswordAndCopiedPill() throws {
        for dark in [false, true] {
            let secrets = PasswordManagerSecrets()
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let view = pane(lock: unlockedLock(), secrets: secrets, openHost: "mail.example")
                .overlay(alignment: .bottom) { PasswordUndoToast(text: "Password copied").padding(.bottom, Look.inset + 24) }
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(Color(nsColor: .windowBackgroundColor))
            let (window, hosting) = host(view)
            defer { window.close() }
            window.appearance = appearance
            hosting.appearance = appearance
            secrets.revealed[fixture[0].id] = "l1I0O-example!"
            settle(hosting)
            hosting.displayIfNeeded()
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            if let folder = ProcessInfo.processInfo.environment["VANE_PASSWORD_SNAPSHOTS"] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try bitmap.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("revealed-copied-\(dark ? "dark" : "light").png"))
            }
        }
    }

    // MARK: Pane wiring

    private final class Selection: ObservableObject {
        @Published var profile: UUID?
        init(_ profile: UUID?) { self.profile = profile }
    }

    private struct Switching: View {
        @ObservedObject var selection: Selection
        let lock: PasswordPaneLock
        let deletion: PasswordPendingDeletion
        let logins: [Passwords.Login]
        var body: some View {
            PasswordsPane(settingsProfileID: selection.profile, lock: lock, deletion: deletion,
                          fetch: { [logins] _ in logins })
                .frame(width: 632, height: 480)
        }
    }

    /// An attached, offscreen window that stays up while the test changes state.
    private func host<V: View>(_ view: V) -> (NSWindow, NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 760, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        settle(hosting)
        return (window, hosting)
    }

    private func settle(_ view: NSView) {
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
    }

    private func deletion(counting deletes: @escaping () -> Void) -> PasswordPendingDeletion {
        PasswordPendingDeletion(grace: .seconds(60)) { _, _ in deletes() }
    }

    /// A pane instance that last showed another profile must not keep that unlock.
    func testOpeningThePaneForAnotherProfileRelocks() throws {
        var asked = 0
        let lock = prompting(PasswordPaneLock(distributed: NotificationCenter(), authenticate: { _, done in
            asked += 1; done(asked == 1); return nil
        }))
        let elsewhere = UUID()
        lock.unlock(elsewhere)
        XCTAssertEqual(lock.unlockedProfile, elsewhere)
        let (window, _) = host(pane(lock: lock))
        defer { window.close() }
        XCTAssertNil(lock.unlockedProfile, "Opening another profile's passwords must relock the first")
        XCTAssertEqual(asked, 2, "…and ask for this profile")
    }

    func testChangingProfileLocksAndRunsThePendingDelete() throws {
        let manager = ProfileManager.shared
        let other = manager.create(name: "Password pane switch fixture")
        defer { _ = manager.delete(other.id) }
        var deletes = 0
        let deletion = deletion { deletes += 1 }
        let lock = unlockedLock()
        let selection = Selection(profile)
        let (window, hosting) = host(Switching(selection: selection, lock: lock, deletion: deletion, logins: fixture))
        defer { window.close() }
        deletion.schedule(fixture[0], profileID: profile)
        selection.profile = other.id
        settle(hosting)
        XCTAssertNil(lock.unlockedProfile, "Switching profile must lock the list")
        XCTAssertNil(deletion.pending)
        XCTAssertEqual(deletes, 1, "Switching profile must run the delete waiting on its toast")
    }

    func testLockingTheOpenPaneRunsThePendingDeleteAndForgetsSecrets() throws {
        var deletes = 0
        let deletion = deletion { deletes += 1 }
        let lock = unlockedLock()
        let secrets = PasswordManagerSecrets()
        let (window, hosting) = host(pane(lock: lock, deletion: deletion, secrets: secrets, openHost: "mail.example"))
        defer { window.close() }
        secrets.revealed[fixture[0].id] = "fixture-secret"
        deletion.schedule(fixture[2], profileID: profile)
        lock.lock()
        settle(hosting)
        XCTAssertTrue(secrets.revealed.isEmpty, "A locked pane must not keep a revealed password")
        XCTAssertEqual(deletes, 1, "Locking must run the delete waiting on its toast")
    }

    func testPresentingThePaneAgainAsksAgain() throws {
        var asked = 0
        let lock = prompting(PasswordPaneLock(distributed: NotificationCenter(), authenticate: { _, done in
            asked += 1; done(false); return nil
        }))
        let (window, hosting) = host(pane(lock: lock))
        defer { window.close() }
        XCTAssertEqual(asked, 1)
        NotificationCenter.default.post(name: SettingsWindow.presentationRequest, object: "general")
        settle(hosting)
        XCTAssertEqual(asked, 1, "Another pane's presentation is not a reason to ask")
        NotificationCenter.default.post(name: SettingsWindow.presentationRequest, object: "passwords")
        settle(hosting)
        XCTAssertEqual(asked, 2, "Reopening Passwords on a retained view must ask again")
    }

}
