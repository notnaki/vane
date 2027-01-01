import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneTools

@MainActor final class PageDialogsTests: XCTestCase {
    private var tab: Tab!
    private var window: NSWindow!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        tab = Tab(isPrivate: true)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.makeKeyAndOrderFront(nil)
        tab.web.loadHTMLString("<title>Dialog fixture</title>", baseURL: URL(string: "https://dialog.example"))
        try await wait { self.tab.web.title == "Dialog fixture" && !self.tab.web.isLoading }
    }

    override func tearDown() async throws {
        PageDialogs.cancel(tabID: tab.id)
        tab.tearDown()
        window.close()
        tab = nil; window = nil
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the dialog fixture", file: file, line: line)
        if !condition() { throw NSError(domain: "DialogFixtureTimeout", code: 1) }
    }

    /// Runs script that opens a dialog, and hands back its sheet with the script's result pending.
    private func open(_ script: String) async throws -> (NSWindow, Task<String?, Error>) {
        let web = tab.web
        let result = Task { @MainActor in try await web.evaluateJavaScript("String(\(script))") as? String }
        try await wait { self.window.attachedSheet != nil }
        return (try XCTUnwrap(window.attachedSheet), result)
    }

    private func card(_ sheet: NSWindow) throws -> StyledAlert {
        try XCTUnwrap((sheet as? StyledAlert.Panel)?.alert)
    }

    /// What the card shows as text: its title and the page's message.
    private func labels(_ sheet: NSWindow) throws -> [String] {
        let card = try card(sheet)
        return [card.messageText, card.informativeText]
    }

    private func press(_ title: String, in sheet: NSWindow) throws {
        XCTAssertTrue(try card(sheet).press(title), "No enabled “\(title)” button")
    }

    private func checkbox(in sheet: NSWindow) -> NSButton? {
        guard let card = try? card(sheet), card.showsSuppressionButton,
              let box = card.suppressionButton, box.title.hasPrefix("Don’t let this site") else { return nil }
        return box
    }

    func testConfirmReportsTheButtonChosenAndNamesTheSite() async throws {
        var (sheet, result) = try await open("confirm('Delete revision?')")
        let labels = try labels(sheet)
        XCTAssertTrue(labels.contains("dialog.example says"))
        XCTAssertTrue(labels.contains("Delete revision?"))
        SitePermissionPrompt.uncoveredAt = nil
        try press("OK", in: sheet)
        let accepted = try await result.value
        XCTAssertEqual(accepted, "true")
        XCTAssertNotNil(SitePermissionPrompt.uncoveredAt, "a question the dialog was over waits again")

        (sheet, result) = try await open("confirm('Delete revision?')")
        try press("Cancel", in: sheet)
        let refused = try await result.value
        XCTAssertEqual(refused, "false")
        try await wait { self.window.attachedSheet == nil }
    }

    /// Answered "no" unseen before: a page asking "Delete?" behind a certificate question got Cancel.
    func testADialogBehindAnotherQuestionWaitsItsTurn() async throws {
        let other = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        window.beginSheet(other) { _ in }
        try await wait { self.window.attachedSheet === other }
        let web = tab.web
        let result = Task { @MainActor in try await web.evaluateJavaScript("String(confirm('Delete revision?'))") as? String }
        try await wait { PageDialogSheets.question(tabID: self.tab.id)?.waits == true }
        XCTAssertEqual(PageDialogSheets.question(tabID: tab.id)?.title, "Delete revision?")
        window.endSheet(other)
        try await wait { self.window.attachedSheet is StyledAlert.Panel }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(PageDialogSheets.question(tabID: tab.id)?.buttons, ["OK", "Cancel"])
        // It came up by itself, so a click meant for the question before it doesn't answer it.
        try await wait { (try? self.card(sheet).buttons[0].isEnabled) == true }
        try press("OK", in: sheet)
        let accepted = try await result.value
        XCTAssertEqual(accepted, "true")
    }

    func testAPromptsTextIsCutToWhatFitsAField() async throws {
        let (sheet, result) = try await open("prompt('Name?', 'a' + '\\u0301'.repeat(50000))?.length")
        try press("OK", in: sheet)
        let length = try await result.value
        XCTAssertEqual(length, "2000")
        XCTAssertEqual(PageDialogs.clipped("a" + String(repeating: "\u{301}", count: 50_000)).unicodeScalars.count, 1025)
    }

    func testHiddenTabGetsAnAnswerWithoutASheet() async throws {
        tab.web.isHidden = true
        let answer = try await tab.web.evaluateJavaScript("confirm('Hidden')")
        XCTAssertEqual(answer as? Bool, false)
        XCTAssertNil(window.attachedSheet)
    }

    func testCancellingEndsTheSheetAndResolvesThePageOnce() async throws {
        let (_, result) = try await open("confirm('Navigating')")
        PageDialogs.cancel(tabID: tab.id)
        PageDialogs.cancel(tabID: tab.id)
        let answer = try await result.value
        XCTAssertEqual(answer, "false")
        try await wait { self.window.attachedSheet == nil }
    }

    func testRepeatedDialogsCanBeSilencedForTheSite() async throws {
        var (sheet, result) = try await open("alert('First')")
        XCTAssertNil(checkbox(in: sheet))
        try press("OK", in: sheet)
        _ = try await result.value
        try await wait { self.window.attachedSheet == nil }

        (sheet, result) = try await open("alert('Second')")
        try XCTUnwrap(checkbox(in: sheet)).performClick(nil)
        try press("OK", in: sheet)
        _ = try await result.value
        try await wait { self.window.attachedSheet == nil }

        let silenced = try await tab.web.evaluateJavaScript("confirm('Third')")
        XCTAssertEqual(silenced as? Bool, false)
        XCTAssertNil(window.attachedSheet)
    }

    func testLeavingAPageThatObjectsAsksOverItsWindow() async throws {
        _ = try await tab.web.evaluateJavaScript("window.onbeforeunload = e => e.preventDefault(); 1")
        tab.touched = true
        _ = try? await tab.web.evaluateJavaScript("setTimeout(() => location.href = 'about:blank')")
        try await wait { self.window.attachedSheet != nil }
        var sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(try labels(sheet), ["Leave this page?", "Changes you made on “Dialog fixture” may not be saved."])
        XCTAssertEqual(try card(sheet).buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
        try press("Stay", in: sheet)
        try await wait { self.window.attachedSheet == nil }
        XCTAssertEqual(tab.web.title, "Dialog fixture")

        _ = try? await tab.web.evaluateJavaScript("setTimeout(() => location.href = 'about:blank')")
        try await wait { self.window.attachedSheet != nil }
        sheet = try XCTUnwrap(window.attachedSheet)
        try await wait { (try? self.card(sheet).buttons[0].isEnabled) == true }
        try press("Leave", in: sheet)
        try await wait { self.tab.web.url?.absoluteString == "about:blank" }
    }

    func testAPageThatMovesOnDoesNotAnswerTheQuestionAboutClosingIt() async throws {
        let store = TabStore(isPrivate: true, session: [])
        store.tabs = [tab]
        store.current = tab.id
        store.window = window
        defer { store.tabs = []; TabStore.all.removeAll { $0 === store } }
        var answers: [Bool] = []
        PageDialogSheets.askToLeave(tab, names: ["Dialog fixture"], navigating: false) { answers.append($0) }
        try await wait { self.window.attachedSheet != nil }
        _ = try? await tab.web.evaluateJavaScript("setTimeout(() => location.href = 'about:blank')")
        try await wait { self.tab.web.url?.absoluteString == "about:blank" && !self.tab.web.isLoading }
        XCTAssertEqual(answers, [])
        try press("Leave", in: try XCTUnwrap(window.attachedSheet))
        try await wait { answers == [true] }
    }

    func testSuppressionIsOfferedOnlyForQuickRepeatsOfTheSameSite() {
        var policy = PageDialogPolicy()
        let start = ContinuousClock.now
        XCTAssertFalse(policy.offersSuppression("a.example", now: start))
        policy.dismissed("a.example", suppress: false, now: start)
        XCTAssertTrue(policy.offersSuppression("a.example", now: start + .seconds(1)))
        XCTAssertFalse(policy.offersSuppression("a.example", now: start + .seconds(60)))
        XCTAssertFalse(policy.offersSuppression("b.example", now: start + .seconds(1)))
    }

}
