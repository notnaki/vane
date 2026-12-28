import AppKit
import WebKit
import Security
import XCTest
@testable import vane
@testable import VaneTools

private final class PasswordReadGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "worker entered")
    let release = DispatchSemaphore(value: 0)
    func wait() { entered.fulfill(); _ = release.wait(timeout: .now() + 3) }
}

@MainActor final class NativePageWorkTests: XCTestCase {
    private var nativeFixtureProfiles: Set<UUID> = []

    override func tearDown() async throws {
        try await releaseNativeFixtureProfiles()
    }

    private func releaseNativeFixtureProfiles() async throws {
        let profiles = nativeFixtureProfiles
        nativeFixtureProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(profiles)
    }

    func testCancelledSecretReadDoesNotPublishLateSecret() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.password = { _, _, _ in gate.wait(); return "late fixture secret" }
        let task = Task { try await reader.secret(.init(host: "worker.invalid", account: "fixture"), profileID: UUID()) }
        await fulfillment(of: [gate.entered], timeout: 2)
        task.cancel()
        gate.release.signal()
        do { _ = try await task.value; XCTFail("Cancelled read returned a secret") }
        catch is CancellationError { }
    }

    private func loadedTab(reader: Passwords.Reader, profile: UUID = UUID()) async throws -> Tab {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        nativeFixtureProfiles.insert(profile)
        let tab = Tab(profileID: profile)
        tab.passwordReader = reader
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://worker.invalid/")!),
            responseHTML: "<form><input autocomplete=username><input type=password></form>")
        let deadline = Date.now.addingTimeInterval(15)
        while tab.web.isLoading || tab.web.url == nil {
            if Date.now > deadline { tab.tearDown(); throw NSError(domain: "WorkerFixtureTimeout", code: 1) }
            try await Task.sleep(for: .milliseconds(20))
        }
        // The spy belongs to the isolated autofill world, so a secret handed to WebKit is
        // observable even if the original target became invalid and the script refused it.
        do {
            _ = try await script(tab.web, "window.__workerFills=0; window.__vaneFill=()=>{ window.__workerFills++; return true; }; 0")
            return tab
        } catch { tab.tearDown(); throw error }
    }

    private func script(_ web: WKWebView, _ source: String) async throws -> Int? {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(source, in: nil, in: Autofill.world) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value as? Int)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    func testNavigationDiscardsSecretBeforeItReachesWebKit() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return "fixture secret" }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.fill(.init(host: "worker.invalid", account: "ada"), target: "fixture")
        await fulfillment(of: [gate.entered], timeout: 2)
        tab.readingDocumentGeneration = UUID()
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        let fills = try await script(tab.web, "window.__workerFills")
        XCTAssertEqual(fills, 0)
    }

    func testExplicitChosenAccountSurvivesChooserBlurWhileReadingSecret() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return "fixture secret" }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.fillChosen(host: "worker.invalid", account: "ada", target: "fixture")
        await fulfillment(of: [gate.entered], timeout: 2)
        tab.closeChooser(.blur)
        gate.release.signal()
        let deadline = Date.now.addingTimeInterval(2)
        var fills = 0
        while fills == 0, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            fills = try await script(tab.web, "window.__workerFills") ?? 0
        }
        XCTAssertEqual(fills, 1)
    }

    func testChangingInputDiscardsSecretWithinSameDocument() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return "fixture secret" }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.fill(.init(host: "worker.invalid", account: "ada"), target: "fixture")
        await fulfillment(of: [gate.entered], timeout: 2)
        tab.closeChooser(.input)
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        let fills = try await script(tab.web, "window.__workerFills")
        XCTAssertEqual(fills, 0)
    }

    func testDismissalDiscardsMetadataBeforeItReopensChooser() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        reader.matches = { origin, _ in gate.wait(); return [.init(origin: origin, account: "ada")] }
        tab.passwordReader = reader
        tab.fillPassword(target: "fixture")
        await fulfillment(of: [gate.entered], timeout: 2)
        tab.closeChooser(.escape)
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        let fills = try await script(tab.web, "window.__workerFills")
        XCTAssertEqual(fills, 0)
        XCTAssertNil(tab.passwordChoice)
    }

    func testConfirmationWorkerKeepsDraftAndIgnoresDismissedOffer() async throws {
        TestEnvironment.prepare()
        let gate = PasswordReadGate(), tab = Tab(profileID: UUID())
        defer { tab.tearDown() }
        var reader = Passwords.Reader()
        reader.commit = { _, _, _, _, _ in
            XCTAssertFalse(Thread.isMainThread)
            gate.wait()
            return .saved
        }
        tab.passwordReader = reader
        let offer = PendingSave(host: "worker.invalid", account: "ada", password: "fixture")
        tab.pendingSave = offer
        tab.confirmSaveAsync()
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertEqual(tab.pendingSave?.id, offer.id)
        let newer = PendingSave(host: "worker.invalid", account: "bob", password: "new fixture")
        tab.pendingSave = newer
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(tab.pendingSave?.id, newer.id)
    }

    func testDelayedSubmittedSaveOfferSurvivesSameOriginRedirect() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return nil }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "submitted fixture", attempt: "one")
        await fulfillment(of: [gate.entered], timeout: 2)
        try await show("https://worker.invalid/account", in: tab)
        gate.release.signal()
        let deadline = Date.now.addingTimeInterval(3)
        while tab.pendingSave == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tab.pendingSave?.account, "ada")
        XCTAssertEqual(tab.pendingSave?.password, "submitted fixture")
        XCTAssertEqual(tab.pendingSave?.attempt, "one")
    }

    /// What a page the sign-in went to looks like, without a network.
    private func show(_ address: String, in tab: Tab) async throws {
        let url = URL(string: address)!, deadline = Date.now.addingTimeInterval(15)   // a busy Mac starts a page's process late
        // Owned, it would pass for a load the user asked Vane for.
        let web = tab.web as? LinkContextWebView
        web?.navigationOwner = nil
        tab.web.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<p>Signed in</p>")
        web?.navigationOwner = tab
        while tab.web.isLoading || tab.web.url != url {
            if Date.now > deadline { return XCTFail("\(address) did not load: at \(tab.web.url?.absoluteString ?? "nothing"), loading \(tab.web.isLoading)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testSaveOfferFollowsItsSignInToAnotherSite() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return nil }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        let site = PasswordOrigin(host: "worker.invalid")
        tab.offerSubmittedPassword(origin: site, account: "ada", password: "submitted fixture", attempt: "one")
        await fulfillment(of: [gate.entered], timeout: 2)
        // It lands on a page of another site before the Keychain answers.
        try await show("https://relay.invalid/", in: tab)
        gate.release.signal()
        let deadline = Date.now.addingTimeInterval(3)
        while tab.pendingSave == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let offer = try XCTUnwrap(tab.pendingSave)
        XCTAssertEqual(offer.origin, site, "for the site it was typed on")
        XCTAssertEqual(offer.page?.host, "relay.invalid")
        // That page sends itself on, then the user goes somewhere else.
        try await show("https://app.invalid/", in: tab)
        XCTAssertEqual(tab.pendingSave?.id, offer.id)
        XCTAssertEqual(tab.pendingSave?.page?.host, "app.invalid")
        tab.allowCertificateNavigation(to: URL(string: "https://elsewhere.invalid/"), byUser: true)
        try await show("https://elsewhere.invalid/", in: tab)
        XCTAssertNil(tab.pendingSave)
    }

    /// A sign-in that sends no form and goes straight on to another site, as Google's does: Vane
    /// hears of the button alone. Taken back, or followed by a page of the user's own choice, it
    /// never happened.
    func testAPressedSignInIsOfferedOnceItsPageGoesOnToAnotherSite() async throws {
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in nil }
        reader.revision = { _, _, _ in nil }
        for (after, offered) in [("", true), ("taken back", false), ("a link", false)] {
            let tab = try await loadedTab(reader: reader)
            defer { tab.tearDown() }
            let press = "window.webkit.messageHandlers.vanepw.postMessage({mainDocument:true,pressed:{account:'ada',password:'typed',signIn:true}});"
            let back = after == "taken back" ? "window.webkit.messageHandlers.vanepw.postMessage({pressed:null});" : ""
            _ = try await script(tab.web, press + back + " 0")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(tab.pendingSave, "nothing is offered before the page goes on")
            if after == "a link" { tab.allowCertificateNavigation(to: URL(string: "https://app.invalid/"), byUser: true, link: true) }
            try await show("https://app.invalid/", in: tab)
            let deadline = Date.now.addingTimeInterval(offered ? 3 : 0.2)
            while tab.pendingSave == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(tab.pendingSave?.origin, offered ? PasswordOrigin(host: "worker.invalid") : nil, after)
            XCTAssertEqual(tab.pendingSave?.page?.host, offered ? "app.invalid" : nil, after)
            XCTAssertEqual(tab.pendingSave?.account, offered ? "ada" : nil, after)
        }
    }

    func testACodeAfterASavedSignInIsNotOfferedAsAPassword() async throws {
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in "saved" }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.offerSubmittedPassword(origin: PasswordOrigin(host: "worker.invalid"), account: "ada", password: "saved", attempt: "one")
        try await show("https://worker.invalid/code", in: tab)
        XCTAssertNil(tab.pendingSave, "nothing changed")
        _ = try await script(tab.web, "window.webkit.messageHandlers.vanepw.postMessage({mainDocument:true,pressed:{account:'',password:'123456',named:false,signIn:true}}); 0")
        try await Task.sleep(for: .milliseconds(100))
        try await show("https://app.invalid/", in: tab)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(tab.pendingSave)
    }

    func testAPopUpThatClosesItselfLeavesItsOfferWithItsOpener() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return nil }
        reader.revision = { _, _, _ in nil }
        let opener = try await loadedTab(reader: reader)
        let popup = try await loadedTab(reader: reader, profile: opener.profileID)
        defer { opener.tearDown(); popup.tearDown() }
        try await show("https://shop.invalid/", in: opener)
        popup.extensionParent = opener
        var closed = false
        popup.onClose = { closed = true }
        popup.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "submitted fixture", attempt: "one")
        await fulfillment(of: [gate.entered], timeout: 2)
        popup.webViewDidClose(popup.web)
        XCTAssertFalse(closed, "the Keychain has not answered")
        gate.release.signal()
        let deadline = Date.now.addingTimeInterval(3)
        while !closed, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(closed)
        XCTAssertEqual(opener.pendingSave?.host, "worker.invalid")
        XCTAssertEqual(opener.pendingSave?.page?.host, "shop.invalid")
    }

    func testCrossOriginNavigationPermanentlyRevokesDelayedSubmission() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return nil }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "submitted fixture", attempt: "one")
        await fulfillment(of: [gate.entered], timeout: 2)
        try await show("https://worker.invalid/account", in: tab)
        // Even returning to the original origin before the service responds must not
        // restore authorization revoked by the user following a link in between.
        tab.allowCertificateNavigation(to: URL(string: "https://other.invalid/"), byUser: true, link: true)
        tab.allowCertificateNavigation(to: URL(string: "https://worker.invalid/account"), byUser: true, link: true)
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(tab.pendingSave)
    }

    func testRejectedDelayedSubmissionDoesNotBecomeSaveOffer() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in gate.wait(); return nil }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "submitted fixture", attempt: "rejected")
        await fulfillment(of: [gate.entered], timeout: 2)
        _ = try await script(tab.web, "window.webkit.messageHandlers.vanepw.postMessage({rejectedAttempt:'rejected'}); 0")
        try await Task.sleep(for: .milliseconds(30))
        gate.release.signal()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(tab.pendingSave)
    }

    /// "Wrong password", with the form again: the saved one is not offered away. A changed
    /// password whose site then asks to sign in with it is.
    func testASignInThatIsAskedForAgainDoesNotOfferToReplaceTheSavedPassword() async throws {
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in "saved" }
        reader.revision = { _, _, _ in nil }
        for signIn in [true, false] {
            let tab = try await loadedTab(reader: reader)
            defer { tab.tearDown() }
            tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "mistyped",
                                       attempt: "one", signIn: signIn)
            let deadline = Date.now.addingTimeInterval(3)
            while tab.pendingSave == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(tab.pendingSave?.update, true)
            XCTAssertEqual(tab.pendingSave?.refused, false)
            try await show("https://worker.invalid/login", in: tab)
            _ = try await script(tab.web, "window.webkit.messageHandlers.vanepw.postMessage({ready:true,mainDocument:true,target:'a:password:b'}); 0")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(tab.pendingSave?.refused, signIn)
            XCTAssertEqual(tab.pendingSave?.account, "ada", "still who a try without a name is for")
        }
    }

    /// A masked code asked for after the sign-in is neither the password asked for again nor a new
    /// one. A field of the password's own name, such as a bank's PIN, is.
    func testACodeAfterASignInLeavesTheOfferToUpdateAlone() async throws {
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, _, _ in "saved" }
        reader.revision = { _, _, _ in nil }
        for (sent, field, again) in [("pin", "code", false), ("pin", "pin", true), ("#", "#", true), ("pin", "#", false)] {
            let tab = try await loadedTab(reader: reader)
            defer { tab.tearDown() }
            func post(_ body: String) async throws {
                _ = try await script(tab.web, "window.webkit.messageHandlers.vanepw.postMessage({mainDocument:true,named:false,\(body)}); 0")
                try await Task.sleep(for: .milliseconds(150))
            }
            try await post("account:'ada',password:'changed',attempt:'one',signIn:true,field:'\(sent)'")
            XCTAssertEqual(tab.pendingSave?.password, "changed")
            try await show("https://worker.invalid/next", in: tab)
            try await post("ready:true,target:'a:password:b',field:'\(field)'")
            XCTAssertEqual(tab.pendingSave?.refused, again, field)
            try await post("account:'',password:'123456',attempt:'two',signIn:true,field:'\(field)'")
            XCTAssertEqual(tab.pendingSave?.password, again ? "123456" : "changed", field)
            // A form that sets a new one is no code, whatever it is called.
            try await post("account:'ada',password:'654321',attempt:'three',field:'New PIN'")
            XCTAssertEqual(tab.pendingSave?.password, "654321", field)
        }
    }

    func testNewerSubmissionWinsWhileOldReadWaits() async throws {
        let gate = PasswordReadGate()
        var reader = Passwords.Reader()
        reader.matches = { _, _ in [] }
        reader.password = { _, account, _ in if account == "ada" { gate.wait() }; return nil }
        reader.revision = { _, _, _ in nil }
        let tab = try await loadedTab(reader: reader)
        defer { tab.tearDown() }
        tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "ada", password: "older fixture", attempt: "one")
        await fulfillment(of: [gate.entered], timeout: 2)
        tab.offerSubmittedPassword(origin: .init(host: "worker.invalid"), account: "bob", password: "newer fixture", attempt: "two")
        gate.release.signal()
        let deadline = Date.now.addingTimeInterval(2)
        while tab.pendingSave?.account != "bob", Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tab.pendingSave?.account, "bob")
        XCTAssertEqual(tab.pendingSave?.attempt, "two")
    }

    func testViewSourceEscapesMarkupAndPreservesUnicode() throws {
        let html = try ViewSourcePage.build("<script>é & 👩🏽‍💻</script>")
        XCTAssertTrue(html.contains("&lt;script&gt;é &amp; 👩🏽‍💻&lt;/script&gt;"))
        XCTAssertFalse(html.contains("<script>"))
    }

    func testViewSourceRejectsOversizedInputBeforeEscaping() {
        XCTAssertThrowsError(try ViewSourcePage.build(String(repeating: "&", count: ViewSourcePage.maximumBytes + 1)))
        // Renderer UTF-16 length can fit while native UTF-8 is too large.
        XCTAssertThrowsError(try ViewSourcePage.build(String(repeating: "界", count: ViewSourcePage.maximumBytes / 3 + 1)))
    }
}
