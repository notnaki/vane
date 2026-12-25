import XCTest
import WebKit
import LocalAuthentication
@testable import vane
@testable import VaneLockedFolders
@testable import VaneSpaceTools

@MainActor final class LockedFolderTests: XCTestCase {
    // Supply the new persisted flag as a session from a newer Vane version would.
    private func protected(_ folder: Folder) throws -> Folder {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(folder)) as! [String: Any]
        json["requiresAuthentication"] = true
        return try JSONDecoder().decode(Folder.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testLockedFolderHidesNestedContentsEvenWhenExpandedOnDisk() throws {
        let outer = try protected(Folder(name: "Private"))
        let inner = Folder(name: "Nested")
        let pins = Pins(entries: [.init(row: .folder(outer), parent: nil),
                                 .init(row: .folder(inner), parent: outer.id),
                                 .init(row: .tab("secret"), parent: inner.id),
                                 .init(row: .tab("public"), parent: nil)])
        XCTAssertEqual(pins.visible.map(\.entry.id), [outer.id.uuidString, "public"])
    }

    func testLockedTabCannotBecomeActiveOrBeMovedOut() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        let tab = store.newBlankTab(focus: false, as: .pinned)
        let folder = try protected(Folder(name: "Private"))
        store.pins = Pins(entries: [.init(row: .folder(folder), parent: nil),
                                   .init(row: .tab(tab.id.uuidString), parent: folder.id)])
        store.current = tab.id
        XCTAssertNil(store.active)
        XCTAssertTrue(store.onScreenTabs.isEmpty)
        store.dropAtSectionRoot([tab.id], into: .pinned)
        XCTAssertEqual(store.pins.spot(of: tab.id.uuidString)?.parent, folder.id)
        store.move(tab.id, to: .today)
        XCTAssertEqual(tab.kind, .pinned)
        store.deleteFolder(folder.id)
        XCTAssertNotNil(store.pins.folder(folder.id))
    }

    func testCancelledAuthenticationCannotGrantAccess() {
        var finish: FolderAuthentication.Reply?
        let authentication = FolderAuthentication { _, reply in finish = reply; return nil }
        let profile = UUID(), folder = UUID()
        var result: Bool?
        authentication.unlock(folder, profile: profile, reason: "Unlock") { result = $0 }
        finish?(false)
        XCTAssertEqual(result, false)
        XCTAssertTrue(authentication.grants(for: profile).isEmpty)
    }

    func testRelockingInvalidatesSuccessfulButStaleAuthenticationReply() {
        var finish: FolderAuthentication.Reply?
        let authentication = FolderAuthentication { _, reply in finish = reply; return nil }
        let profile = UUID(), folder = UUID()
        var result: Bool?
        authentication.unlock(folder, profile: profile, reason: "Unlock") { result = $0 }
        authentication.lock(folder, profile: profile)
        finish?(true)
        XCTAssertEqual(result, false)
        XCTAssertTrue(authentication.grants(for: profile).isEmpty)
    }

    func testSessionLockCancelsPendingRepliesAndClearsAllGrants() {
        var finishes: [FolderAuthentication.Reply] = []
        let authentication = FolderAuthentication { _, reply in finishes.append(reply); return nil }
        let profile = UUID(), first = UUID(), second = UUID()
        authentication.unlock(first, profile: profile, reason: "Unlock") { _ in }
        finishes[0](true)
        XCTAssertEqual(authentication.grants(for: profile), [first])
        authentication.unlock(second, profile: profile, reason: "Unlock") { _ in }
        authentication.lockAll()
        finishes[1](true)
        XCTAssertTrue(authentication.grants(for: profile).isEmpty)
    }

