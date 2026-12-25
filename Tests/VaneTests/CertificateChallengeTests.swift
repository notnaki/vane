import AppKit
import Security
import WebKit
import XCTest
@testable import vane
@testable import VaneTools

/// Only the network challenge is supplied by the fixture. The trust evaluation,
/// navigation delegate, window sheet and rejection all run through production code.
@MainActor final class CertificateChallengeTests: XCTestCase {
    private final class TrustSpace: URLProtectionSpace, @unchecked Sendable {
        let trust: SecTrust
        override var serverTrust: SecTrust? { trust }
        override func copy(with zone: NSZone? = nil) -> Any { self }

        init(host: String, port: Int, trust: SecTrust) {
            self.trust = trust
            super.init(host: host, port: port, protocol: "https", realm: nil,
                       authenticationMethod: NSURLAuthenticationMethodServerTrust)
        }

        required init?(coder: NSCoder) { fatalError("Not used by this fixture") }
    }

    private final class Sender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    private func selfSignedTrust(host: String) throws -> SecTrust {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pem = directory.appendingPathComponent("cert.pem")
        let der = directory.appendingPathComponent("cert.der")
        for arguments in [
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=certificate-fixture.invalid", "-keyout",
             directory.appendingPathComponent("key.pem").path, "-out", pem.path],
            ["x509", "-in", pem.path, "-outform", "der", "-out", der.path]
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, Data(contentsOf: der) as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, host as CFString),
                                                    &trust), errSecSuccess)
        return try XCTUnwrap(trust)
    }

    private func challenge(navigation: String?, host: String, port: Int = 443,
                           startsProvisional: Bool = true, expectsPrompt: Bool) async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        tab.web.navigationDelegate = nil
        let load = try XCTUnwrap(tab.web.loadHTMLString("certificate fixture", baseURL: nil))
        tab.allowCertificateNavigation(to: navigation.flatMap(URL.init(string:)))
        if startsProvisional && navigation != nil {
            tab.webView(tab.web, didStartProvisionalNavigation: load)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.orderFront(nil)
        defer { tab.tearDown(); window.close() }

        let space = TrustSpace(host: host, port: port, trust: try selfSignedTrust(host: host))
        let request = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
            previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
        var result: (URLSession.AuthChallengeDisposition, URLCredential?)?
        let task = Task { result = await tab.webView(tab.web, respondTo: request) }
        let deadline = Date.now.addingTimeInterval(10)
        while result == nil && window.attachedSheet == nil && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let prompted = window.attachedSheet != nil
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
        // Invalid connections must finish rejected, even when there was no sheet.
        if result == nil && !prompted { task.cancel(); CertificateTrust.navigationStarted(in: tab) }
        await task.value
        XCTAssertEqual(prompted, expectsPrompt)
        XCTAssertEqual(result?.0, .cancelAuthenticationChallenge)
        XCTAssertNil(result?.1)
    }

    /// A server may ask for a client certificate and not need one. Without any on this Mac the
    /// page loads anyway, instead of a cancelled load and a blank tab.
    func testAServerAskingForACertificateThisMacDoesNotHaveStillLoads() async throws {
        TestEnvironment.prepare()
        let tab = Tab(isPrivate: true, profileID: UUID())
        defer { tab.tearDown() }
        let space = URLProtectionSpace(host: "example.com", port: 443, protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodClientCertificate)
        let request = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
            previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
        tab.web.navigationDelegate = nil
        let load = try XCTUnwrap(tab.web.loadHTMLString("certificate fixture", baseURL: nil))
        // The page itself is looked up. Something it loads from elsewhere is answered without that.
        for (page, expected) in [("https://example.com/", 1), ("https://other.example/", 0)] {
            tab.allowCertificateNavigation(to: URL(string: page))
            tab.webView(tab.web, didStartProvisionalNavigation: load)
            var lookups = 0
            let result = await CertificateChallenges.handle(challenge: request, tab: tab, web: tab.web,
                                                            clientIdentities: { _ in lookups += 1; return [] })
            XCTAssertEqual(result.0, .useCredential)
            XCTAssertNil(result.1)
            XCTAssertEqual(lookups, expected, page)
        }
    }

    /// A page re-requesting a 401 on a timer, or navigating there again itself, must not
    /// bring the window's sign-in sheet straight back after Cancel; your next click may.
    func testCancelledSignInDoesNotReturnUntilTheNextNavigation() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        tab.web.navigationDelegate = nil
        let load = try XCTUnwrap(tab.web.loadHTMLString("login fixture", baseURL: nil))
        tab.allowCertificateNavigation(to: URL(string: "https://example.com/app"))
        tab.webView(tab.web, didStartProvisionalNavigation: load)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.orderFront(nil)
        defer { tab.tearDown(); window.close() }

        func ask(answer: NSApplication.ModalResponse?) async throws -> Bool {
            let space = URLProtectionSpace(host: "example.com", port: 443, protocol: "https", realm: "Intranet",
                                           authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            let request = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
            var result: (URLSession.AuthChallengeDisposition, URLCredential?)?
            let task = Task { result = await tab.webView(tab.web, respondTo: request) }
            let deadline = Date.now.addingTimeInterval(10)
            while result == nil && window.attachedSheet == nil && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let prompted = window.attachedSheet != nil
            if let sheet = window.attachedSheet, let answer { window.endSheet(sheet, returnCode: answer) }
            await task.value
            // Without a login the page's own 401 shows; cancelling would leave a blank tab.
            XCTAssertEqual(result?.0, .useCredential)
            XCTAssertNil(result?.1)
            return prompted
        }
        let first = try await ask(answer: .alertSecondButtonReturn)
        XCTAssertTrue(first)
        let again = try await ask(answer: nil)
        XCTAssertFalse(again, "Cancelled: the same server can't ask again on this page")
        CertificateTrust.navigationStarted(in: tab)
        tab.allowCertificateNavigation(to: URL(string: "https://example.com/app"))
        tab.webView(tab.web, didStartProvisionalNavigation: load)
        let pageNavigated = try await ask(answer: nil)
        XCTAssertFalse(pageNavigated, "A page navigating there again itself gets no sheet")
        let saved = AutoDownloads.lastInput
        defer { AutoDownloads.lastInput = saved }
        AutoDownloads.lastInput = saved + 1          // the user clicks or types
        let afterInput = try await ask(answer: .alertSecondButtonReturn)
        XCTAssertTrue(afterInput, "Your next click or key press may ask again")
    }

    func testInvalidSentryConnectionIsRejectedWithoutSheetDuringNavigation() async throws {
        try await challenge(navigation: "https://app.kognity.com/study",
                            host: "o4506983207337984.ingest.us.sentry.io", expectsPrompt: false)
    }

    func testInvalidBackgroundConnectionAfterCommitIsRejectedWithoutSheet() async throws {
        try await challenge(navigation: nil, host: "example.com", expectsPrompt: false)
    }

    func testDirectInvalidPageStillOffersCertificateWarning() async throws {
        try await challenge(navigation: "https://example.com:8443/study", host: "example.com",
                            port: 8443, expectsPrompt: true)
    }

    func testSameDocumentPolicyCannotEnableBackgroundCertificateSheet() async throws {
        try await challenge(navigation: "https://example.com/study#section", host: "example.com",
                            startsProvisional: false, expectsPrompt: false)
    }

    func testCanceledOlderNavigationCannotEraseNewCertificateDestination() throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        defer { tab.tearDown() }
        // Obtain real navigation identities without delivering asynchronous callbacks.
        tab.web.navigationDelegate = nil
        let first = try XCTUnwrap(tab.web.loadHTMLString("first", baseURL: nil))
        let second = try XCTUnwrap(tab.web.loadHTMLString("second", baseURL: nil))
        let destination = URL(string: "https://example.com:8443/study")!

        tab.allowCertificateNavigation(to: URL(string: "https://old.example"))
        tab.webView(tab.web, didStartProvisionalNavigation: first)
        tab.allowCertificateNavigation(to: destination)
        tab.webView(tab.web, didFailProvisionalNavigation: first,
                    withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        tab.webView(tab.web, didStartProvisionalNavigation: second)
        XCTAssertEqual(tab.certificateNavigationURL, destination)
        XCTAssertTrue(CertificateTrust.shouldPrompt(host: "example.com", port: 8443,
                                                    navigationURL: tab.certificateNavigationURL))

        tab.webView(tab.web, didCommit: first)
        XCTAssertEqual(tab.certificateNavigationURL, destination, "An older commit cannot clear the new target")
        tab.webView(tab.web, didCommit: second)
        XCTAssertNil(tab.certificateNavigationURL, "Background challenges cannot prompt after commit")
    }

    func testRedirectPolicyRestoresIdentityForMatchingCompletion() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        defer { tab.tearDown() }
        tab.web.navigationDelegate = nil
        let destination = URL(string: "https://redirect.example/study")!
        let navigation = try XCTUnwrap(tab.web.loadHTMLString("redirect target", baseURL: destination))
        let deadline = Date.now.addingTimeInterval(10)
        while tab.web.url != destination && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tab.web.url, destination)
        tab.allowCertificateNavigation(to: URL(string: "https://old.example"))
        tab.webView(tab.web, didStartProvisionalNavigation: navigation)
        tab.allowCertificateNavigation(to: destination)
        tab.webView(tab.web, didReceiveServerRedirectForProvisionalNavigation: navigation)
        XCTAssertEqual(tab.certificateNavigationURL, destination)
        tab.webView(tab.web, didCommit: navigation)
        XCTAssertNil(tab.certificateNavigationURL)
    }
}
