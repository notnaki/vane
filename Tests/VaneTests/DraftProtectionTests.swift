import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class DraftProtectionTests: XCTestCase {
    private var nativeFixtureProfiles: Set<UUID> = []

    override func tearDown() async throws {
        let profiles = nativeFixtureProfiles
        nativeFixtureProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(profiles)
    }

    private func fixture(_ html: String, isPrivate: Bool = true, profileID: UUID = UUID(), cleanUpProfile: Bool = true,
                         url: URL = URL(string: "https://draft.example.test/editor")!, configure: (WKWebView) -> Void = { _ in }) async throws -> Tab {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        if !isPrivate && cleanUpProfile { nativeFixtureProfiles.insert(profileID) }
        let tab = Tab(isPrivate: isPrivate, profileID: profileID)
        addTeardownBlock { @MainActor in tab.tearDown() }
        configure(tab.web)
        tab.web.loadSimulatedRequest(URLRequest(url: url),
                                    responseHTML: "<!doctype html><body>" + html + "</body>")
        try await compatibilityWait { !tab.web.isLoading && tab.web.title == "Draft fixture" }
        return tab
    }

    private func edit(_ tab: Tab, _ js: String) async throws {
        _ = try await tab.web.evaluateJavaScript(js)
    }

    private func expectDraft(_ tab: Tab, _ expected: Bool, file: StaticString = #filePath, line: UInt = #line) async {
        var actual = await tab.hasUnsubmittedInput()
        // A page's report landing mid-check answers "draft" on purpose, and the app asks
        // again on its next sweep. Timers up to a second after a control appears send one if
        // the page's state changed since the last. A real draft answers the same every time.
        for _ in 0..<2 where actual && !expected { actual = await tab.hasUnsubmittedInput() }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func testClearingPrefilledInputIsWorkAndRevertingReleasesIt() async throws {
        let tab = try await fixture("<title>Draft fixture</title><input id=field value=original><textarea id=area>original</textarea>")
        await expectDraft(tab, false)
        try await edit(tab, "field.value=''; field.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
        try await edit(tab, "field.value='original'; area.value='draft'")
        await expectDraft(tab, true)
        try await edit(tab, "area.value='original'")
        await expectDraft(tab, false)
    }

    func testUntouchedRichEditorCanSleepButEditedEditorCannot() async throws {
        let tab = try await fixture("<title>Draft fixture</title><div id=editor contenteditable=true><b>original</b></div>")
        await expectDraft(tab, false)
        try await edit(tab, "editor.innerHTML='<i>draft</i>'; editor.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
        try await edit(tab, "editor.innerHTML='<b>original</b>'")
        await expectDraft(tab, false)
    }

    func testDynamicShadowFieldsAndEmbeddedFramesAreProtected() async throws {
        let tab = try await fixture("<title>Draft fixture</title><div id=host></div><iframe id=child srcdoc='<textarea id=area></textarea>'></iframe>")
        try await compatibilityWait {
            (try? await tab.web.evaluateJavaScript("!!child.contentDocument.getElementById('area')")) as? Bool == true
        }
        await expectDraft(tab, false)
        try await edit(tab, "child.contentDocument.getElementById('area').value='draft'")
        await expectDraft(tab, true)
        try await edit(tab, "child.contentDocument.getElementById('area').value=''; host.attachShadow({mode:'open'}).innerHTML='<input id=shadow>'")
        try await edit(tab, "host.shadowRoot.querySelector('input').value='draft'")
        await expectDraft(tab, true)
    }

    func testSubmitEventsDoNotProveSaveSuccessAndResetReleasesProtection() async throws {
        let tab = try await fixture("<title>Draft fixture</title><form id=form><input id=field></form>")
        try await edit(tab, "field.value='draft'; form.addEventListener('submit',e=>e.preventDefault(),{once:true}); form.dispatchEvent(new Event('submit',{bubbles:true,cancelable:true}))")
        await expectDraft(tab, true)
        try await edit(tab, "form.reset()")
        await expectDraft(tab, false)
        try await edit(tab, "field.value='sent'; form.dispatchEvent(new Event('submit',{bubbles:true,cancelable:true}))")
        await expectDraft(tab, true)
        try await edit(tab, "field.value='another draft'")
        await expectDraft(tab, true)
    }

    func testTabStashAndWindowOwnershipKeepTheLiveDraft() async throws {
        let profile = UUID()
        let first = TabStore(profileID: profile, session: [])
        let second = TabStore(profileID: profile, session: [])
        first.sharingReady = false; second.sharingReady = false
        defer {
            TabStore.all.removeAll { $0 === first || $0 === second }
            SharedTabs.release(first.everyTab + second.everyTab)
        }
        let tab = try await fixture("<title>Draft fixture</title><textarea id=field></textarea>", isPrivate: false, profileID: profile)
        let web = tab.web
        first.tabs = [tab]; second.tabs = [tab]
        first.current = tab.id; second.current = tab.id
        try await edit(tab, "field.value='draft'")
        first.current = nil
        let space = UUID()
        first.stashes[space] = Stash(tabs: [tab], pins: Pins(), todayShape: Pins(), splits: [], current: tab.id, fingerprint: nil)
        first.tabs = []
        SharedTabs.release([tab], excluding: first)
        XCTAssertTrue(tab.existingWeb === web)
        second.current = nil
        await Suspension.suspendIfEligible(tab, underPressure: true)
        XCTAssertFalse(tab.suspended)
        first.tabs = first.stashes.removeValue(forKey: space)!.tabs
        first.current = tab.id
        XCTAssertTrue(tab.existingWeb === web)
        let value = try await web.evaluateJavaScript("field.value") as? String
        XCTAssertEqual(value, "draft")
        await expectDraft(tab, true)
    }

    private func backgroundFixture() async throws -> (TabStore, Tab) {
        let profile = UUID()
        let store = TabStore(profileID: profile, session: [])
        store.sharingReady = false
        let tab = try await fixture("<title>Draft fixture</title><textarea id=field></textarea>", isPrivate: false, profileID: profile)
        store.tabs = [tab]; store.current = nil
        // Not the distant past: the app's own sweep, once a minute here too, would archive it mid-test.
        tab.lastActive = .now - 60
        let previous = Prefs.suspendTabs
        Prefs.suspendTabs = true
        addTeardownBlock { @MainActor in
            Prefs.suspendTabs = previous
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(store.everyTab)
        }
        return (store, tab)
    }

    func testSameURLReplacementWhileCheckPendingCannotSuspendNewDraft() async throws {
        let (_, tab) = try await backgroundFixture()
        let web = tab.web
        await Suspension.suspendIfEligible(tab, underPressure: true, draftCheck: { tab in
            web.loadSimulatedRequest(URLRequest(url: web.url!), responseHTML: "<title>Replacement</title><textarea>new document</textarea>")
            try? await compatibilityWait { !web.isLoading && web.title == "Replacement" }
            return false // the clean result belonged to the old document
        })
        XCTAssertFalse(tab.suspended)
        XCTAssertTrue(tab.existingWeb === web)
    }

    func testTabRemovedFromAllOwnersWhileCheckPendingCannotBeParked() async throws {
        let (store, tab) = try await backgroundFixture()
        await Suspension.suspendIfEligible(tab, underPressure: true, draftCheck: { _ in
            store.tabs = []
            return false
        })
        XCTAssertFalse(tab.suspended)
    }

    private func isolated(_ web: WKWebView, _ source: String, frame: WKFrameInfo? = nil) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            web.evaluateJavaScript(source, in: frame, in: DraftProtection.world) { _ in continuation.resume() }
        }
    }

    private func held(_ web: WKWebView) async -> Int? {
        await withCheckedContinuation { continuation in
            web.evaluateJavaScript("globalThis.__vaneDraft.held()", in: nil, in: DraftProtection.world) { result in
                continuation.resume(returning: (try? result.get()) as? Int)
            }
        }
    }

    /// A background tab gets no animation frames. Elements a page adds and removes there
    /// must still be let go, or a long-lived SPA tab holds every page it has replaced.
    func testHiddenPageReleasesAddedElements() async throws {
        let tab = try await fixture("<title>Draft fixture</title><div id=box></div>")
        let hidden = try await tab.web.evaluateJavaScript("document.hidden") as? Bool
        XCTAssertEqual(hidden, true)
        try await edit(tab, "for (let i = 0; i < 300; i++) box.append(document.createElement('div')); box.replaceChildren()")
        try await compatibilityWait { await held(tab.web) == 0 }
    }

    func testRemovedFieldStaysWorkOnlyIfAnEditReachedIt() async throws {
        let tab = try await fixture("<title>Draft fixture</title><input id=script><input id=typed>")
        try await edit(tab, "script.value='filled by the page'")
        await expectDraft(tab, true)
        try await edit(tab, "script.remove()")
        await expectDraft(tab, false)
        try await edit(tab, "typed.value='draft'; typed.dispatchEvent(new Event('input',{bubbles:true})); typed.remove()")
        await expectDraft(tab, true)
    }

    /// React writes defaultValue along with every keystroke, so a baseline read after the
    /// page's own handler has run would call the draft clean. No check runs before the edit.
    func testFieldWhoseDefaultFollowsItsValueIsStillWork() async throws {
        let tab = try await fixture("""
            <title>Draft fixture</title><input id=early><div id=box></div><script>
            addEventListener('input', e => { e.target.defaultValue = e.target.value }, true);
            </script>
            """)
        try await edit(tab, "box.innerHTML='<input id=late>'; late.value='draft'; late.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
        try await edit(tab, "late.value=''")
        await expectDraft(tab, false)
        try await edit(tab, "early.value='draft'; early.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
    }

    /// A picker or toolbar button fills a framework's field with no edit event, moving the
    /// default along with the value. The baseline has to exist before that happens.
    func testLateControlsFilledWithoutAnEventAreWork() async throws {
        for (html, field) in [("<div id=box></div>", "late"),
                              ("<div id=host></div><div id=box></div>", "host.shadowRoot.querySelector('input')")] {
            let tab = try await fixture("<title>Draft fixture</title>" + html)
            try await edit(tab, "box.innerHTML='<input id=late>'; if (window.host) host.attachShadow({mode:'open'}).innerHTML='<input>'")
            try await Task.sleep(for: .milliseconds(2500))   // hidden pages' timers align to a second
            try await edit(tab, "\(field).value='picked'; \(field).defaultValue='picked'")
            await expectDraft(tab, true)
        }
    }

    /// A component's own `input` event need not cross its shadow root.
    func testShadowEditorReportingOnlyInsideItsRootIsWork() async throws {
        // Found by the paced capture after a page change, or by a check when nothing changed.
        for checked in [false, true] {
            let tab = try await fixture("<title>Draft fixture</title><div id=host></div>")
            if checked { try await Task.sleep(for: .milliseconds(2500)) }
            try await edit(tab, "host.attachShadow({mode:'open'}).innerHTML='<div contenteditable>saved</div>'")
            if checked { await expectDraft(tab, false) }
            else {
                try await edit(tab, "document.body.append(document.createElement('p'))")
                try await Task.sleep(for: .milliseconds(2500))
            }
            try await edit(tab, "const e = host.shadowRoot.firstChild; e.textContent='draft'; e.dispatchEvent(new Event('input',{bubbles:true}))")
            await expectDraft(tab, true)
        }
    }

    /// document.open() removes every listener, ours included.
    func testTypingIntoARewrittenDocumentIsWork() async throws {
        let tab = try await fixture("<title>Draft fixture</title>")
        try await edit(tab, "document.open(); document.write('<title>Draft fixture</title><div id=editor contenteditable>saved</div>'); document.close()")
        try await Task.sleep(for: .milliseconds(2500))
        try await edit(tab, "editor.textContent='draft'; editor.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
    }

    /// An editor added after load that only reports `input` has no baseline to compare with.
    func testEditorFirstSeenAfterItsEditIsWork() async throws {
        let tab = try await fixture("<title>Draft fixture</title><div id=box></div>")
        try await edit(tab, "box.innerHTML='<div id=editor contenteditable>saved</div>'")
        try await edit(tab, "editor.textContent='draft'; editor.dispatchEvent(new Event('input',{bubbles:true}))")
        await expectDraft(tab, true)
    }

    /// A mail tab removes a composer for every message sent. Each stays the user's work, but
    /// not in memory once the page itself has let go of it.
    func testRemovedDraftIsRememberedButNotKept() async throws {
        let tab = try await fixture("<title>Draft fixture</title><div id=box></div>")
        try await edit(tab, """
            for (let i = 0; i < 5; i++) {
              box.innerHTML = '<div><textarea></textarea><div contenteditable></div></div>';
              for (const field of [box.querySelector('textarea'), box.querySelector('[contenteditable]')]) {
                field.dispatchEvent(new InputEvent('beforeinput', {bubbles: true}));
                if ('value' in field) field.value = 'draft'; else field.textContent = 'draft';
                field.dispatchEvent(new Event('input', {bubbles: true}));
              }
              (window.gone ??= []).push(new WeakRef(box.firstChild));
              box.replaceChildren();
            }
            0
            """)
        await expectDraft(tab, true)
        var left = 5
        for _ in 0..<50 where left > 1 {
            try tab.web.collectGarbage()
            try await Task.sleep(for: .milliseconds(100))
            left = try await tab.web.evaluateJavaScript("gone.filter(node => node.deref()).length") as? Int ?? 5
        }
        // The collector scans the stack loosely, which can hold one by chance.
        XCTAssertLessThanOrEqual(left, 1)
        await expectDraft(tab, true)
    }

    func testDetectionFailureDefersSuspensionAndNextSuccessfulProbeCanSleep() async throws {
        let (_, tab) = try await backgroundFixture()
        await isolated(tab.web, "globalThis.__fixtureDraft=globalThis.__vaneDraft; globalThis.__vaneDraft=null")
        await Suspension.suspendIfEligible(tab, underPressure: true)
        XCTAssertFalse(tab.suspended)
        await isolated(tab.web, "globalThis.__vaneDraft=globalThis.__fixtureDraft")
        await Suspension.suspendIfEligible(tab, underPressure: true)
        XCTAssertTrue(tab.suspended)
    }

    func testSelectionAndDisabledPolicyDuringProbePreventSuspension() async throws {
        let (store, tab) = try await backgroundFixture()
        await Suspension.suspendIfEligible(tab, underPressure: true, draftCheck: { tab in
            store.current = tab.id
            return false
        })
        XCTAssertFalse(tab.suspended)
        store.current = nil
        await Suspension.suspendIfEligible(tab, underPressure: true, draftCheck: { _ in
            Prefs.suspendTabs = false
            return false
        })
        XCTAssertFalse(tab.suspended)
    }

    func testPrivateDraftAndRegularProfileRemainSeparate() async throws {
        let (_, regular) = try await backgroundFixture()
        let privateTab = try await fixture("<title>Draft fixture</title><textarea id=field></textarea>")
        try await edit(privateTab, "field.value='private draft'")
        await expectDraft(privateTab, true)
        await expectDraft(regular, false)
        await Suspension.suspendIfEligible(privateTab, underPressure: true)
        XCTAssertFalse(privateTab.suspended)
        XCTAssertFalse(privateTab.web.configuration.websiteDataStore.isPersistent)
        await Suspension.suspendIfEligible(regular, underPressure: true)
        XCTAssertTrue(regular.suspended)
    }

    func testPageGlobalsCannotForgeCleanDraftResult() async throws {
        let tab = try await fixture("<title>Draft fixture</title><textarea id=field></textarea>")
        try await edit(tab, "field.value='draft'; globalThis.__vaneDraft={check:()=>({dirty:false})}")
        await expectDraft(tab, true)
    }

    func testCriticalPressureEntryPointPreservesDraftAndReclaimsCleanPeer() async throws {
        let (_, draft) = try await backgroundFixture()
        let (_, clean) = try await backgroundFixture()
        try await edit(draft, "field.value='draft'")
        // A page's report landing mid-check defers it, and the app asks again later. So does this.
        try await compatibilityWait {
            Suspension.relieve(critical: true)
            return clean.suspended
        }
        await expectDraft(draft, true)
        XCTAssertFalse(draft.suspended)
        let value = try await draft.web.evaluateJavaScript("field.value") as? String
        XCTAssertEqual(value, "draft")
    }
}