    func testGrantDoesNotUnlockSameFolderIdentityInAnotherProfileOrSession() {
        let authentication = FolderAuthentication { _, reply in reply(true); return nil }
        let profile = UUID(), folder = UUID()
        authentication.unlock(folder, profile: profile, reason: "Unlock") { _ in }
        XCTAssertEqual(authentication.grants(for: profile), [folder])
        XCTAssertTrue(authentication.grants(for: UUID()).isEmpty)
        XCTAssertTrue(FolderAuthentication().grants(for: profile).isEmpty)
    }

    func testLockingAFolderClosesThePopupTabsItsTabsOpened() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        let tab = store.newBlankTab(focus: false, as: .pinned)
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(tab.id.uuidString, into: folder.id)
        let signIn = store.popup(WKWebViewConfiguration(), placement: .tab(focus: false), opener: tab.id)
        let popup = store.tabs.first { $0.existingWeb === signIn }!
        let nested = store.popup(WKWebViewConfiguration(), placement: .tab(focus: false), opener: popup.id)
        let unrelated = store.popup(WKWebViewConfiguration(), placement: .tab(focus: false), opener: nil)
        Popup.linkClick = true      // a target=_blank link the user clicked in the folder's tab
        let clicked = store.popup(WKWebViewConfiguration(), placement: .tab(focus: false), opener: tab.id)
        Popup.linkClick = false

        store.lockFolder(folder.id)

