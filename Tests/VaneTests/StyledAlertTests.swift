import AppKit
import SwiftUI
import XCTest
@testable import vane

/// Lays out the rare screens that moved to `StyledAlert`, without a window: each card must
/// have a real size, and the backup card keeps a bad password on screen. Set
/// VANE_ALERT_SNAPSHOTS to a folder to also write light and dark PNGs for visual review.
@MainActor final class StyledAlertTests: XCTestCase {
    override func setUp() {
        TestEnvironment.prepare()
    }

    override func tearDown() {
        StyledAlert.testResponder = nil
    }

    /// Calls a screen that runs its card modally and returns what it showed.
    private func capture(answer: NSApplication.ModalResponse = .cancel,
                         _ before: ((StyledAlert) -> Void)? = nil, _ run: () -> Void) -> StyledAlert? {
        var shown: StyledAlert?
        StyledAlert.testResponder = { alert in
            before?(alert)
            shown = alert
            return answer
        }
        run()
        StyledAlert.testResponder = nil
        return shown
    }

    private func screens() throws -> [(String, StyledAlert)] {
        var out: [(String, StyledAlert)] = []

        var review = ExtensionConsent.Review(
            name: "Bitwarden Password Manager",
            requested: ExtensionAccess(permissions: ["tabs", "storage", "webRequest", "nativeMessaging"],
                                       sites: ["<all_urls>"]),
            previous: nil, installing: true)
        review.limitations = ["nativeMessaging: \(ExtensionDiagnostics.notProvided)desktop app integration."]
        review.verifiedSigner = "Verified download from the Chrome Web Store."
        out.append(("extension-review", ExtensionConsent.makePrompt(review)))
        out.append(("extension-more-access", ExtensionHost.accessAlert("Bitwarden", ["tabs", "https://example.com/*"])))
        out.append(("extension-native-messaging",
                    ExtensionConsent.makeNativeMessagingErrorPrompt(.init(name: "1Password"))))

        // The real screens, answered with Cancel / Go Back so nothing is exported or erased.
        let backup = try XCTUnwrap(capture(answer: .alertThirdButtonReturn, { alert in
            // Encrypt with an empty password: the card must stay open and say why.
            XCTAssertEqual(alert.shouldClose?(.alertFirstButtonReturn), false)
        }) { _ = BackupPasswordPrompt.export() })
        out.append(("backup-export", backup))
        out.append(("backup-unlock", try XCTUnwrap(capture { _ = BackupPasswordPrompt.unlock(message: nil) })))
        out.append(("erase-everything", try XCTUnwrap(capture(answer: .alertSecondButtonReturn) { EraseEverything.ask() })))
        out.append(("https-load-insecurely", try XCTUnwrap(capture(answer: .alertFirstButtonReturn) {
            _ = HTTPSOnly.confirmAndRemember(URL(string: "http://neverssl.com/")!, profileID: UUID())
        })))

        // Built inline in their import flows; same title, text and rows as there.
        var sidebar = ArcSidebar()
        sidebar.spaces = (0..<3).map {
            ArcSpace(id: String($0), title: "Space \($0)", profileDirectory: "Default", themeHex: nil, pinned: [], today: [])
        }
        let arc = StyledAlert()
        arc.symbol = "square.and.arrow.down"
        arc.messageText = "Import from Arc"
        arc.informativeText = "Vane found this in Arc:"
        let scan = ArcImport.Scan(root: URL(fileURLWithPath: "/fixture"), sidebar: sidebar, profiles: [])
        arc.accessory = AnyView(VStack(alignment: .leading, spacing: 10) {
            StyledAlertRows(rows: ArcImport.summaryRows(scan))
            StyledAlertRows(rows: ArcImport.reassurance)
        })
        arc.addButton(withTitle: "Import"); arc.addButton(withTitle: "Cancel")
        out.append(("arc-import", arc))

        let result = StyledAlert()
        result.symbol = "square.and.arrow.down"
        result.messageText = "Imported from Chrome"
        var cookies = ChromiumCookies.Report(); cookies.imported = 412; cookies.skipped = 9
        result.accessory = AnyView(StyledAlertRows(rows: BrowserImport.resultRows(
            .init(history: 85_668, bookmarks: 214, sessions: cookies), includeSessions: true)))
        result.addButton(withTitle: "OK")
        out.append(("browser-import-result", result))
        return out
    }

    func testRareScreensLayOutAsCards() throws {
        let folder = ProcessInfo.processInfo.environment["VANE_ALERT_SNAPSHOTS"]
        for (name, alert) in try screens() {
            for dark in folder == nil ? [false] : [false, true] {
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                let host = NSHostingView(rootView: alert.content { _ in }
                    .background(Color(nsColor: .windowBackgroundColor)))
                host.appearance = appearance
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.bounds.width, 300, name)
                XCTAssertGreaterThan(host.bounds.height, 80, name)
                guard let folder else { continue }
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
