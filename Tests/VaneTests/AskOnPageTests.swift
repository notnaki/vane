import AppKit
import CoreText
import SwiftUI
import XCTest
@testable import vane
@testable import VaneAI

@MainActor final class AskOnPageTests: XCTestCase {
    override func tearDown() async throws {
        UserDefaults.vane.removeObject(forKey: "appleAI")
        BrowserAI.save(AIConnections())
    }

    func testClosingTheBarEndsAskModeAndClearsTheConversation() {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store } }
        let session = Find.session(for: store)
        store.findOpen = true
        session.asking = true
        session.ask.turns = [.init(question: "Q", answer: "A", pending: false)]
        store.findOpen = false
        XCTAssertFalse(session.asking)
        XCTAssertTrue(session.ask.turns.isEmpty)
    }

    func testSwitchingTabsMidAnswerClearsTheConversation() {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs) }
        let first = store.newBlankTab(focus: true)
        let second = store.newBlankTab(focus: false)
        store.current = first.id
        let session = Find.session(for: store)
        store.findOpen = true
        session.asking = true
        session.ask.turns = [.init(question: "Q", answer: "Partial")]
        XCTAssertTrue(session.ask.busy)
        store.current = second.id
        XCTAssertTrue(session.ask.turns.isEmpty)
        XCTAssertFalse(session.ask.busy)
        XCTAssertTrue(session.asking, "the bar stays in Ask mode for the new tab")

        store.openFind()
        XCTAssertFalse(session.asking, "⌘F goes back to find")
    }

    func testAQuestionAboutAJapanesePageFitsTheOnDeviceModel() {
        let page = String(repeating: "日本の首都は東京です。", count: 1_000)
        let history = [(question: "首都は?", answer: page), (question: "人口は?", answer: page)]
        for earlier in [[], history] {
            let asked = AppleAI.askPrompt(page: page, question: "首都は?", history: earlier, onDevice: true)
            XCTAssertLessThan(asked.count, 3_300)
            XCTAssertTrue(asked.contains("in at most 150 words"))
        }
        XCTAssertGreaterThan(AppleAI.askPrompt(page: page, question: "首都は?", history: []).count, 8_000, "a cloud model has the room")
        XCTAssertEqual(AppleAI.deviceBudget(for: String(repeating: "word ", count: 5_000)), AppleAI.inputBudget)
        XCTAssertEqual(AppleAI.deviceBudget(for: ""), AppleAI.inputBudget)
    }

    func testAPDFIsReadFromItsFile() throws {
        let file = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let consumer = try XCTUnwrap(CGDataConsumer(data: file as CFMutableData))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for words in ["Revenue grew by a third", "Costs fell by half"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 20, y: 100)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: words, attributes: [.font: NSFont.systemFont(ofSize: 14)])), context)
            context.endPDFPage()
        }
        context.closePDF()
        let text = try XCTUnwrap(AskOnPage.pdfText(file as Data))
        XCTAssertTrue(text.contains("Revenue grew by a third") && text.contains("Costs fell by half"), text)
        XCTAssertNil(AskOnPage.pdfText(Data("<!doctype html><p>A page".utf8)))
    }

    func testAskNeedsAPageAndANewDocumentEndsTheConversation() {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs) }
        let tab = store.newBlankTab(focus: true)
        let ask = Find.session(for: store).ask
        XCTAssertNil(tab.existingWeb)
        XCTAssertFalse(ask.ask("Q", in: tab), "no page: the question stays with the caller")
        _ = tab.web
        XCTAssertTrue(ask.ask("Q", in: tab))
        XCTAssertEqual(ask.turns.count, 1)
        // A second window asking about the same shared tab gets its own hook.
        let other = AskOnPage()
        XCTAssertTrue(other.ask("Q2", in: tab))
        XCTAssertEqual(tab.documentCommitHooks.count, 2)
        for hook in Array(tab.documentCommitHooks.values) { hook() }
        XCTAssertTrue(ask.turns.isEmpty, "a committed document is a different page")
        XCTAssertTrue(other.turns.isEmpty)
        XCTAssertTrue(tab.documentCommitHooks.isEmpty)
    }
}