        XCTAssertTrue(store.tabs.contains { $0.existingWeb === clicked }, "A clicked link's tab is the user's to keep")
        XCTAssertFalse(store.tabs.contains { $0.existingWeb === signIn }, "The locked tab's pop-up goes with it")
        XCTAssertFalse(store.tabs.contains { $0.existingWeb === nested }, "And the pop-ups that one opened")
        XCTAssertTrue(store.tabs.contains { $0.existingWeb === unrelated })
        XCTAssertTrue(store.tabs.contains { $0.id == tab.id })
    }

    func testLockingOpenTabKeepsLockedPageAndUnlockReturnsToIt() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        var finish: FolderAuthentication.Reply?
        store.folderAuthentication = FolderAuthentication { _, reply in finish = reply; return nil }
        let tab = store.newBlankTab(focus: false, as: .pinned)
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(tab.id.uuidString, into: folder.id)
        store.current = tab.id

        store.lockFolder(folder.id)

        XCTAssertEqual(store.current, tab.id)
        XCTAssertEqual(store.lockedPageFolder?.id, folder.id)
        XCTAssertNil(store.active)
        XCTAssertNil(tab.existingWeb)
        XCTAssertTrue(tab.suspended)
        XCTAssertTrue(store.accessibleTabs.isEmpty)
        XCTAssertEqual(SidebarRows(tabs: store.accessibleTabs, splits: [], shape: store.pins,
                                   unlocked: store.unlockedFolders).rows.map(\.id), [folder.id.uuidString])
        store.toggleFolder(folder.id)
        finish?(true)
        XCTAssertNil(store.lockedPageFolder)
        XCTAssertEqual(store.active?.id, tab.id)
        XCTAssertFalse(store.pins.folder(folder.id)!.collapsed)
        XCTAssertEqual(store.accessibleTabs.map(\.id), [tab.id])
    }

    func testNestedFolderRequiresBothGrantsAndOuterRelockRevokesInnerGrant() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        let outer = try protected(Folder(name: "Outer"))
        let inner = try protected(Folder(name: "Inner"))
        let tab = store.newBlankTab(focus: false, as: .pinned)
        store.pins = Pins(entries: [.init(row: .folder(outer), parent: nil),
                                   .init(row: .folder(inner), parent: outer.id),
                                   .init(row: .tab(tab.id.uuidString), parent: inner.id)])
        store.unlockFolder(inner.id)
        XCTAssertFalse(store.isTabLocked(tab.id))
        store.lockFolder(outer.id)
        XCTAssertTrue(store.unlockedFolders.isEmpty)
        XCTAssertTrue(store.isTabLocked(tab.id))
    }

    /// Names are stored per profile and URL. A locked row's name must not appear on a
    /// public row (sidebar or Library card) that happens to be at the same page.
    func testLockedRowsNameDoesNotLabelPublicRowAtSameURL() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store); TidyTitles.forget(store.profileID) }
        store.folderAuthentication = FolderAuthentication { _, reply in reply(false); return nil }
        let url = URL(string: "https://example.com/shared")!
        let secret = store.newBlankTab(focus: false, as: .pinned)
        secret.restore(url: url, home: url, parked: Parked(title: "Example"))
        let open = store.newBlankTab(focus: false, as: .today)
        open.restore(url: url, home: nil, parked: Parked(title: "Example"))
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(secret.id.uuidString, into: folder.id)
        TidyTitles.rename(secret, to: "Secret name")
        XCTAssertEqual(TidyTitles.title(for: open), "Secret name", "unlocked rows share the page's name")

        store.lockFolder(folder.id)

        XCTAssertTrue(store.isTabLocked(secret.id))
        XCTAssertFalse(store.isTabLocked(open.id))
        XCTAssertTrue(Spaces.hasProtectedFolders, "backup export asks first")
        XCTAssertEqual(TidyTitles.title(for: open), "Example")
        XCTAssertEqual(Library.cardTitle(url, kind: .today, occurrence: nil, in: store), "Example")
        XCTAssertEqual(TidyTitles.previewName(for: url, in: store.profileID, saved: "Example", stays: false), "Example")
        TidyTitles.rename(open, to: "Overwrite")
        XCTAssertEqual(TidyTitles.override(for: url, in: store.profileID), "Secret name",
                       "renaming a public row cannot rewrite the locked row's name")
    }

    func testLockedRowsNameIsNotSavedOntoPublicRowAtSameURL() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store); TidyTitles.forget(store.profileID) }
        store.folderAuthentication = FolderAuthentication { _, reply in reply(false); return nil }
        let url = URL(string: "https://example.com/shared")!
        let secret = store.newBlankTab(focus: false, as: .pinned)
        secret.restore(url: url, home: url, parked: Parked(title: "Example"))
        let open = store.newBlankTab(focus: false, as: .pinned)
        open.restore(url: url, home: url, parked: Parked(title: "Example"))
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(secret.id.uuidString, into: folder.id)
        TidyTitles.rename(secret, to: "Secret name")
        store.lockFolder(folder.id)
        XCTAssertTrue(store.isTabLocked(secret.id))

        let pages = store.workspaceLayout().tabs
        XCTAssertNil(try XCTUnwrap(pages.first { $0.id == open.id }).customName, "the public row saves no name of the locked row's")
        XCTAssertEqual(try XCTUnwrap(pages.first { $0.id == secret.id }).customName, "Secret name", "the locked row keeps its own")

        // A layout saved before carries the name; restored, it is the url's again, not the row's.
        open.workspaceName = TidyTitles.restoredName("Secret name", at: url, in: store.profileID)
        XCTAssertNil(open.workspaceName)
        XCTAssertEqual(TidyTitles.title(for: open), "Example")
        XCTAssertEqual(TidyTitles.restoredName("Own name", at: url, in: store.profileID), "Own name")
        XCTAssertEqual(TidyTitles.restoredName("", at: url, in: store.profileID), "")
    }

    func testRestoredRowWithNoLockedRowAtItsURLKeepsItsOwnName() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store); TidyTitles.forget(store.profileID) }
        let url = URL(string: "https://example.com/shared")!
        let first = store.newBlankTab(focus: false, as: .pinned)
        first.restore(url: url, home: url, parked: Parked(title: "Example"))
        let second = store.newBlankTab(focus: false, as: .pinned)
        second.restore(url: url, home: url, parked: Parked(title: "Example"))
        TidyTitles.rename(url, in: store.profileID, to: "Code")

        // Restored with the url's name: still the row's own, as before.
        first.workspaceName = TidyTitles.restoredName("Code", at: url, in: store.profileID, besides: first)
        XCTAssertEqual(first.workspaceName, "Code")
        TidyTitles.rename(first, to: "Work code")
        XCTAssertEqual(TidyTitles.title(for: first), "Work code")
        XCTAssertEqual(TidyTitles.override(for: url, in: store.profileID), "Code", "renaming the row renames only that row")
        XCTAssertEqual(TidyTitles.title(for: second), "Code")
    }

    func testLibraryCardCannotExposeLockedFolderContentsAsLooseURLs() throws {
        let secret = URL(string: "https://secret.example")!
        let publicURL = URL(string: "https://public.example")!
        let folder = try protected(Folder(name: "Private"))
        let shape = Pins(entries: [.init(row: .folder(folder), parent: nil),
                                  .init(row: .tab(secret.absoluteString), parent: folder.id),
                                  .init(row: .tab(publicURL.absoluteString), parent: nil)])
        let rows = Library.cardRows(shape: shape, urls: [secret, publicURL])
        XCTAssertEqual(rows.compactMap(\.url), [publicURL])
        XCTAssertEqual(rows.compactMap(\.folder?.id), [folder.id])
    }

    func testOldFoldersDecodeAndProtectionSurvivesRelaunchWithoutGrant() throws {
        let old = Data(#"{"id":"E32B2C20-C76D-4A68-B6B7-EC49AC309C54","name":"Old","icon":"folder","collapsed":false}"#.utf8)
        let legacy = try JSONDecoder().decode(Folder.self, from: old)
        XCTAssertNil(legacy.requiresAuthentication)
        let folder = try protected(legacy)
        let shape = Pins(entries: [.init(row: .folder(folder), parent: nil),
                                  .init(row: .tab("secret"), parent: folder.id)])
        XCTAssertEqual(shape.visible(unlocked: [folder.id]).compactMap(\.entry.tab), ["secret"])
        let restored = try JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(shape))
        XCTAssertTrue(restored.folder(folder.id)!.requiresAuthentication!)
        XCTAssertTrue(restored.visible.compactMap(\.entry.tab).isEmpty)
    }

    func testSharedWindowsLockTogetherAndKeepTheirCurrentPage() {
        TestEnvironment.prepare()
        let profile = UUID()
        let space = Space(name: "Shared", profileID: profile)
        ProfileManager.shared.saveSpaces([space], for: profile)
        let first = TabStore(profileID: profile, space: space, session: [])
        let second = TabStore(profileID: profile, space: space, session: [])
        defer { cleanUp(first); cleanUp(second) }
        let authentication = FolderAuthentication { _, reply in reply(true); return nil }
        first.folderAuthentication = authentication
        second.folderAuthentication = authentication
        let tab = first.newBlankTab(focus: false, as: .pinned)
        let folder = first.pins.newFolder(named: "Private")!
        first.pins.move(tab.id.uuidString, into: folder.id)
        SharedTabs.flush()
        first.current = tab.id
        second.current = tab.id
        tab.windowSnapshot = NSImage(size: NSSize(width: 640, height: 480))
        first.lockFolder(folder.id)
        for store in [first, second] {
            XCTAssertNotNil(store.lockedFolderBackdrop, "Every window captures before the shared page is released")
            XCTAssertEqual(store.current, tab.id)
            XCTAssertEqual(store.lockedPageFolder?.id, folder.id)
            XCTAssertNil(store.active)
            XCTAssertTrue(store.accessibleTabs.isEmpty)
        }
        first.unlockFolder(folder.id)
        XCTAssertEqual(first.active?.id, tab.id)
        XCTAssertEqual(second.active?.id, tab.id)
    }

    func testLockedTodayTabsAreExcludedFromBulkSelectionAndParentArchive() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        let secret = store.newBlankTab(focus: false)
        let publicTab = store.newBlankTab(focus: false)
        let outer = Folder(name: "Outer")
        let inner = try protected(Folder(name: "Private"))
        store.todayShape = Pins(entries: [.init(row: .folder(outer), parent: nil),
                                         .init(row: .folder(inner), parent: outer.id),
                                         .init(row: .tab(secret.id.uuidString), parent: inner.id),
                                         .init(row: .tab(publicTab.id.uuidString), parent: nil)])
        store.current = publicTab.id
        store.selectAllTabs()
        XCTAssertEqual(store.selectedTabs.map(\.id), [publicTab.id])
        store.archiveFolder(outer.id, in: \.todayShape)
        XCTAssertTrue(store.tabs.contains { $0.id == secret.id })
        XCTAssertEqual(store.todayShape.spot(of: secret.id.uuidString)?.parent, inner.id)
    }

    func testClosingATabPassesOverALockedFolderToTheNextOne() throws {
        for bulk in [false, true] {
            TestEnvironment.prepare()
            let store = TabStore(profileID: UUID(), session: [])
            defer { cleanUp(store) }
            let above = store.newBlankTab(focus: false)
            let shown = store.newBlankTab(focus: false)
            let secret = store.newBlankTab(focus: false)
            let below = store.newBlankTab(focus: false)
            let folder = try protected(Folder(name: "Private"))
            store.todayShape = Pins(entries: [.init(row: .tab(above.id.uuidString)),
                                             .init(row: .tab(shown.id.uuidString)),
                                             .init(row: .folder(folder)),
                                             .init(row: .tab(secret.id.uuidString), parent: folder.id),
                                             .init(row: .tab(below.id.uuidString))])
            store.current = shown.id
            if bulk { store.archiveToday([shown.id]) } else { store.close(shown.id) }
            XCTAssertEqual(store.current, below.id, "not an empty window while other tabs are open")
            if bulk { store.archiveToday([below.id]) } else { store.close(below.id) }
            XCTAssertEqual(store.current, above.id)
        }
    }

    func testLockedPaneCannotRenderThroughAnotherPaneOfSplit() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        let secret = store.newBlankTab(focus: false, as: .pinned)
        let publicTab = store.newBlankTab(focus: false)
        let folder = try protected(Folder(name: "Private"))
        store.pins = Pins(entries: [.init(row: .folder(folder), parent: nil),
                                   .init(row: .tab(secret.id.uuidString), parent: folder.id)])
        store.splits = [Split(tabs: [secret.id, publicTab.id])!.focusing(publicTab.id)]
        store.current = publicTab.id
        XCTAssertEqual(store.lockedPageFolder?.id, folder.id)
        XCTAssertNil(store.activeSplit)
        XCTAssertFalse(store.onScreenTabs.contains { $0.id == secret.id })
        // Nothing can join a split nobody can see, so nothing is made to join it either.
        store.addSplit()
        store.openLinkInSplit(URL(string: "about:blank")!, beside: publicTab.id)
        XCTAssertEqual(store.tabs.map(\.id), [secret.id, publicTab.id])
    }

    func testExtensionCannotReadOrNavigatePreviouslyRetainedLockedTab() async throws {
        TestEnvironment.prepare()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"manifest_version":3,"name":"Folder test","version":"1.0"}"#.utf8)
            .write(to: directory.appendingPathComponent("manifest.json"))
        let webExtension = try await WKWebExtension(resourceBaseURL: directory)
        let context = WKWebExtensionContext(for: webExtension)
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        let tab = store.newBlankTab(focus: false, as: .pinned)
        tab.open(URL(string: "https://secret.example")!, parked: nil)
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(tab.id.uuidString, into: folder.id)
        let adapter = ExtTab(tab, in: store)
        store.lockFolder(folder.id)
        XCTAssertTrue(ExtWindow(store).tabs(for: context).isEmpty)
        XCTAssertNil(adapter.url(for: context))
        XCTAssertNil(adapter.title(for: context))
        XCTAssertNil(adapter.webView(for: context))
        XCTAssertFalse(adapter.shouldGrantPermissionsOnUserGesture(for: context))
        var error: Error?
        adapter.loadURL(URL(string: "https://leak.example")!, for: context) { error = $0 }
        XCTAssertNotNil(error)
        XCTAssertNil(tab.existingWeb)
        do {
            try await adapter.activate(for: context)
            XCTFail("A retained extension adapter cannot activate a protected tab")
        } catch {}
    }

    func testDefaultUnlockStaysInPageUntilEmbeddedAuthenticationStarts() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        store.folderAuthentication = FolderAuthentication()
        store.folderAuthentication.inlineAvailable = { true }
        Prefs.folderUnlockMethod = .touchID
        let tab = store.newBlankTab(focus: false, as: .pinned)
        let folder = store.pins.newFolder(named: "Private")!
        store.pins.move(tab.id.uuidString, into: folder.id)
        store.lockFolder(folder.id)
        var result: Bool?
        store.unlockFolder(folder.id) { result = $0 }
        XCTAssertEqual(store.folderUnlockPage?.id, folder.id)
        XCTAssertNotNil(store.folderUnlockRequest)
        XCTAssertNil(result)
        XCTAssertTrue(store.isTabLocked(tab.id))
        store.runFolderUnlock(using: { _, reply in reply(false); return nil }) { _ in }
        XCTAssertTrue(store.isTabLocked(tab.id))
        XCTAssertNotNil(store.folderUnlockRequest, "A failed attempt stays inline for retry")
        store.runFolderUnlock(using: { _, reply in reply(true); return nil }) { _ in }
        XCTAssertEqual(result, true)
        XCTAssertNil(store.folderUnlockRequest)
        XCTAssertFalse(store.isTabLocked(tab.id))
    }

    func testCancellingInlineUnlockRejectsLateAuthentication() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        store.folderAuthentication = FolderAuthentication()
        store.folderAuthentication.inlineAvailable = { true }
        Prefs.folderUnlockMethod = .touchID
        let folder = store.pins.newFolder(named: "Private")!
        store.lockFolder(folder.id)
        var result: Bool?
        store.unlockFolder(folder.id) { result = $0 }
        var finish: FolderAuthentication.Reply?
        store.runFolderUnlock(using: { _, reply in finish = reply; return nil }) { _ in }
        store.cancelFolderUnlock()
        finish?(true)
        XCTAssertEqual(result, false)
        XCTAssertNil(store.folderUnlockRequest)
        XCTAssertTrue(store.isFolderLocked(folder.id))
    }

    func testInlineControlRetiresSuccessfulContextEvenWhenNestedPageStaysMounted() {
        let control = FolderUnlockControl()
        let authenticated = control.context
        control.finish(true)
        XCTAssertFalse(control.context === authenticated)
        var error: NSError?
        XCTAssertFalse(authenticated.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error))
        XCTAssertEqual(error?.code, LAError.invalidContext.rawValue)
        let failed = control.context
        control.finish(false)
        XCTAssertFalse(control.context === failed)
        XCTAssertTrue(control.failed)
        let cancelled = control.context
        control.cancel()
        XCTAssertFalse(control.context === cancelled)
        XCTAssertFalse(control.failed)
        XCTAssertFalse(control.authenticating)
        error = nil
        XCTAssertFalse(cancelled.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error))
        XCTAssertEqual(error?.code, LAError.invalidContext.rawValue)
    }

    func testInlineControlAutomaticallyStartsOncePerLockedFolder() {
        let control = FolderUnlockControl()
        let folder = UUID()
        XCTAssertFalse(control.beginAutomaticUnlock(for: folder, usingInline: false))
        XCTAssertTrue(control.beginAutomaticUnlock(for: folder, usingInline: true))
        XCTAssertTrue(control.authenticating)
        XCTAssertFalse(control.beginAutomaticUnlock(for: folder, usingInline: true))
        control.finish(false)
        XCTAssertFalse(control.beginAutomaticUnlock(for: folder, usingInline: true),
                       "A failed attempt must wait for an explicit retry rather than loop")
        let retired = control.context
        control.cancel()
        XCTAssertTrue(control.beginAutomaticUnlock(for: UUID(), usingInline: true))
        XCTAssertFalse(control.context === retired, "A different locked folder needs a fresh context")
        XCTAssertFalse(control.failed)
        control.cancel(leavingPage: true)
        XCTAssertTrue(control.beginAutomaticUnlock(for: folder, usingInline: true),
                      "Returning to a locked page should listen again")
    }

    func testInlineControlIgnoresCompletionFromReplacedAttempt() {
        let control = FolderUnlockControl()
        let first = UUID()
        XCTAssertTrue(control.beginAutomaticUnlock(for: first, usingInline: true))
        let retired = control.context
        control.cancel()
        XCTAssertTrue(control.beginAutomaticUnlock(for: UUID(), usingInline: true))
        let active = control.context
        control.finish(false, from: retired)
        XCTAssertTrue(control.context === active)
        XCTAssertTrue(control.authenticating)
        XCTAssertFalse(control.failed)
        control.finish(true, from: active)
        XCTAssertFalse(control.authenticating)
    }

    func testUnavailableTouchIDAndSystemPreferenceOpenNativeAuthenticationDirectly() {
        TestEnvironment.prepare()
        let previous = Prefs.folderUnlockMethod
        defer { Prefs.folderUnlockMethod = previous }
        for (available, method) in [(false, FolderUnlockMethod.touchID), (true, .system)] {
            let store = TabStore(profileID: UUID(), session: [])
            defer { cleanUp(store) }
            let authentication = FolderAuthentication()
            authentication.inlineAvailable = { available }
            var nativeRequests = 0
            authentication.systemAuthenticator = { _, reply in
                nativeRequests += 1
                reply(true)
                return nil
            }
            store.folderAuthentication = authentication
            Prefs.folderUnlockMethod = method
            let folder = store.pins.newFolder(named: "Private")!
            store.lockFolder(folder.id)
            var result: Bool?
            store.unlockFolder(folder.id) { result = $0 }
            XCTAssertEqual(nativeRequests, 1)
            XCTAssertEqual(result, true)
            XCTAssertNil(store.folderUnlockRequest, "Native authentication needs no second inline action")
            XCTAssertFalse(store.isFolderLocked(folder.id))
        }
    }

    func testSwitchingToSystemCompletesAnAlreadyPresentedInlineRequest() {
        TestEnvironment.prepare()
        let previous = Prefs.folderUnlockMethod
        defer { Prefs.folderUnlockMethod = previous }
        let store = TabStore(profileID: UUID(), session: [])
        defer { cleanUp(store) }
        let authentication = FolderAuthentication()
        authentication.inlineAvailable = { true }
        authentication.systemAuthenticator = { _, reply in reply(true); return nil }
        store.folderAuthentication = authentication
        let folder = store.pins.newFolder(named: "Private")!
        store.lockFolder(folder.id)
        Prefs.folderUnlockMethod = .touchID
        var inlineResult: Bool?
        store.unlockFolder(folder.id) { inlineResult = $0 }
        XCTAssertNotNil(store.folderUnlockRequest)
        Prefs.folderUnlockMethod = .system
        var nativeResult: Bool?
        store.unlockFolder(folder.id) { nativeResult = $0 }
        XCTAssertEqual(inlineResult, true)
        XCTAssertEqual(nativeResult, true)
        XCTAssertNil(store.folderUnlockRequest)
        XCTAssertNil(store.folderUnlockPage)
    }

    private func cleanUp(_ store: TabStore) {
        store.tabs.forEach { $0.tearDown() }
        TabStore.all.removeAll { $0 === store }
        Store.forget(store.profileID)
    }
}
