import AppKit
import WebKit
import XCTest
@testable import vane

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
        try await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    /// A browser window as the host counts one: a store with a window, not parked.
    private func browser(private isPrivate: Bool = false) -> TabStore {
        let store = TabStore(isPrivate: isPrivate, profileID: profile, session: [])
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

    func testAnExtensionGroupsTodayTabsIntoItsOwnFolders() async throws {
        let store = browser()
        let a = store.newBlankTab(), b = store.newBlankTab(), c = store.newBlankTab(), d = store.newBlankTab()
        let pinned = store.newBlankTab(as: .pinned)
        // The user's own folder, holding `c`.
        let mine = try XCTUnwrap(store.newFolder(from: c.id, in: \.todayShape))
        store.renamingFolder = nil
        store.todayShape.edit(folder: mine.id) { $0.name = "Mine" }

        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        XCTAssertEqual((host.entries.first?.compatibility ?? []).filter { $0.hasPrefix("tabGroups") }.count, 1)
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }

        // Tab ids by Vane tab, through the index WebKit reports.
        _ = try await run("""
            window.events = [];
            for (const name of ['Created', 'Updated', 'Removed', 'Moved'])
              chrome.tabGroups['on' + name].addListener(group => events.push(name + ':' + group.id + ':' + group.title));
            window.ids = (await chrome.tabs.query({})).sort((x, y) => x.index - y.index).map(tab => tab.id);
            window.failure = promise => promise.then(() => 'resolved', error => error.message);
            return 'ready';
            """, in: page)
        func id(_ tab: Tab) throws -> String {
            String(try XCTUnwrap(store.accessibleTabs.firstIndex { $0 === tab }))
        }
        let (ia, ib, ic, id_, ip) = (try id(a), try id(b), try id(c), try id(d), try id(pinned))

        // Grouping makes a folder the extension owns, beside the tab, holding both tabs.
        let made = try await run("return String(await chrome.tabs.group({tabIds: [ids[\(ia)], ids[\(ib)]]}))", in: page)
        let number = try XCTUnwrap(made.flatMap(Int.init))
        let owned = try XCTUnwrap(store.todayShape.entries.compactMap(\.folder).first { $0.extensionOwner != nil })
        XCTAssertEqual(host.tabGroups.number(for: owned.id), number)
        XCTAssertEqual(store.todayShape.tabs(in: owned.id), [a.id.uuidString, b.id.uuidString])
        XCTAssertEqual(store.todayShape.folder(holding: c.id.uuidString)?.id, mine.id, "The user's folder is untouched")
        XCTAssertEqual(store.tabs.count, 5, "Bridge requests never become tabs")

        // Update and read back, in Chrome's shapes.
        let updated = try await run("""
            const group = await chrome.tabGroups.update(\(number), {title: 'Claude', color: chrome.tabGroups.Color.ORANGE, collapsed: true});
            const windowId = (await chrome.tabs.get(ids[\(ia)])).windowId;
            const got = await chrome.tabGroups.get(\(number));
            return JSON.stringify([group.title, group.color, group.collapsed, group.windowId === windowId, got.title, got.shared]);
            """, in: page)
        XCTAssertEqual(updated, #"["Claude","orange",true,true,"Claude",false]"#)
        XCTAssertEqual(store.todayShape.folder(owned.id)?.name, "Claude")
        XCTAssertEqual(store.todayShape.folder(owned.id)?.collapsed, true)
        XCTAssertEqual(store.todayShape.folder(owned.id)?.groupColor, "orange")

        // Tabs carry their group; queries filter on it; the user's folder is a group too.
        let membership = try await run("""
            const inGroup = (await chrome.tabs.query({groupId: \(number)})).map(tab => tab.id).sort((x, y) => x - y);
            const loose = (await chrome.tabs.query({groupId: chrome.tabGroups.TAB_GROUP_ID_NONE})).map(tab => tab.id);
            const all = await chrome.tabGroups.query({});
            const titled = await chrome.tabGroups.query({title: 'Cla*', color: 'orange'});
            return JSON.stringify([(await chrome.tabs.get(ids[\(ia)])).groupId === \(number),
              JSON.stringify(inGroup) === JSON.stringify([ids[\(ia)], ids[\(ib)]].sort((x, y) => x - y)),
              loose.includes(ids[\(id_)]) && loose.includes(ids[\(ip)]) && !loose.includes(ids[\(ic)]),
              all.map(group => group.title).sort(), titled.length]);
            """, in: page)
        XCTAssertEqual(membership, #"[true,true,true,["Claude","Mine"],1]"#)

        // The user's folder and the pinned row stay the user's.
        let refused = try await run("""
            const mine = (await chrome.tabs.get(ids[\(ic)])).groupId;
            return [await failure(chrome.tabGroups.update(mine, {title: 'Taken'})),
                    await failure(chrome.tabs.group({tabIds: ids[\(ic)]})),
                    await failure(chrome.tabs.group({tabIds: ids[\(id_)], groupId: mine})),
                    await failure(chrome.tabs.ungroup(ids[\(ic)])),
                    await failure(chrome.tabs.group({tabIds: ids[\(ip)]})),
                    await failure(chrome.tabGroups.update(\(number), {color: 'beige'})),
                    await failure(chrome.tabGroups.get(9999))].join('\\n');
            """, in: page)
        let user = "“Mine” is a folder the user made. Extensions may change only the folders extensions made."
        XCTAssertEqual(refused?.components(separatedBy: "\n"), [
            user, user, user, user,
            "Vane groups only Today tabs. Pinned tabs and Favourites stay where the user put them.",
            "Invalid color: beige.", "No group with id: 9999."])
        XCTAssertEqual(store.todayShape.folder(mine.id)?.name, "Mine")
        XCTAssertEqual(store.todayShape.tabs(in: mine.id), [c.id.uuidString])
        XCTAssertEqual(pinned.kind, .pinned)

        // Adding to the group, moving it to the end of Today, then emptying it.
        let moved = try await run("""
            await chrome.tabs.group({tabIds: ids[\(id_)], groupId: \(number)});
            const group = await chrome.tabGroups.move(\(number), {index: -1});
            return String(group.id);
            """, in: page)
        XCTAssertEqual(moved, String(number))
        XCTAssertEqual(store.todayShape.tabs(in: owned.id).count, 3)
        XCTAssertEqual(store.tabs.last?.kind, .today)
        XCTAssertTrue(store.todayShape.tabs(in: owned.id).contains(try XCTUnwrap(store.tabs.last).id.uuidString),
                      "The group's tabs are last in the strip")
        let emptied = try await run("""
            await chrome.tabs.ungroup([ids[\(ia)], ids[\(ib)]]);
            const left = await chrome.tabGroups.get(\(number)).then(() => 'kept', () => 'gone');
            await chrome.tabs.ungroup(ids[\(id_)]);
            return left + '|' + await failure(chrome.tabGroups.get(\(number)));
            """, in: page)
        XCTAssertEqual(emptied, "kept|No group with id: \(number).")
        XCTAssertNil(store.todayShape.folder(owned.id), "An extension's empty folder goes, as an empty group does")
        XCTAssertEqual(store.todayShape.folder(mine.id)?.name, "Mine", "The user's folder stays")
        XCTAssertEqual(store.tabs.count, 5)

        try await wait("events") {
            (try await run("return events.join(',')", in: page))?.contains("Removed:\(number)") == true
        }
        let events = try await run("return events.join(',')", in: page)
        XCTAssertEqual(events, "Created:\(number):Group Fixture,Updated:\(number):Claude,Moved:\(number):Claude,Removed:\(number):Claude")

        // A tab of a private window is not this profile's to group.
        let privateStore = browser(private: true)
        let secret = privateStore.newBlankTab()
        XCTAssertFalse(context.hasAccessToPrivateData)
        XCTAssertThrowsError(try host.tabGroups.groupable(host.adapter(for: secret, in: privateStore), for: context))
        XCTAssertTrue(privateStore.todayShape.entries.compactMap(\.folder).isEmpty)
    }

    func testAnExtensionsGroupsShareOneFolderOnlyWhenAsked() async throws {
        let store = browser()
        let a = store.newBlankTab(), b = store.newBlankTab(), c = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }
        _ = try await run("window.ids = (await chrome.tabs.query({})).sort((x, y) => x.index - y.index).map(tab => tab.id); return 'ready'", in: page)
        func index(_ tab: Tab) throws -> Int { try XCTUnwrap(store.accessibleTabs.firstIndex { $0 === tab }) }
        let (ia, ib, ic) = (try index(a), try index(b), try index(c))

        // One session: one folder, at the top level.
        _ = try await run("return String(await chrome.tabs.group({tabIds: [ids[\(ia)]]}))", in: page)
        XCTAssertEqual(store.todayShape.entries.compactMap(\.folder).count, 1)

        // Each further session is a group of its own, and by default a folder of its own.
        let groups = try await run("""
            await chrome.tabs.group({tabIds: [ids[\(ib)]]});
            await chrome.tabs.group({tabIds: [ids[\(ic)]]});
            return JSON.stringify((await chrome.tabGroups.query({})).length);
            """, in: page)
        XCTAssertEqual(groups, "3")
        func tops() -> Int { store.todayShape.entries.filter { $0.folder != nil && $0.parent == nil }.count }
        XCTAssertEqual(tops(), 3)

        // Kept in one folder, they go inside one named for the extension, which is no group.
        let owner = try XCTUnwrap(context.baseURL.host)
        defer { UserDefaults.vane.removeObject(forKey: ExtensionTabGroups.gathersKey + "." + owner) }
        ExtensionTabGroups.setGathers(true, owner: owner, name: "Group Fixture")
        let kept = try await run("return JSON.stringify((await chrome.tabGroups.query({})).length)", in: page)
        XCTAssertEqual(kept, "3", "The shared folder is no group")
        let folders = store.todayShape.entries.filter { $0.folder != nil }
        let home = try XCTUnwrap(folders.first { $0.parent == nil })
        XCTAssertEqual(tops(), 1)
        XCTAssertEqual(home.folder?.name, "Group Fixture")
        XCTAssertEqual(folders.filter { $0.parent == home.folder?.id }.count, 3)

        // Turned off again, the groups stand apart where the folder was.
        ExtensionTabGroups.setGathers(false, owner: owner, name: "Group Fixture")
        XCTAssertEqual(tops(), 3)
        XCTAssertFalse(store.todayShape.entries.compactMap(\.folder).contains { ExtensionTabGroups.isHome($0) })

        // A group whose tab the extension has not driven for a while is dissolved, unless the
        // user said not to; a group it never drove is left alone.
        // c's group says Claude is still working in it, so it stays however long that takes.
        let working = try XCTUnwrap(store.todayShape.folder(holding: c.id.uuidString))
        store.todayShape.edit(folder: working.id) { $0.name = "\u{231B} " + $0.name }
        let stale: [Tab.ID: (owner: String, at: Date)] = [a.id: (owner, .distantPast), b.id: (owner, .now), c.id: (owner, .distantPast)]
        UserDefaults.vane.set(false, forKey: ExtensionTabGroups.dissolvesKey + "." + owner)
        host.tabGroups.dissolveIdle(used: stale, after: 60, contexts: host.installed)
        XCTAssertEqual(tops(), 3)
        UserDefaults.vane.removeObject(forKey: ExtensionTabGroups.dissolvesKey + "." + owner)
        host.tabGroups.dissolveIdle(used: stale, after: 60, contexts: host.installed)
        XCTAssertEqual(tops(), 2)
        XCTAssertNil(store.todayShape.folder(holding: a.id.uuidString))
        XCTAssertNotNil(store.todayShape.folder(holding: b.id.uuidString))
        XCTAssertNotNil(store.todayShape.folder(holding: c.id.uuidString))

        // Ungrouping every tab leaves no folder behind.
        _ = try await run("await chrome.tabs.ungroup([ids[\(ia)], ids[\(ib)], ids[\(ic)]]); return 'done'", in: page)
        XCTAssertTrue(store.todayShape.entries.allSatisfy { $0.folder == nil })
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
            "Vane groups only Today tabs. Pinned tabs and Favourites stay where the user put them.", "1",
            prefix + refusal,
            prefix + "Vane groups only Today tabs. Pinned tabs and Favourites stay where the user put them.",
            "undefined|true", "1", "1", "resolved", "resolved", "-1"])
        XCTAssertEqual(store.todayShape.folder(mine.id)?.name, "Mine", "The user's folder stays")
        XCTAssertEqual(store.todayShape.folder(holding: c.id.uuidString)?.id, nested.id)
        XCTAssertNil(store.todayShape.folder(holding: d.id.uuidString), "A refused group moves no tab")
        XCTAssertEqual(pinned.kind, .pinned)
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
            return typeof chrome.tabGroups + '|' + typeof chrome.tabs.group + '|' + await chrome.tabs.create({url: chrome.runtime.getURL('/__vane_tab_groups__?op=get&groupId=1')})
                .then(() => 'answered', error => error.message);
            """, in: page)
        XCTAssertEqual(denied, "undefined|undefined|Invalid call to tabs.create(). This extension has not requested the tabGroups permission.")
        XCTAssertEqual(store.tabs.count, 1)
    }
}
