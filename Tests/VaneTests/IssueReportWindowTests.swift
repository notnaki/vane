import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneWindows

@MainActor final class IssueReportWindowTests: XCTestCase {
    private var fixtureProfiles = Set<UUID>()

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        IssueReportWindow.close()
    }

    override func tearDown() async throws {
        IssueReportWindow.close()
        try await NativeFixtureProfileCleanup.release(fixtureProfiles)
        fixtureProfiles.removeAll()
    }

    private func publicTab() -> Tab {
        let profileID = UUID()
        fixtureProfiles.insert(profileID)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return Tab(popup: configuration, isPrivate: false, profileID: profileID)
    }

    func testRepeatedPresentationKeepsDraftButReopeningResetsConsentAndSnapshot() throws {
        IssueReportWindow.show(in: nil)
        let window = try XCTUnwrap(IssueReportWindow.window)
        let session = try XCTUnwrap(IssueReportWindow.session)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(session.draft.includeLogs)
        session.draft.title = "Keep this draft"
        session.draft.details = "Description"
        session.draft.includeLogs = true
        IssueReportWindow.show(in: nil)
        XCTAssertTrue(IssueReportWindow.window === window)
        XCTAssertEqual(IssueReportWindow.session?.draft.title, "Keep this draft")
        XCTAssertTrue(IssueReportWindow.session?.draft.includeLogs == true)
        window.orderOut(nil)
        IssueReportWindow.show(in: nil)
        XCTAssertTrue(IssueReportWindow.window === window, "A hidden draft must be brought back, not replaced")
        XCTAssertTrue(IssueReportWindow.session === session)
        IssueReportWindow.close()
        XCTAssertFalse(window.isVisible)
        IssueReportWindow.show(in: nil)
        let reopened = try XCTUnwrap(IssueReportWindow.session)
        XCTAssertFalse(reopened === session)
        XCTAssertEqual(reopened.draft.title, "")
        XCTAssertFalse(reopened.draft.includeLogs)
        XCTAssertGreaterThanOrEqual(reopened.draft.snapshot.capturedAt, session.draft.snapshot.capturedAt)
    }

    func testCopyAndOpenUseTheReviewedTextAndReportOpenFailure() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var opened: [URL] = []
        let session = IssueReportSession(snapshot: DiagnosticLog().snapshot(), openURL: { url in
            opened.append(url)
            return false
        })
        session.draft.title = "A failure"
        session.draft.details = "Steps and expected behavior"
        XCTAssertTrue(session.copy(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), session.draft.markdown)
        session.openGitHub(pasteboard: pasteboard)
        XCTAssertEqual(opened, [session.draft.handoff.url])
        XCTAssertTrue(session.isError)
        XCTAssertTrue(session.status.contains("Could not open GitHub"))
    }

    func testOversizeActionCopiesFullReportBeforeOpening() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var bodyAtOpen: String?
        let session = IssueReportSession(snapshot: DiagnosticLog().snapshot(), openURL: { _ in
            bodyAtOpen = pasteboard.string(forType: .string)
            return true
        })
        session.draft.title = "Long report"
        session.draft.details = String(repeating: "A detailed reproduction\n", count: 2_000)
        session.openGitHub(pasteboard: pasteboard)
        XCTAssertEqual(bodyAtOpen, session.draft.markdown)
        XCTAssertFalse(session.isError)
        XCTAssertTrue(session.status.contains("Command-V"))
    }

    func testWebContentTerminationInstrumentationExcludesPrivateTabs() {
        // Exercise the actual delegate entry point for public and private tabs.
        let marker = Date.now
        let publicTab = publicTab()
        let privateTab = Tab(isPrivate: true)
        defer { publicTab.tearDown(); privateTab.tearDown() }
        for tab in [publicTab, privateTab] {
            let web = tab.web
            tab.webViewWebContentProcessDidTerminate(web)
        }
        let events = DiagnosticLog.shared.snapshot().events.filter { $0.timestamp >= marker }
        XCTAssertEqual(events.filter { $0.kind == .webContentTerminated }.count, 1)
    }

}
