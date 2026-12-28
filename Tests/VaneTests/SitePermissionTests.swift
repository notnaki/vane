import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import vane

@MainActor final class SitePermissionTests: XCTestCase {
    private var profile = UUID()
    private var tabs: [UUID] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
    }

    override func tearDown() async throws {
        for id in tabs { SitePermissions.endDocument(tabID: id) }
        SitePermissions.resetAll(profileID: profile)
        for window in windows { window.close() }
        tabs = []; windows = []
    }

    private func tabID() -> UUID {
        let id = UUID(); tabs.append(id); return id
    }

    private func scope(privateTab: UUID? = nil, url: String = "https://permission.example:8443") -> SitePermissions.Scope {
        SitePermissions.Scope(url: URL(string: url), profileID: profile, privateTabID: privateTab)!
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        window.orderFront(nil)
        return window
    }

    func testAGrantRightAsTheBubbleAppearsIsIgnored() {
        let shown = ContinuousClock.now
        XCTAssertFalse(SitePermissionPrompt.accepts(.alertFirstButtonReturn, shownAt: shown, now: shown + .milliseconds(100)))
        XCTAssertFalse(SitePermissionPrompt.accepts(.alertSecondButtonReturn, shownAt: shown, now: shown + .milliseconds(100)))
        XCTAssertFalse(SitePermissionPrompt.accepts(.alertFirstButtonReturn, shownAt: nil))
        XCTAssertFalse(SitePermissionPrompt.accepts(.OK, shownAt: shown, now: shown + .milliseconds(100)), "device choosers' Connect")
        XCTAssertTrue(SitePermissionPrompt.accepts(.alertFirstButtonReturn, shownAt: shown, now: shown + .milliseconds(600)))
        XCTAssertTrue(SitePermissionPrompt.accepts(.abort, shownAt: shown, now: shown), "saying no is never delayed")
        XCTAssertTrue(SitePermissionPrompt.accepts(.alertThirdButtonReturn, shownAt: shown, now: shown))
    }

    private func waitForPrompt(_ window: NSWindow) async throws -> SitePermissionPrompt {
        let deadline = ContinuousClock.now + .seconds(5)
        while SitePermissions.activePrompt(in: window) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(SitePermissions.activePrompt(in: window))
    }

    private func answer(_ scope: SitePermissions.Scope, type: SitePermissions.Kind,
                        tabID: UUID, response: NSApplication.ModalResponse) async throws -> WKPermissionDecision {
        let host = window()
        let task = Task { await SitePermissions.request(scope: scope, type: type, tabID: tabID,
                                                       window: host, isCurrent: { true }) }
        let prompt = try await waitForPrompt(host)
        prompt.finish(response)
        return await task.value
    }

    func testPromptKeepsInsecureSchemeAndFullOriginInHelp() {
        let insecure = scope(url: "http://permission.example:8080")
        let prompt = SitePermissions.makePrompt(scope: insecure, type: .location)
        XCTAssertEqual(prompt.messageText, "Allow http://permission.example:8080 to access your location?")
        let secure = SitePermissions.makePrompt(scope: scope(), type: .location)
        XCTAssertTrue(secure.informativeText.contains("https://permission.example:8443"))
    }

    func testPopoverReturnAndEscapeNeverGrantPermission() async throws {
        for (key, code, expected) in [("\r", UInt16(36), WKPermissionDecision.deny),
                                       ("\u{1b}", UInt16(53), WKPermissionDecision.deny)] {
            let host = window(), id = tabID(), s = scope()
            let task = Task { await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                           window: host, isCurrent: { true }) }
            let prompt = try await waitForPrompt(host)
            let bubble = try XCTUnwrap(prompt.popover.contentViewController?.view.window)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: bubble.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            XCTAssertTrue(bubble.performKeyEquivalent(with: event))
            if prompt.popover.isShown { prompt.finish(.abort) }
            let result = await task.value
            XCTAssertEqual(result, expected)
            XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
        }
    }

    func testNotNowDeniesWithoutRememberingAndCanAskAgain() async throws {
        let id = tabID(), s = scope()
        let result = try await answer(s, type: .camera, tabID: id, response: .abort)
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: id))
        let retry = try await answer(s, type: .camera, tabID: id, response: .alertFirstButtonReturn)
        XCTAssertEqual(retry, .grant)
    }

    func testAllowOnceIsTabAndOriginScopedAndNeverSaved() async throws {
        let id = tabID(), s = scope()
        let result = try await answer(s, type: .camera, tabID: id, response: .alertFirstButtonReturn)
        XCTAssertEqual(result, .grant)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .camera, tabID: id), true)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: tabID()))
        XCTAssertNil(SitePermissions.effective(scope: scope(url: "http://permission.example:8443"), type: .camera, tabID: id))
        XCTAssertNil(SitePermissions.effective(scope: scope(url: "https://permission.example"), type: .camera, tabID: id))
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
        XCTAssertTrue(SitePermissions.all(profileID: profile).isEmpty)
        SitePermissions.endDocument(tabID: id)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: id))
    }

    func testCombinedOnceCoversBothDevicesButPersistentBlockWins() async throws {
        let id = tabID(), s = scope()
        let result = try await answer(s, type: .cameraAndMicrophone, tabID: id, response: .alertFirstButtonReturn)
        XCTAssertEqual(result, .grant)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .microphone, tabID: id), true)
        SitePermissions.remember(scope: s, type: .microphone, allow: false)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .cameraAndMicrophone, tabID: id), false)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .camera, tabID: id), true)
    }

    func testAlwaysAllowPersistsWhilePrivateAlwaysAllowDoesNot() async throws {
        let id = tabID(), s = scope()
        let result = try await answer(s, type: .microphone, tabID: id, response: .alertSecondButtonReturn)
        XCTAssertEqual(result, .grant)
        SitePermissions.endDocument(tabID: id)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .microphone), true)
        let privateID = tabID(), privateScope = scope(privateTab: privateID)
        let privateResult = try await answer(privateScope, type: .camera, tabID: privateID, response: .alertSecondButtonReturn)
        XCTAssertEqual(privateResult, .grant)
        SitePermissions.endDocument(tabID: privateID)
        XCTAssertEqual(SitePermissions.remembered(scope: privateScope, type: .camera), true)
        XCTAssertFalse(SitePermissions.all(profileID: profile).contains { $0.what == "Camera" })
        SitePermissions.forgetPrivate(tabID: privateID)
        XCTAssertNil(SitePermissions.remembered(scope: privateScope, type: .camera))
    }

    func testDontAllowPersistsBlockButDismissalDoesNot() async throws {
        let id = tabID(), s = scope()
        let result = try await answer(s, type: .camera, tabID: id, response: .alertThirdButtonReturn)
        XCTAssertEqual(result, .deny)
        XCTAssertEqual(SitePermissions.remembered(scope: s, type: .camera), false)
        let dismissed = try await answer(s, type: .microphone, tabID: id, response: .abort)
        XCTAssertEqual(dismissed, .deny)
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .microphone))
    }

    func testNavigationCancelsPopupWithoutSavingLateAnswer() async throws {
        let host = window(), id = tabID(), s = scope()
        let task = Task { await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                       window: host, isCurrent: { true }) }
        _ = try await waitForPrompt(host)
        SitePermissions.endDocument(tabID: id)
        let result = await task.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: host))
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
    }

    func testStaleRequestAndMissingWindowNeverGrantOrSave() async throws {
        let host = window(), id = tabID(), s = scope()
        var current = true
        let task = Task { await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                       window: host, isCurrent: { current }) }
        let prompt = try await waitForPrompt(host)
        current = false
        prompt.finish(.alertSecondButtonReturn)
        let result = await task.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
        SitePermissions.remember(scope: s, type: .camera, allow: true)
        let detached = await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                     window: nil, isCurrent: { true })
        XCTAssertEqual(detached, .deny)
    }

    func testSiteControlAskClearsOnceAndPreservesOtherDevice() async throws {
        let id = tabID(), s = scope()
        _ = try await answer(s, type: .cameraAndMicrophone, tabID: id, response: .alertFirstButtonReturn)
        SitePermissions.set(scope: s, type: .camera, answer: nil, tabID: id)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: id))
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .microphone, tabID: id), true)
        SitePermissions.reset(scope: s)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .microphone, tabID: id))
    }

    func testForgettingOneAnswerKeepsTheSitesOthers() throws {
        let s = scope()
        SitePermissions.set(scope: s, type: .camera, answer: true)
        SitePermissions.set(scope: s, type: .notifications, answer: false)
        let grants = SitePermissions.all(profileID: s.profileID).filter { $0.scope == s }
        SitePermissions.reset(try XCTUnwrap(grants.first { $0.what == "Notifications" }))
        XCTAssertNil(SitePermissions.effective(scope: s, type: .notifications))
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .camera), true)
    }

    func testASecondQuestionWaitsItsTurnAndTheSameOneTakesTheAnswer() async throws {
        let host = window(), id = tabID(), s = scope()
        func ask(_ type: SitePermissions.Kind) -> Task<WKPermissionDecision, Never> {
            Task { await SitePermissions.request(scope: s, type: type, tabID: id, window: host, isCurrent: { true }) }
        }
        let microphone = ask(.microphone)
        let first = try await waitForPrompt(host)
        let again = ask(.microphone), location = ask(.location)
        try await Task.sleep(for: .milliseconds(50))
        first.finish(.alertFirstButtonReturn)
        let allowed = await microphone.value, same = await again.value
        XCTAssertEqual(allowed, .grant)
        XCTAssertEqual(same, .grant)
        let second = try await waitForPrompt(host)
        XCTAssertEqual(second.messageText, "Allow permission.example:8443 to access your location?")
        second.finish(.alertThirdButtonReturn)
        let denied = await location.value
        XCTAssertEqual(denied, .deny)
        XCTAssertEqual(SitePermissions.remembered(scope: s, type: .location), false)
    }

    func testClosingWindowCancelsPendingPopup() async throws {
        let host = window(), id = tabID(), s = scope()
        var result: WKPermissionDecision?
        let task = Task { result = await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                                 window: host, isCurrent: { true }) }
        _ = try await waitForPrompt(host)
        host.close()
        let deadline = ContinuousClock.now + .seconds(2)
        while result == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(result, .deny, "Closing the requester must finish the WebKit decision")
        SitePermissions.endDocument(tabID: id)
        await task.value
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
    }

    func testTaskCancellationDismissesPopup() async throws {
        let host = window(), id = tabID(), s = scope()
        let task = Task { await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                       window: host, isCurrent: { true }) }
        _ = try await waitForPrompt(host)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: host))
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
    }

    func testProfileResetClearsOnceAndCancelsPendingRequests() async throws {
        let id = tabID(), s = scope()
        _ = try await answer(s, type: .camera, tabID: id, response: .alertFirstButtonReturn)
        let host = window(), otherID = tabID()
        let task = Task { await SitePermissions.request(scope: s, type: .microphone, tabID: otherID,
                                                       window: host, isCurrent: { true }) }
        _ = try await waitForPrompt(host)
        SitePermissions.resetAll(profileID: profile)
        let result = await task.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: id))
    }

    func testBlockInOtherWindowInvalidatesOlderAllowPopup() async throws {
        let s = scope(), firstWindow = window(), secondWindow = window()
        let firstID = tabID(), secondID = tabID()
        let first = Task { await SitePermissions.request(scope: s, type: .camera, tabID: firstID,
                                                        window: firstWindow, isCurrent: { true }) }
        let firstSheet = try await waitForPrompt(firstWindow)
        let second = Task { await SitePermissions.request(scope: s, type: .camera, tabID: secondID,
                                                         window: secondWindow, isCurrent: { true }) }
        let secondSheet = try await waitForPrompt(secondWindow)
        secondSheet.finish(.alertThirdButtonReturn)
        let blocked = await second.value
        XCTAssertEqual(blocked, .deny)
        firstSheet.finish(.alertSecondButtonReturn)
        let older = await first.value
        XCTAssertEqual(older, .deny)
        XCTAssertEqual(SitePermissions.remembered(scope: s, type: .camera), false)
    }

    func testTabNavigationAndTeardownExpireOnceInProductionHooks() async throws {
        let tab = Tab(isPrivate: true, profileID: profile)
        defer { tab.tearDown() }
        tabs.append(tab.id)
        let s = scope(privateTab: tab.id)
        tab.web.navigationDelegate = nil
        let navigation = try XCTUnwrap(tab.web.loadHTMLString("fixture", baseURL: nil))
        _ = try await answer(s, type: .camera, tabID: tab.id, response: .alertFirstButtonReturn)
        tab.webView(tab.web, didStartProvisionalNavigation: navigation)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .camera, tabID: tab.id), true,
                       "it may be a download, with the page and its call still there")
        tab.webView(tab.web, didCommit: navigation)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: tab.id))
        _ = try await answer(s, type: .camera, tabID: tab.id, response: .alertFirstButtonReturn)
        tab.tearDown()
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: tab.id))
    }

    func testPrivateSiteResetPreservesOtherPrivateTabsOnceGrants() async throws {
        let firstID = tabID(), secondID = tabID()
        let firstScope = scope(privateTab: firstID), secondScope = scope(privateTab: secondID)
        _ = try await answer(firstScope, type: .camera, tabID: firstID, response: .alertFirstButtonReturn)
        _ = try await answer(secondScope, type: .camera, tabID: secondID, response: .alertFirstButtonReturn)
        SitePermissions.reset(scope: firstScope)
        XCTAssertNil(SitePermissions.effective(scope: firstScope, type: .camera, tabID: firstID))
        XCTAssertEqual(SitePermissions.effective(scope: secondScope, type: .camera, tabID: secondID), true)
        _ = try await answer(firstScope, type: .camera, tabID: firstID, response: .alertFirstButtonReturn)
        SitePermissions.set(scope: firstScope, type: .camera, answer: nil)
        XCTAssertNil(SitePermissions.effective(scope: firstScope, type: .camera, tabID: firstID))
        XCTAssertEqual(SitePermissions.effective(scope: secondScope, type: .camera, tabID: secondID), true)
    }

    func testRegularSiteChangesPreservePrivateOnceForMatchingProfileAndOrigin() async throws {
        let id = tabID(), privateScope = scope(privateTab: id), regularScope = scope()
        let grant = try await answer(privateScope, type: .camera, tabID: id, response: .alertFirstButtonReturn)
        XCTAssertEqual(grant, .grant)
        SitePermissions.set(scope: regularScope, type: .camera, answer: nil)
        XCTAssertEqual(SitePermissions.effective(scope: privateScope, type: .camera, tabID: id), true)
        SitePermissions.reset(scope: regularScope)
        XCTAssertEqual(SitePermissions.effective(scope: privateScope, type: .camera, tabID: id), true)
        SitePermissions.resetAll(profileID: profile)
        XCTAssertNil(SitePermissions.effective(scope: privateScope, type: .camera, tabID: id))
    }

    func testInvalidOwnerCancelsPromptWithoutAUserResponse() async throws {
        let host = window(), id = tabID(), s = scope()
        var current = true
        var result: WKPermissionDecision?
        let task = Task { result = await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                                 window: host, isCurrent: { current }) }
        _ = try await waitForPrompt(host)
        current = false
        let deadline = ContinuousClock.now + .seconds(2)
        while result == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(result, .deny, "An invalid owner must cancel without waiting for a popover response")
        SitePermissions.endDocument(tabID: id)
        await task.value
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
    }

    func testLocationDecisionDoesNotSplitCombinedMediaDecision() async throws {
        let id = tabID(), s = scope()
        SitePermissions.remember(scope: s, type: .cameraAndMicrophone, allow: true)
        let result = try await answer(s, type: .location, tabID: id, response: .alertFirstButtonReturn)
        XCTAssertEqual(result, .grant)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .location, tabID: id), true)
        SitePermissions.set(scope: s, type: .location, answer: false, tabID: id)
        XCTAssertEqual(SitePermissions.remembered(scope: s, type: .cameraAndMicrophone), true)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .location, tabID: id), false)
        SitePermissions.endDocument(tabID: id)
        XCTAssertEqual(SitePermissions.effective(scope: s, type: .location), false)
        SitePermissions.reset(scope: s)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .location))
    }

    func testUnansweredLocationAsksAgainOnlyOnAClickOrAfterReset() async throws { try await unansweredAsksAgainOnlyOnAClickOrAfterReset(.location) }
    func testUnansweredMIDIAsksAgainOnlyOnAClickOrAfterReset() async throws { try await unansweredAsksAgainOnlyOnAClickOrAfterReset(.midi) }

    private func unansweredAsksAgainOnlyOnAClickOrAfterReset(_ type: SitePermissions.Kind) async throws {
        let s = scope(), host = window()
        _ = try await answer(s, type: type, tabID: tabID(), response: .abort)
        // A new page, in any tab, asking as it loads: denied without a bubble.
        let load = Task { await SitePermissions.request(scope: s, type: type, tabID: self.tabID(),
                                                       window: host, clicked: false, isCurrent: { true }) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(SitePermissions.activePrompt(in: host))
        SitePermissions.activePrompt(in: host)?.finish(.abort)
        let quiet = await load.value
        XCTAssertEqual(quiet, .deny)
        // Clicking the page's own button asks (`answer` counts as clicked); once is not an unanswered question.
        let clicked = try await answer(s, type: type, tabID: tabID(), response: .alertFirstButtonReturn)
        XCTAssertEqual(clicked, .grant)
        for reset in [false, true] {
            if reset {
                _ = try await answer(s, type: type, tabID: tabID(), response: .abort)
                SitePermissions.set(scope: s, type: type, answer: nil)
            }
            let id = tabID()
            let task = Task { await SitePermissions.request(scope: s, type: type, tabID: id,
                                                           window: host, clicked: false, isCurrent: { true }) }
            try await waitForPrompt(host).finish(.alertFirstButtonReturn)
            let result = await task.value
            XCTAssertEqual(result, .grant)
        }
    }

    func testPrivateLocationNeverPersistsAndExpiresWithPrivateTab() async throws {
        let id = tabID(), s = scope(privateTab: id)
        _ = try await answer(s, type: .location, tabID: id, response: .alertSecondButtonReturn)
        SitePermissions.endDocument(tabID: id)
        XCTAssertEqual(SitePermissions.remembered(scope: s, type: .location), true)
        XCTAssertTrue(SitePermissions.all(profileID: profile).isEmpty)
        SitePermissions.forgetPrivate(tabID: id)
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .location))
    }

    func testRevocationDuringFinalDocumentValidationCannotSaveLateAllow() async throws {
        let host = window(), id = tabID(), s = scope()
        var validations = 0
        var hold = false
        let task = Task { await SitePermissions.request(scope: s, type: .camera, tabID: id,
                                                       window: host, isCurrent: { true }, validate: {
            validations += 1
            while hold { try? await Task.sleep(for: .milliseconds(10)) }
            return true
        }) }
        let prompt = try await waitForPrompt(host)
        hold = true
        prompt.finish(.alertSecondButtonReturn)
        let deadline = ContinuousClock.now + .seconds(2)
        while validations < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(validations, 2)
        SitePermissions.reset(scope: s)
        hold = false
        let result = await task.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.remembered(scope: s, type: .camera))
    }

    func testAskRevokesOnceInEveryTabForThisOriginAndProfile() async throws {
        let first = tabID(), second = tabID(), s = scope()
        _ = try await answer(s, type: .camera, tabID: first, response: .alertFirstButtonReturn)
        _ = try await answer(s, type: .camera, tabID: second, response: .alertFirstButtonReturn)
        SitePermissions.set(scope: s, type: .camera, answer: nil, tabID: first)
        XCTAssertNil(SitePermissions.effective(scope: s, type: .camera, tabID: second))
    }
}
