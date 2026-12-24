import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// `chrome.tabGroups`, `tabs.group` and `tabs.ungroup` are Vane's own, over Today's
/// folders: a script in the extension's worker and pages, and requests the host intercepts.
@MainActor final class ExtensionTabGroupsTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-tab-groups-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Group Fixture","version":"1.0","permissions":["tabGroups"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data().write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        for store in TabStore.all.filter({ $0.profileID == profile || $0.isPrivate }) {
            store.window = nil
            store.everyTab.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        windows.forEach { $0.close() }
        windows.removeAll()
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ script: String, in page: WKWebView) async throws -> String? {
        try await page.callAsyncJavaScript("try { " + script + " } catch (error) { return 'threw: ' + error?.message; }",
                                           arguments: [:], in: nil, contentWorld: .page) as? String
    }

    /// A browser window as the host counts one: a store with a window, not parked.
    private func browser(private isPrivate: Bool = false, space: Space? = nil) -> TabStore {
        let store = TabStore(isPrivate: isPrivate, profileID: profile, space: space, session: [])
        let window = NSWindow(contentRect: NSRect(x: 120, y: 150, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        windows.append(window)
        return store
    }

    private func page(_ context: WKWebExtensionContext) async throws -> WKWebView {
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        return page
    }

    func testBridgeRequestsBelongToTheOwningExtensionOnly() throws {
        let base = URL(string: "webkit-extension://abc/")!
        let request = try XCTUnwrap(ExtensionDebuggerAPI.Request(
            URL(string: "webkit-extension://abc/__vane_tab_groups__?op=update&groupId=3&title=Two+words"), base: base,
            path: ExtensionTabGroupsAPI.bridgePath))
        XCTAssertEqual(request.operation, "update")
        XCTAssertEqual(request.values["title"], "Two words")
        XCTAssertNil(ExtensionDebuggerAPI.Request(URL(string: "webkit-extension://abc/__vane_tab_groups__?op=get"), base: base),
                     "Not the debugger's")
        XCTAssertNil(ExtensionDebuggerAPI.Request(URL(string: "webkit-extension://other/__vane_tab_groups__?op=get"), base: base,
                                                  path: ExtensionTabGroupsAPI.bridgePath))
        XCTAssertTrue(ExtensionTabGroupsAPI.declared(["manifest_version": 3, "permissions": ["tabGroups"]]))
        XCTAssertFalse(ExtensionTabGroupsAPI.declared(["manifest_version": 3, "optional_permissions": ["tabGroups"]]))
        XCTAssertFalse(ExtensionTabGroupsAPI.declared(["manifest_version": 2, "permissions": ["tabGroups"]]))
        // Saved before groups existed, a folder still decodes, as the user's own.
        let old = try JSONDecoder().decode(Folder.self, from: Data(#"{"id":"\#(UUID().uuidString)","name":"Old","icon":"folder","collapsed":false}"#.utf8))
        XCTAssertNil(old.extensionOwner)
        XCTAssertNil(old.groupColor)
    }

    func testAnExtensionNeverEmptiesTheUsersFolderAndMovesLikeChrome() async throws {
        let store = browser()
        let pinned = store.newBlankTab(as: .pinned)
        let a = store.newBlankTab(), b = store.newBlankTab(), c = store.newBlankTab(), d = store.newBlankTab()
        let e = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        // The user's folder holds only an extension's folder, which holds `c`.
        let mine = try XCTUnwrap(store.newFolder(from: c.id, in: \.todayShape))
        store.renamingFolder = nil
        var shape = store.todayShape
        shape.edit(folder: mine.id) { $0.name = "Mine" }
        let nested = try XCTUnwrap(shape.newFolder(named: "Nested", next: c.id.uuidString))
        shape.edit(folder: nested.id) { $0.extensionOwner = context.baseURL.host; $0.groupColor = "grey" }
        shape.move(c.id.uuidString, into: nested.id)
        store.todayShape = shape
        store.applyOrder(.today)
        XCTAssertEqual(store.todayShape.folder(holding: c.id.uuidString)?.id, nested.id)
        XCTAssertEqual(store.todayShape.tabs(in: mine.id), [c.id.uuidString])
        XCTAssertEqual(store.accessibleTabs.map(\.id), [pinned, a, b, c, d, e].map(\.id))
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }

        let result = try await run("""
            const ids = (await chrome.tabs.query({})).sort((x, y) => x.index - y.index).map(tab => tab.id);
            const [pinned, a, b, c, d, e] = ids;
            const failure = promise => promise.then(() => 'resolved', error => error.message);
            const groupOf = async id => (await chrome.tabs.get(id)).groupId;
            const nested = await groupOf(c);
            const group = await chrome.tabs.group({tabIds: [a, b]});
            const out = [];
            // Chrome's index is where the group's first tab ends up, either way.
            await chrome.tabGroups.move(group, {index: 3});
            out.push((await chrome.tabs.get(a)).index, (await chrome.tabs.get(b)).index);
            await chrome.tabGroups.move(group, {index: 1});
            out.push((await chrome.tabs.get(a)).index, (await chrome.tabs.get(b)).index);
            // Nothing an extension does may empty the user's folder, or half-happen.
            out.push(await failure(chrome.tabGroups.move(nested, {index: -1})),
                     await failure(chrome.tabs.group({tabIds: c, groupId: group})),
                     await failure(chrome.tabs.group({tabIds: [d, c], groupId: group})),
                     await failure(chrome.tabs.group({tabIds: [d, pinned]})), await groupOf(d) === -1);
            // A callback that fails reads runtime.lastError, set by WebKit, and only inside.
            out.push(await new Promise(done => chrome.tabGroups.move(nested, {index: -1},
                       moved => done(String(moved) + '|' + chrome.runtime.lastError?.message))),
                     await new Promise(done => chrome.tabs.group({tabIds: [d, pinned]},
                       made => done(String(made) + '|' + chrome.runtime.lastError?.message))),
                     await new Promise(done => chrome.tabs.get(2147483647, tab => done(String(tab) + '|' + Boolean(chrome.runtime.lastError)))),
                     chrome.runtime.lastError === null,
                     await new Promise(done => chrome.tabGroups.get(group, got => done(got.id === group && chrome.runtime.lastError === null))));
            // Ungrouping a tab in no group, or one that cannot be grouped, does nothing.
            out.push(await failure(chrome.tabs.ungroup([pinned, d])), await failure(chrome.tabs.ungroup([pinned, a])),
                     await groupOf(a));
            return JSON.stringify(out);
            """, in: page)
        let out = try XCTUnwrap(result.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Any] })
        let refusal = "That would empty “Mine”, a folder the user made."
        let prefix = "undefined|Invalid call to tabs.create(). "
        XCTAssertEqual(out.map { "\($0)" }, [
            "3", "4", "1", "2", refusal, refusal, refusal,
            "Extensions may group and move only Today tabs. Pinned tabs and Favourites stay where the user put them.", "1",
            prefix + refusal,
            prefix + "Extensions may group and move only Today tabs. Pinned tabs and Favourites stay where the user put them.",
            "undefined|true", "1", "1", "resolved", "resolved", "-1"])
        XCTAssertEqual(store.todayShape.folder(mine.id)?.name, "Mine", "The user's folder stays")
        XCTAssertEqual(store.todayShape.folder(holding: c.id.uuidString)?.id, nested.id)
        XCTAssertNil(store.todayShape.folder(holding: d.id.uuidString), "A refused group moves no tab")
        XCTAssertEqual(pinned.kind, .pinned)
    }

    /// Windows on one Space share its folders, so a group moves to another such window as
    /// within its own; a window on another Space is refused.
    func testAGroupMovesToAWindowOnItsSpaceOnly() async throws {
        let spaces = [Space(name: "Shared", profileID: profile), Space(name: "Other", profileID: profile)]
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: profile))
        let first = browser(space: spaces[0]), second = browser(space: spaces[0]), other = browser(space: spaces[1])
        addTeardownBlock { @MainActor [profile] in
            for store in [first, second, other] { SharedTabs.release(store.everyTab) }
            for space in spaces { TabStore.forgetShape(space: space.id, profileID: profile) }
            try? FileManager.default.removeItem(at: ProfileManager.spacesURL(for: profile, in: Store.directory))
        }
        _ = first.newBlankTab()
        _ = first.newBlankTab()
        _ = other.newBlankTab()
        SharedTabs.flush()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }

        let result = try await run("""
            // The shared Space's windows show two tabs; the other Space's, one.
            const windows = await chrome.windows.getAll({populate: true});
            const group = await chrome.tabs.group({tabIds: [windows.find(window => window.tabs.length === 2).tabs[0].id]});
            const out = [];
            let last;
            for (const window of windows)
              out.push(await chrome.tabGroups.move(group, {windowId: window.id, index: -1})
                .then(moved => { last = window.id; return moved.windowId === window.id ? 'moved' : 'wrong window'; }, error => error.message));
            out.sort();
            out.push((await chrome.tabGroups.get(group)).windowId === last);
            return JSON.stringify(out);
            """, in: page)
        XCTAssertEqual(result, #"["That window shows another Space; Vane cannot move tab groups between Spaces.","moved","moved",true]"#)
    }

    func testAnUnlockedTouchIDFolderIsNeverAGroup() throws {
        let store = browser()
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        let a = store.newBlankTab()
        var shape = store.todayShape
        let made = try XCTUnwrap(shape.newFolder(named: "Session", next: a.id.uuidString))
        shape.edit(folder: made.id) { $0.extensionOwner = "fixture"; $0.groupColor = "grey" }
        shape.move(a.id.uuidString, into: made.id)
        store.todayShape = shape
        store.applyOrder(.today)
        store.lockFolder(made.id)
        store.unlockFolder(made.id)
        XCTAssertFalse(store.isFolderLocked(made.id))
        let groups = ExtensionTabGroups(profileID: profile)
        groups.dissolveIdle(used: [a.id: (owner: "fixture", at: .distantPast)], after: 60, contexts: [])
        XCTAssertEqual(store.todayShape.folder(made.id)?.requiresAuthentication, true,
                       "dissolving an unlocked Touch ID folder would drop its lock for good")
        XCTAssertThrowsError(try groups.groupable(a, in: store), "moving its tab out would leave the lock behind")
    }

    func testAnUnlockedTouchIDFolderKeepsItsRowsFromExtensions() async throws {
        let store = browser()
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        let pinned = store.newBlankTab(focus: false, as: .pinned), today = store.newBlankTab(focus: false)
        let free = store.newBlankTab(focus: false)
        let pins = try XCTUnwrap(store.pins.newFolder(named: "Private"))
        store.pins.move(pinned.id.uuidString, into: pins.id)
        let session = try XCTUnwrap(store.todayShape.newFolder(named: "Private too", next: today.id.uuidString))
        store.todayShape.move(today.id.uuidString, into: session.id)
        for id in [pins.id, session.id] { store.lockFolder(id); store.unlockFolder(id) }
        XCTAssertFalse(store.isTabLocked(pinned.id))
        func refused(_ message: String, _ change: @MainActor () async throws -> Void) async {
            do { try await change(); XCTFail(message) } catch {}
        }
        await refused("unpinning") { try await ExtTab(pinned, in: store).setPinned(false, for: context) }
        await refused("pinning") { try await ExtTab(today, in: store).setPinned(true, for: context) }
        await refused("closing a pin with no page left") { try await ExtTab(pinned, in: store).close(for: context) }
        XCTAssertEqual(pinned.kind, .pinned)
        XCTAssertEqual(today.kind, .today)
        XCTAssertEqual(store.pins.folder(holding: pinned.id.uuidString)?.id, pins.id)
        XCTAssertEqual(store.todayShape.folder(holding: today.id.uuidString)?.id, session.id)
        try await ExtTab(free, in: store).setPinned(true, for: context)
        XCTAssertEqual(free.kind, .pinned)
    }

    func testAGroupDissolvesAfterTheTimePickedForItsExtension() throws {
        let store = browser()
        let a = store.newBlankTab()
        var shape = store.todayShape
        let made = try XCTUnwrap(shape.newFolder(named: "Session", next: a.id.uuidString))
        shape.edit(folder: made.id) { $0.extensionOwner = "fixture"; $0.groupColor = "grey" }
        shape.move(a.id.uuidString, into: made.id)
        store.todayShape = shape
        store.applyOrder(.today)
        let key = ExtensionTabGroups.dissolveAfterKey + ".fixture"
        defer { UserDefaults.vane.removeObject(forKey: key) }
        let groups = ExtensionTabGroups(profileID: profile)
        let used: [Tab.ID: (owner: String, at: Date)] = [a.id: (owner: "fixture", at: Date(timeIntervalSinceNow: -5 * 60))]
        UserDefaults.vane.set(TimeInterval(30 * 60), forKey: key)
        groups.dissolveIdle(used: used, after: 60, contexts: [])
        XCTAssertNotNil(store.todayShape.folder(made.id), "5 minutes idle is short of the 30 picked")
        UserDefaults.vane.set(TimeInterval(60), forKey: key)
        groups.dissolveIdle(used: used, after: 30 * 60, contexts: [])
        XCTAssertNil(store.todayShape.folder(made.id), "5 minutes idle is past the 1 picked")
        XCTAssertTrue(store.tabs.contains { $0.id == a.id }, "its tab stays")
    }

    /// `tabs` is agreed to at install and, as in Chrome, is enough for the address and title of
    /// every tab, for grouping them and for moving them. It never asks for the sites open.
    func testTheTabsPermissionAloneReadsGroupsAndMovesTabs() async throws {
        try Data(#"{"manifest_version":3,"name":"Group Fixture","version":"1.0","permissions":["tabs"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let store = browser()
        for (index, name) in ["P", "A", "B", "C", "D"].enumerated() {
            let tab = store.newBlankTab(focus: false, as: index == 0 ? .pinned : .today)
            tab.park(url: URL(string: "https://\(name.lowercased()).tabs.invalid/\(index)")!, Parked(title: name))
        }
        _ = store.newBlankTab()          // WebKit lists no tabs of a window that shows none
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let ask = ExtensionHooks.askAccess
        var asked = false
        ExtensionHooks.askAccess = { _, _ in asked = true; return false }
        defer { ExtensionHooks.askAccess = ask }
        let page = try await page(context)
        defer { page.stopLoading() }
        let result = try await run("""
            const strip = async () => (await chrome.tabs.query({})).sort((x, y) => x.index - y.index);
            const names = tabs => tabs.map(tab => tab.title).filter(title => title.length === 1), order = async () => names(await strip()).join('');
            const failure = promise => promise.then(() => 'resolved', error => error.message);
            const [P, A, B, C, D, blank] = (await strip()).map(tab => tab.id), out = [await order()];
            const a = await chrome.tabs.get(A);
            out.push(a.url, a.groupId, a.discarded, typeof a.lastAccessed);
            for (const filter of [{url: '*://*.tabs.invalid/*'}, {url: ['https://b.tabs.invalid/*', '*://a.tabs.invalid/2']}, {title: '[AB]'},
                                  {title: 'C'}, {groupId: 5}, {discarded: true}])
              out.push(names(await chrome.tabs.query(filter)).sort().join('') || 'none');
            out.push((await chrome.tabs.move(D, {index: 1})).title, await order());
            await chrome.tabs.move([D, A], {index: -1});
            out.push(await order());
            out.push((await failure(chrome.tabs.move(P, {index: 3}))).replace('Invalid call to tabs.move(). ', ''));
            const made = await chrome.tabs.create({index: 2, active: false}), copy = await chrome.tabs.duplicate(B);
            out.push(made.index, copy.index);
            // Closed while showing, the copy would hand over to C, whose load names it anew.
            await chrome.tabs.update(blank, {active: true});
            await chrome.tabs.remove([made.id, copy.id]);
            const group = await chrome.tabs.group({tabIds: [B, C]});
            out.push((await chrome.tabs.query({groupId: group})).map(tab => tab.title).join(''), typeof chrome.tabGroups);
            await chrome.tabs.move(B, {index: 2});
            out.push(await order(), (await chrome.tabs.get(B)).groupId === group);
            await chrome.tabs.move(B, {index: 4});
            out.push(await order(), (await chrome.tabs.get(B)).groupId);
            return JSON.stringify(out);
            """, in: page)
        XCTAssertEqual(result, #"["PABCD","https://a.tabs.invalid/1",-1,true,"number","ABCDP","B","none","C","none","ABCDP","D","PDABC","PBCDA","#
            + #""Extensions may group and move only Today tabs. Pinned tabs and Favourites stay where the user put them.","#
            + #"2,2,"BC","undefined","PCBDA",true,"PCDBA",-1]"#)
        XCTAssertFalse(asked, "nothing here may put up the access dialog")
    }

    func testAnExtensionWithoutThePermissionHasNoTabGroups() async throws {
        try Data(#"{"manifest_version":3,"name":"Group Fixture","version":"1.0","optional_permissions":["tabGroups"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let store = browser()
        _ = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }
        let denied = try await run("""
            return typeof chrome.tabGroups + '|' + await chrome.tabs.create({url: chrome.runtime.getURL('/__vane_tab_groups__?op=get&groupId=1')})
                .then(() => 'answered', error => error.message);
            """, in: page)
        XCTAssertEqual(denied, "undefined|Invalid call to tabs.create(). This extension has not requested the tabGroups permission.")
        XCTAssertEqual(store.tabs.count, 1)
    }
}
