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
                new Promise((_, reject) => setTimeout(() => reject(new Error('file access fixture timed out')), 20000))]);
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
        XCTAssertEqual(denied, "NotAllowedError SecurityError SecurityError", "one click is one picker or one question")
        XCTAssertEqual(requests.count, 1)
        let later = try await js(tab, "return dir.requestPermission({ mode: 'readwrite' });")
        XCTAssertEqual(later, "prompt")
        answer = .alertThirdButtonReturn
        let refused = try await js(tab, "return dir.requestPermission({ mode: 'readwrite' });")
        XCTAssertEqual(refused, "denied")
        let remembered = try await js(tab, """
            return [await dir.queryPermission({ mode: 'readwrite' }), await dir.requestPermission({ mode: 'readwrite' })].join(' ');
            """)
        XCTAssertEqual(remembered, "denied denied", "Don't Allow is remembered for this document")
        XCTAssertEqual(prompts.count, 2, "and not asked again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/new.txt"))
    }

}
