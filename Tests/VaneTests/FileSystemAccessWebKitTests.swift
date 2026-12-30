import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneDevices

/// `showOpenFilePicker`, `showSaveFilePicker` and `showDirectoryPicker` as a real page sees
/// them, in a real tab, on a temporary folder. The fixtures answer the panel and the
/// permission bubble themselves; nothing here shows a window.
@MainActor final class FileSystemAccessWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var profile = UUID()
    private var tabs: [Tab] = []
    private var folder = ""
    private var picks: [URL] = []
    private var requests: [FileSystemAccess.PickRequest] = []
    private var starts: [String?] = []
    private var prompts: [String] = []
    private var answer = NSApplication.ModalResponse.alertFirstButtonReturn

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fsa-web-\(UUID().uuidString)/project")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("src"), withIntermediateDirectories: true)
        folder = try XCTUnwrap(FileAccessDisk.real(made.path))
        try Data("hello".utf8).write(to: URL(fileURLWithPath: folder + "/readme.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder + "/escape", withDestinationPath: "/etc")
        picks = [URL(fileURLWithPath: folder)]
        requests = []; prompts = []; starts = []
        answer = .alertFirstButtonReturn
        FileSystemAccess.pickerForTesting = { [unowned self] request, start in
            requests.append(request); starts.append(start?.path); return picks
        }
        FileSystemAccess.promptForTesting = { [unowned self] mode, name in
            prompts.append("\(mode == .readwrite ? "edit" : "view") \(name)")
            return answer
        }
    }

    override func tearDown() async throws {
        tabs.forEach { $0.tearDown() }
        tabs = []
        FileSystemAccess.pickerForTesting = nil
        FileSystemAccess.promptForTesting = nil
        server.stop()
        server = nil
        try? FileManager.default.removeItem(atPath: (folder as NSString).deletingLastPathComponent)
    }

    private func load(_ path: String, in existing: Tab? = nil) async throws -> Tab {
        let tab = existing ?? Tab(profileID: profile)
        if existing == nil { tabs.append(tab) }
        let url = try server.url(path)
        tab.navigate(to: url)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        return tab
    }

    /// Runs as the body of an async function in the page. WebKit runs it as a user gesture,
    /// which is what a click on an Open button is. A hung promise fails instead of stalling CI.
    /// Each call is one click: WebKit's gesture has no trusted input event to reset the
    /// one-request-per-click flag, so the fixture resets it.
    ///
    /// `whileAnotherScriptEnds` sends a second script right behind the body. It runs at the
    /// body's first `await`, and its own forced gesture ends there. WebKit before 81d9a71bf3
    /// (macOS 26, the CI runners) then wipes every window's activation, as any of Vane's own
    /// scripts can do to a real click. Only a check made before that first `await` holds.
    private func js(_ tab: Tab, _ body: String, whileAnotherScriptEnds: Bool = false) async throws -> String? {
        tab.userInputAt = .now
        _ = try await tab.web.callAsyncJavaScript("\(FileSystemAccess.gestureUsed) = false", arguments: [:], in: nil,
                                                  contentWorld: FileSystemAccess.gestureWorld)
        let source = """
            return await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('file access fixture timed out after: ' + window.step)), 20000))]);
            """
        // The completion-handler forms, so both are sent now and in this order.
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            tab.web.callAsyncJavaScript(source, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value as? String)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
            if whileAnotherScriptEnds { tab.web.evaluateJavaScript("0", in: nil, in: .page) { _ in } }
        }
    }

    private let outcome = "promise => promise.then(value => 'ok:' + value, error => error.constructor.name + ':' + error.name)"

    func testAHandleFromBeforeAReloadIsComparedAndNumbersAreWrittenAsText() async throws {
        picks = [URL(fileURLWithPath: folder + "/notes.txt")]
        let tab = try await load("/fsa")
        let written = try await js(tab, """
            window.notes = await showSaveFilePicker();
            const writer = await notes.createWritable();
            await writer.write(4);
            await writer.write({ type: 'write', data: 2 });
            await writer.close();
            return (await notes.getFile()).text();
            """)
        XCTAssertEqual(written, "42")
        // What a reload leaves of a stored handle: known, but not to be read until the user allows it again.
        FileSystemAccess.endDocument(tabID: tab.id)
        picks = [URL(fileURLWithPath: folder + "/readme.txt")]
        let same = try await js(tab, """
            const [readme] = await showOpenFilePicker();
            return [await notes.isSameEntry(readme), await readme.isSameEntry(notes), await notes.isSameEntry(notes)].join(' ');
            """)
        XCTAssertEqual(same, "false false true")
    }

    func testATabPartWayThroughSavingIsNotPutToSleep() async throws {
        picks = [URL(fileURLWithPath: folder + "/export.bin")]
        let tab = try await load("/fsa")
        _ = try await js(tab, "window.writer = await (await showSaveFilePicker()).createWritable(); await writer.write('half');")
        XCTAssertTrue(DevicesHooks.inUse(tab.id))
        _ = try await js(tab, "await writer.close();")
        XCTAssertFalse(DevicesHooks.inUse(tab.id))
    }

    func testTheFilesOfAFolderAreSavedAllAtOnce() async throws {
        let tab = try await load("/fsa")
        let saved = try await js(tab, """
            const folder = await showDirectoryPicker({ mode: 'readwrite' });
            const writers = await Promise.all(Array.from({ length: 100 }, async (_, i) =>
              (await folder.getFileHandle(i + '.txt', { create: true })).createWritable()));
            await Promise.all(writers.map(async (writer, i) => { await writer.write(String(i)); await writer.close(); }));
            return 'saved';
            """)
        XCTAssertEqual(saved, "saved")
        XCTAssertEqual(try String(contentsOfFile: folder + "/99.txt", encoding: .utf8), "99")
    }

    func testAFolderJustPickedAsksWhenThePageSavesIntoIt() async throws {
        let tab = try await load("/fsa")
        let saved = try await js(tab, """
            const folder = await showDirectoryPicker();
            await Promise.all(['export.txt', 'b.txt', 'c.txt'].map(async name => {
              const writer = await (await folder.getFileHandle(name, { create: true })).createWritable();
              await writer.write('exported'); await writer.close();
            }));
            return 'saved';
            """)
        XCTAssertEqual(saved, "saved")
        XCTAssertEqual(prompts, ["edit project"], "one question for all of them")
        XCTAssertEqual(try String(contentsOfFile: folder + "/export.txt", encoding: .utf8), "exported")
    }

    func testABufferUsedAgainDuringALongWriteIsSavedAsItWas() async throws {
        let target = URL(fileURLWithPath: folder + "/export.bin")
        picks = [target]
        let tab = try await load("/fsa")
        let size = FileSystemAccess.chunk * 2 + 5
        _ = try await js(tab, """
            const writer = await (await showSaveFilePicker()).createWritable();
            await new Promise(done => setTimeout(done));    // the stream has started
            const data = new Uint8Array(\(size)).fill(7), written = writer.write(data);
            data.fill(0);
            structuredClone(data.buffer, { transfer: [data.buffer] });
            await written;
            await writer.close();
            """)
        let disk = try Data(contentsOf: target)
        XCTAssertEqual(disk.count, size)
        XCTAssertTrue(disk.allSatisfy { $0 == 7 })
    }

    func testSaveThenOpenAFileBiggerThanOneMessage() async throws {
        let target = URL(fileURLWithPath: folder + "/drawing.excalidraw")
        picks = [target]
        let tab = try await load("/fsa")
        let size = FileSystemAccess.chunk + 123_457
        let saved = try await js(tab, """
            const name = \(outcome);
            const handle = await showSaveFilePicker({ suggestedName: 'a/b.excalidraw', excludeAcceptAllOption: true,
              types: [{ description: 'Drawing', accept: { 'application/json': ['.excalidraw'] } }] });
            const data = new Uint8Array(\(size));
            for (let i = 0; i < data.length; i++) data[i] = i * 13;
            const writer = await handle.createWritable();
            await writer.write(new Blob([data]));
            await writer.close();
            const aborted = await handle.createWritable({ keepExistingData: true });
            await aborted.truncate(1);
            await aborted.abort();
            window.saved = handle;
            return handle.queryPermission({ mode: 'readwrite' });
            """)
        XCTAssertEqual(saved, "granted")
        // Their own click: WebKit stops carrying the first one's activation across a slow write.
        let invalid = try await js(tab, """
            const name = \(outcome);
            return [await name(showSaveFilePicker({ excludeAcceptAllOption: true })),
                    await name(showOpenFilePicker({ types: [{ accept: { 'nonsense': ['.x'] } }] })),
                    await name(showOpenFilePicker({ id: 'no spaces' }))].join(' ');
            """)
        XCTAssertEqual(invalid, "TypeError:TypeError TypeError:TypeError TypeError:TypeError")
        XCTAssertEqual(requests.first?.suggestedName, "a_b.excalidraw")
        XCTAssertEqual(requests.first?.acceptAll, false)
        let disk = try Data(contentsOf: target)
        XCTAssertEqual(disk.count, size, "an aborted write leaves the file as it was")
        XCTAssertTrue(disk.enumerated().allSatisfy { $0.element == UInt8(truncatingIfNeeded: $0.offset * 13) })

        picks = [target, URL(fileURLWithPath: folder + "/readme.txt")]
        answer = .abort
        let read = try await js(tab, """
            const [handle, other] = await showOpenFilePicker({ multiple: true });
            window.opened = other;
            const file = await handle.getFile();
            const bytes = new Uint8Array(await file.arrayBuffer());
            let intact = bytes.length === \(size);
            for (let i = 0; intact && i < bytes.length; i++) intact = bytes[i] === ((i * 13) & 255);
            return [file instanceof File, file.name, intact, await handle.queryPermission({ mode: 'readwrite' }),
                    await other.queryPermission({ mode: 'readwrite' }),
                    await other.createWritable().then(() => 'writable', error => error.name)].join(' ');
            """)
        // The saved file is the same pick as before, so it keeps this page's edit grant.
        XCTAssertEqual(read, "true drawing.excalidraw true granted prompt NotAllowedError", "an opened file is read-only until asked")
        answer = .alertFirstButtonReturn
        let saving = try await js(tab, "return opened.createWritable().then(async w => { await w.abort(); return 'writable'; }, error => error.name);")
        XCTAssertEqual(saving, "writable", "Saving asks for edit access by itself when there is a click to ask on")
    }

    func testStartInBeatsTheFolderRememberedWithoutAnID() async throws {
        let tab = try await load("/fsa")
        for options in ["{}", "{}", "{ startIn: 'music' }", "{ id: 'a', startIn: 'music' }", "{ id: 'a', startIn: 'music' }"] {
            _ = try await js(tab, "await showDirectoryPicker(\(options)); return '';")
        }
        let music = FileAccessDisk.home + "/Music"
        XCTAssertEqual(starts, [nil, folder, music, music, folder], "Only an id the page named beats startIn")
    }

    func testOnlyAUserGestureCanAskAndFramesHaveNoPickers() async throws {
        server.pages["/eager"] = """
            <iframe srcdoc="<p>frame</p>"></iframe>
            <script>
            window.results = {};
            showDirectoryPicker().then(() => results.api = 'picked', error => results.api = error.name);
            const bridge = webkit.messageHandlers.\(FileSystemAccess.messageName);
            const raw = (key, message) => bridge.postMessage(message).then(reply => results[key] = reply.error ? reply.error[0] : 'ok');
            raw('raw', { op: 'pick', type: 'directory', options: {} });
            raw('forgedToken', { op: 'list', h: { root: 'not-a-grant', path: [] } });
            dispatchEvent(new Event('\(FileSystemAccess.gestureEvent)'));
            raw('forged', { op: 'pick', type: 'directory', options: {} });
            </script>
            """
        let tab = try await load("/eager")
        try await compatibilityWait {
            try await tab.web.evaluateJavaScript("Object.keys(window.results).length") as? Int == 4
        }
        let results = try await tab.web.evaluateJavaScript("JSON.stringify(results, Object.keys(results).sort())") as? String
        XCTAssertEqual(results, #"{"api":"SecurityError","forged":"SecurityError","forgedToken":"NotFoundError","raw":"SecurityError"}"#)
        XCTAssertTrue(requests.isEmpty, "No panel may open without the user asking for it")
        let frame = try await tab.web.evaluateJavaScript("typeof frames[0].showOpenFilePicker + ',' + typeof showOpenFilePicker") as? String
        XCTAssertEqual(frame, "undefined,function", "Only the main frame gets the pickers")

        // A read-only folder: writing needs a separate yes. Not Now leaves it at 'prompt'; Don't Allow is 'denied'.
        answer = .abort
        let denied = try await js(tab, """
            window.dir = await showDirectoryPicker();
            const before = await dir.getFileHandle('new.txt', { create: true }).then(() => 'made', error => error.name);
            const chained = await dir.requestPermission({ mode: 'readwrite' }).then(v => v, error => error.name);
            const second = await showOpenFilePicker().then(() => 'picked', error => error.name);
            return [before, chained, second].join(' ');
            """)
        XCTAssertEqual(denied, "NotAllowedError SecurityError SecurityError", "one click is one picker, and a pick is one question about it")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(prompts.count, 1)
        let later = try await js(tab, "return dir.requestPermission({ mode: 'readwrite' });")
        XCTAssertEqual(later, "prompt")
        answer = .alertThirdButtonReturn
        let refused = try await js(tab, "return dir.requestPermission({ mode: 'readwrite' });")
        XCTAssertEqual(refused, "denied")
        let remembered = try await js(tab, """
            return [await dir.queryPermission({ mode: 'readwrite' }), await dir.requestPermission({ mode: 'readwrite' })].join(' ');
            """)
        XCTAssertEqual(remembered, "denied denied", "Don't Allow is remembered for this document")
        XCTAssertEqual(prompts.count, 3, "and not asked again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/new.txt"))
    }

    func testDroppedFilesAndFoldersGiveHandlesToReadAndAskToChange() async throws {
        server.pages["/drop"] = """
            <body style="margin:0;height:400px"><script>
            window.drops = [];
            ondragover = event => event.preventDefault();
            ondrop = event => {
              event.preventDefault();
              drops.push(Promise.all(Array.from(event.dataTransfer.items, item => item.getAsFileSystemHandle())));
            };
            </script>
            """
        try FileManager.default.createDirectory(atPath: folder + "/twin", withIntermediateDirectories: true)
        try Data("twin".utf8).write(to: URL(fileURLWithPath: folder + "/twin/readme.txt"))
        let tab = try await load("/drop")
        tab.web.setFrameSize(NSSize(width: 400, height: 400))
        XCTAssertTrue(FileManager.default.createFile(atPath: folder + "/film.mov", contents: nil))
        let film = try FileHandle(forWritingTo: URL(fileURLWithPath: folder + "/film.mov"))
        try film.truncate(atOffset: UInt64(FileAccessDisk.maxReadSize + 1))    // sparse: nothing is written
        try film.close()
        let files = ["/readme.txt", "/src", "/twin/readme.txt", "/film.mov"].map { folder + $0 }
        try await drop(files, on: tab)
        let first = try await js(tab, """
            const [file, dir, twin, film] = await drops[0];
            window.file = file; window.step = 'handles';
            const text = async handle => (await handle.getFile()).text();
            await new Promise((resolve, reject) => {
              const open = indexedDB.open('handles', 1);
              open.onupgradeneeded = () => open.result.createObjectStore('recent', { keyPath: 'id' });
              open.onerror = () => reject(open.error);
              open.onblocked = () => reject(new Error('the database is blocked'));
              open.onsuccess = () => {
                window.step = 'database';
                const put = open.result.transaction('recent', 'readwrite').objectStore('recent').put({ id: 1, handle: file, all: [dir, twin] });
                put.onsuccess = () => { window.db = open.result; resolve(); };
                put.onerror = () => reject(put.error);
              };
            });
            window.step = 'put';
            const recent = await new Promise((resolve, reject) => {
              const get = db.transaction('recent').objectStore('recent').getAll();
              get.onsuccess = () => resolve(get.result[0]);
              get.onerror = () => reject(get.error);
            });
            window.step = 'read back';
            return [file instanceof FileSystemFileHandle, await text(file), dir.kind, dir.name, await text(twin),
                    await file.queryPermission({ mode: 'readwrite' }), await recent.handle.isSameEntry(file),
                    await text(recent.all[1]), (await film.getFile()).size].join(' ');
            """)
        XCTAssertEqual(first, "true hello directory src twin prompt true twin \(FileAccessDisk.maxReadSize + 1)")
        XCTAssertTrue(prompts.isEmpty, "reading what was dropped asks nothing")
        let saved = try await js(tab, """
            window.step = 'save';
            const w = await file.createWritable(); await w.write('changed'); await w.close();
            return (await file.getFile()).text();
            """)
        XCTAssertEqual(saved, "changed", "not the file as it was dropped")
        XCTAssertEqual(prompts, ["edit readme.txt"])
        XCTAssertEqual(try String(contentsOfFile: folder + "/readme.txt", encoding: .utf8), "changed")

        try await drop(files, on: tab, from: tab.web)
        let own = try await js(tab, """
            window.step = 'second drop';
            const raw = await webkit.messageHandlers.\(FileSystemAccess.messageName).postMessage({ op: 'dropped', name: 'readme.txt', index: 0 });
            const [copy, dir] = await drops[1];
            const before = [raw.value, dir, await (await copy.getFile()).text(), await copy.requestPermission({ mode: 'readwrite' }),
                            await copy.isSameEntry(file), await (await drops[0])[1].resolve(copy)];
            const refused = await copy.createWritable().catch(error => error.name);
            return [...before, refused, await (await copy.getFile()).text()].join(' ');
            """)
        XCTAssertEqual(own, "  changed denied false  NotAllowedError changed", "a drag that began in a page names no files, but its copies can be read")
        XCTAssertEqual(try String(contentsOfFile: folder + "/readme.txt", encoding: .utf8), "changed")
    }

    func testFilesBeingDraggedAreListedBeforeTheDrop() async throws {
        server.pages["/over"] = """
            <body style="margin:0;height:400px"><script>
            window.seen = {}; window.drops = [];
            const note = event => {
              seen[event.type] = [event.dataTransfer.types.join(), event.dataTransfer.items.length,
                ...Array.from(event.dataTransfer.items, item => [item.kind, item.type, item.getAsFile()].join(':'))].join(' ');
              event.preventDefault();
            };
            ondragenter = ondragover = note;
            ondrop = event => { note(event); drops.push(1); };
            </script>
            """
        let tab = try await load("/over")
        tab.web.setFrameSize(NSSize(width: 400, height: 400))
        try await drop([folder + "/readme.txt", folder + "/src"], on: tab)
        let seen = try await js(tab, "return [seen.dragenter, seen.dragover, seen.drop].join(' | ')")
        XCTAssertEqual(seen, "Files 2 file:text/plain: file:: | Files 2 file:text/plain: file:: | "
            + "Files 2 file:text/plain:[object File] file::[object File]")
    }

    private func drop(_ files: [String], on tab: Tab, from source: Any? = nil) async throws {
        let drag = Drag(files, source: source)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let before = try await tab.web.evaluateJavaScript("drops.length") as? Int ?? 0
        _ = tab.web.draggingEntered(drag)
        try await compatibilityWait { !tab.web.draggingUpdated(drag).isEmpty }
        XCTAssertTrue(tab.web.performDragOperation(drag))
        try await compatibilityWait { try await tab.web.evaluateJavaScript("drops.length") as? Int == before + 1 }
    }

    /// A drag from the Finder as WebKit sees it.
    @MainActor private final class Drag: NSObject, @MainActor NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        let draggingSource: Any?
        init(_ files: [String], source: Any?) {
            draggingSource = source
            draggingPasteboard.declareTypes([.init("NSFilenamesPboardType")], owner: nil)
            draggingPasteboard.setPropertyList(files, forType: .init("NSFilenamesPboardType"))
        }
        let draggingDestinationWindow: NSWindow? = nil
        let draggingSourceOperationMask = NSDragOperation.every
        let draggingLocation = NSPoint(x: 50, y: 50), draggedImageLocation = NSPoint.zero
        let draggedImage: NSImage? = nil
        let draggingSequenceNumber = 1
        var draggingFormation = NSDraggingFormation.default, animatesToDestination = false, numberOfValidItemsForDrop = 1
        let springLoadingHighlight = NSSpringLoadingHighlight.none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }
}
