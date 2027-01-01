import AppKit
import Network
import vane
import VaneControl

/// `vane controlcheck`: the agent CLI end to end. Run the app with an empty VANE_DATA_DIR
/// (scripts/check-browser-smoke.py --control does): it opens a window off screen, starts the
/// control socket and drives a local fixture page with the real `Contents/Helpers/vane`
/// client, the way an agent would. Nothing is activated and no window takes focus.
@MainActor package enum ControlChecks {
    package static func run() -> Never {
        guard let directory = Store.overrideDirectory,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: directory), entries.isEmpty else {
            fail("controlcheck requires VANE_DATA_DIR pointing to an existing empty directory", code: 2)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 110) { fail("controlcheck exceeded its deadline", code: 1) }
        Task {
            do {
                let count = try await check(directory)
                print("PASS controlcheck: \(count) assertions")
                exit(0)
            } catch {
                fail("\(error)", code: 1)
            }
        }
        NSApplication.shared.run()
        fail("controlcheck run loop ended before completion", code: 1)
    }

    private static func fail(_ text: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data("FAIL controlcheck: \(text)\n".utf8))
        exit(code)
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }
    /// Menus that began tracking, from a notification handled on the main queue.
    private final class Seen: @unchecked Sendable { var menus: [NSMenu] = []; var ended = 0 }
    /// What a streaming client printed, gathered on the main queue.
    private final class Printed: @unchecked Sendable { var text = "" }

    private static var assertions = 0
    private static func require(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure(description: label) }
        assertions += 1
        print("  ok  \(label)")
    }

    private static let page = """
        <!doctype html><title>Control Fixture</title>
        <h1>Control fixture</h1>
        <label for=q>Query</label><input id=q> <input id=n aria-label=Name>
        <button id=go onclick="out.textContent = 'clicked ' + event.isTrusted">Go</button>
        <p id=out>waiting</p>
        <select id=s><option value=a>Apple<option value=b>Banana</select>
        <input type=checkbox id=c aria-label=Agree>
        <button id=aria role=switch aria-checked=true onclick="this.setAttribute('aria-checked', this.getAttribute('aria-checked') !== 'true')">Dark</button> <input type=file id=f>
        <button id=menu oncontextmenu="out.textContent = 'context ' + event.isTrusted">Menu</button>
        <button id=ask onclick="out.textContent = confirm('Sure?') ? 'yes' : 'no'">Ask</button>
        <button id=more onclick="setTimeout(() => extra.hidden = false, 50)">More</button>
        <button id=extra hidden>Revealed</button> <a href=/next>Next page</a>
        <script>
          q.addEventListener('input', e => q.dataset.trusted = e.isTrusted);
          q.addEventListener('keydown', e => { if (e.key === 'Enter') out.textContent = 'enter ' + e.isTrusted; });
          f.addEventListener('cancel', () => out.textContent = 'chooser cancelled');
        </script>
        """

    /// `/article`: enough prose for Reader, between a nav and a footer `read` leaves out.
    private static let article = "<!doctype html><title>Fixture Article</title><nav><a href=/>Home</a> <a href=/shop>Shop menu</a></nav>"
        + "<article><h1>Fixture Article</h1><h2>Why it works</h2>"
        + (1...6).map { "<p>Paragraph \($0) explains the fixture in plain words, with a <a href=/guide>guide link</a> "
            + "and enough sentences that the reader extraction counts it as a real article rather than a stub page.</p>" }.joined()
        + "<ul><li>First point</li><li>Second point</li></ul></article><footer>Footer legal text</footer>"

    private static func check(_ directory: String) async throws -> Int {
        let server = try Fixture(html: page, article: article)
        let deadline = Date.now.addingTimeInterval(5)
        while server.port == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        guard let port = server.port else { throw Failure(description: "the fixture server did not start") }
        let base = "http://127.0.0.1:\(port)"
        HTTPSOnly.enabled = false
        rebuild()   // the menu bar is what registers the command-bar rows' actions

        let store = Windows.open(urls: [URL(string: base + "/start")!], focus: false)
        store.window?.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        ControlServer.apply()
        let socket = ControlServer.socketURL.path
        var info = stat()
        try require(ControlServer.isListening && stat(socket, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
                    && info.st_mode & 0o777 == 0o600, "a VANE_DATA_DIR copy listens on a 0600 socket")

        let client = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/vane")
        guard FileManager.default.isExecutableFile(atPath: client.path) else {
            throw Failure(description: "no client at \(client.path)")
        }
        func vane(_ arguments: String...) async throws -> (code: Int32, out: String, err: String) {
            try await run(client, ["--data-dir", directory] + arguments, in: directory)
        }

        // Settings' Install button: only looks here, since installing writes to the person's own home folder.
        let tools = await ControlHooks.agentTools(nil)
        try require(tools.tools != nil, "the installer service looks for the command and the skill (\(tools.tools?.state.rawValue ?? tools.error ?? "no answer"))")

        let opened = try await vane("open", base + "/form")
        let tabID = String(opened.out.prefix { $0 != "\n" })
        try require(opened.code == 0 && tabID.hasPrefix("t") && opened.out.contains("textbox \"Query\""),
                    "vane open prints the new tab's id and its interactive snapshot (\(opened.out))")
        try require(opened.out.contains("link \"Next page\"") && opened.out.contains("] → /next"),
                    "snapshot links on the page's own site show as a path")
        try require(try await vane("browse", "wait").code == 0, "vane browse wait returns once the page loads")
        try require(try await vane("browse", "title").out == "Control Fixture", "vane browse title reads the page")

        let snapshot = try await vane("browse", "snapshot", "-i").out
        let field = ref(in: snapshot, line: "textbox \"Query\""), button = ref(in: snapshot, line: "button \"Go\"")
        try require(field != nil && button != nil, "snapshot -i names the field and button with refs:\n\(snapshot)")
        let again = try await vane("browse", "snapshot", "-i").out
        try require(ref(in: again, line: "button \"Go\"") == button, "refs are stable across snapshots of one document")

        try require(store.window?.isKeyWindow == false && !NSApp.isActive, "the window is not key and Vane is not active")
        try require(try await vane("browse", "fill", field!, "hello world").code == 0, "vane browse fill")
        let value = try await vane("browse", "eval", "document.querySelector('#q').value").out
        try require(value == "hello world", "fill typed into the field (\(value))")
        let trusted = try await vane("browse", "get", "attr", "#q", "data-trusted").out
        try require(trusted == "true", "typing reaches the page as trusted input events (\(trusted))")
        let name = ref(in: snapshot, line: "textbox \"Name\"")
        let both = try await vane("browse", "fill", field!, "ada", name ?? "@e0", "lovelace")
        try require(both.code == 0 && both.out.contains("~ textbox \"Query\" value=\"ada\"")
                    && both.out.contains("~ textbox \"Name\" value=\"lovelace\""),
                    "fill takes ref and text pairs and prints one changes block (\(both.out))")
        try require(try await vane("browse", "click", button!).code == 0, "vane browse click")
        let clicked = try await vane("browse", "text", "#out").out
        try require(clicked == "clicked true", "the click is a trusted native event (\(clicked))")
        _ = try await vane("browse", "click", "#q")
        try require(try await vane("browse", "press", "Enter").code == 0, "vane browse press")
        let entered = try await vane("browse", "text", "#out").out
        try require(entered == "enter true", "a pressed key reaches the page as a trusted event (\(entered))")
        let tabsBefore = store.tabs.count
        let closeKey = try await vane("browse", "press", "Meta+w")
        let stillThere = try await vane("browse", "title")
        try require(closeKey.code == 0 && store.tabs.count == tabsBefore && stillThere.out == "Control Fixture",
                    "vane browse press Meta+w leaves the tab open and Vane running")
        let textClick = try await vane("browse", "click", "text=Go")
        try require(textClick.code == 0, "text= selectors find the button")
        let revealed = try await vane("browse", "click", "#more")
        try require(revealed.code == 0 && revealed.out.hasPrefix("changes:")
                    && revealed.out.contains("+ - button \"Revealed\" [ref=e"),
                    "a click that reveals an element prints a + line for it (\(revealed.out))")
        let quiet = try await vane("browse", "hover", "#go")
        try require(quiet.out == "ok (no changes)", "an action that changes nothing says so (\(quiet.out))")
        let scrolled = try await vane("browse", "scroll", "--by", "0,10")
        try require(scrolled.out.hasPrefix("{\"x\":0,\"y\":") && scrolled.out.contains("Control Fixture — \(base)/form")
                    && scrolled.out.contains("button \"Go\""), "scroll prints its position and what is now on screen (\(scrolled.out.prefix(120)))")
        let select = try await vane("browse", "click", "#s")
        try require(select.code == 0 && select.out.contains("focused the <select>") && select.out.contains("\"Banana\""),
                    "a click on a <select> focuses it instead of opening its native menu (\(select.out.prefix(120)))")
        let fast = try await vane("browse", "scroll", "--by", "0,-10", "--no-snapshot")
        try require(fast.code == 0 && !fast.out.contains("changes"), "--no-snapshot answers without a diff (\(fast.out))")
        let next = try await vane("browse", "click", "text=Next page")
        try require(next.out.hasPrefix("navigated to Control Fixture — \(base)/next") && next.out.contains("textbox \"Query\""),
                    "a click that navigates prints the new page's snapshot (\(next.out.prefix(80)))")
        let back = try await vane("browse", "back")
        try require(back.out.hasPrefix("navigated to Control Fixture — \(base)/form"), "vane browse back waits for the load")
        // Feeds are asked for over https, which the fixture does not speak: the lookup fails and nothing is made.
        let folders = store.pins.entries.count
        let feedless = try await vane("folder", "new", "Blog", "--feed", base + "/form")
        try require(feedless.err.contains("Could not reach that address") && store.pins.entries.count == folders,
                    "a feed that can't be reached is refused and leaves no folder (\(feedless.err))")
        let reading = String(try await vane("open", base + "/article", "--background").out.prefix { $0 != "\n" })
        let read = try await vane("browse", "read", "--tab", reading)
        try require(read.code == 0 && read.out.hasPrefix("# Fixture Article") && read.out.contains("## Why it works")
                    && read.out.contains("[guide link](/guide)") && read.out.contains("- Second point")
                    && !read.out.contains("Shop menu") && !read.out.contains("Footer legal"),
                    "vane browse read prints the article as Markdown without nav or footer (\(read.out.prefix(200)))")
        let fallback = try await vane("browse", "read")
        try require(fallback.out.hasPrefix("# Control Fixture") && fallback.out.contains("Control fixture"),
                    "vane browse read falls back to the page's text (\(fallback.out.prefix(80)))")
        _ = try await vane("close", reading)
        let world = try await vane("browse", "eval", "window.mine = 1; typeof window[Symbol.for('vane-control')] + ' ' + mine")
        let pageWorld = try await vane("browse", "eval", "--page-world", "typeof window[Symbol.for('vane-control')] + ' ' + typeof mine")
        try require(world.out == "undefined 1" && pageWorld.out == "undefined undefined",
                    "Vane's scripts, an agent's and the page's each run in a world of their own (\(world.out); \(pageWorld.out))")

        let shot = directory + "/shot.png"
        let screenshot = try await vane("browse", "screenshot", "-o", shot)
        let png = (try? Data(contentsOf: URL(fileURLWithPath: shot))) ?? Data()
        try require(screenshot.code == 0 && png.starts(with: [0x89, 0x50, 0x4E, 0x47]), "vane browse screenshot writes a PNG")

        _ = try await vane("browse", "select", "#s", "Banana")
        try require(try await vane("browse", "get", "value", "#s").out == "b", "vane browse select picks by label")
        _ = try await vane("browse", "select", "#s", "Bananna")
        try require(try await vane("browse", "get", "value", "#s").out == "b", "a select that matches nothing changes nothing")
        let agree = ref(in: try await vane("browse", "find", "role", "checkbox").out, line: "checkbox \"Agree\"")
        try require(agree != nil, "vane browse find names matches with refs")
        _ = try await vane("browse", "check", agree!)
        try require(try await vane("browse", "eval", "document.querySelector('#c').checked").out == "true",
                    "vane browse find gives a ref that check can use")
        _ = try await vane("browse", "uncheck", "#c")
        try require(try await vane("browse", "eval", "document.querySelector('#c').checked").out == "false", "vane browse uncheck")
        _ = try await vane("browse", "check", "#aria")
        try require(try await vane("browse", "eval", "aria.ariaChecked").out == "true", "a switch that is already on stays on")
        _ = try await vane("browse", "uncheck", "#aria")
        try require(try await vane("browse", "eval", "aria.ariaChecked").out == "false", "vane browse uncheck turns an ARIA switch off")
        let upload = directory + "/upload.txt"
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: upload))
        let uploaded = try await vane("browse", "upload", "--el", "#f", upload)
        let uploadedName = try await vane("browse", "eval", "document.querySelector('#f').files[0].name").out
        try require(uploaded.out.hasPrefix("chose upload.txt") && uploadedName == "upload.txt",
                    "vane browse upload --el SEL FILE opens the input's chooser and answers it (\(uploaded.out.prefix(80)))")
        let big = directory + "/big.bin"
        try Data(repeating: 0x5A, count: 8 << 20).write(to: URL(fileURLWithPath: big))
        let chooser = try await vane("browse", "click", "#f")
        try require(chooser.out.contains("file chooser opened for button") && chooser.out.contains("(multiple: no)")
                    && !NSApp.windows.contains { $0.attachedSheet is NSOpenPanel },
                    "a chooser the agent opens is held for it, with no open panel (\(chooser.out.suffix(160)))")
        let answered8 = try await vane("browse", "upload", big)
        let size = try await vane("browse", "eval", "[...document.querySelector('#f').files].map(f => f.name + ':' + f.size).join()").out
        try require(answered8.code == 0 && size == "big.bin:\(8 << 20)",
                    "vane browse upload FILE answers the open chooser with an 8 MB file passed open (\(size))")
        _ = try await vane("browse", "click", "#f")
        let cancelled = try await vane("browse", "upload", "--cancel")
        let none = try await vane("browse", "upload", "--cancel")
        try require(cancelled.code == 0 && cancelled.out.hasPrefix("cancelled the file chooser") && none.code == 1,
                    "vane browse upload --cancel cancels the open chooser, and only once (\(cancelled.out.prefix(80)))")
        // Choosers are held only for the agent's own actions: a moment after the last one
        // ends, one the page opens (a person's click) gets the ordinary panel again.
        let driven = store.active?.id ?? UUID()
        let justActed = AgentControlActivity.shared.drives(driven)
        try await Task.sleep(for: .seconds(AgentControlActivity.settle + 0.3))
        try require(justActed && !AgentControlActivity.shared.drives(driven),
                    "the tab counts as driven only during and just after an acting request, not for the whole pill hold")
        let seen = Seen()
        let watcher = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) {
            if let menu = $0.object as? NSMenu { seen.menus.append(menu) }
        }
        let closer = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            seen.ended += 1
        }
        let right = try await vane("browse", "click", "--right", "#menu")
        try await Task.sleep(for: .milliseconds(300))
        NotificationCenter.default.removeObserver(watcher)
        NotificationCenter.default.removeObserver(closer)
        // A menu still tracking would be one a person has to close; close it so the check ends.
        let menus = seen.menus, closedByItself = seen.ended >= menus.count
        menus.forEach { $0.cancelTrackingWithoutAnimation() }
        let context = try await vane("browse", "text", "#out").out
        try require(right.code == 0 && context == "context true" && closedByItself && menus.allSatisfy { $0.items.isEmpty },
                    "click --right reaches the page as a trusted contextmenu and opens no native menu (\(context), \(menus.count) menus)")
        _ = try await vane("browse", "click", "#ask")
        let answered = try await vane("browse", "dialog", "accept")
        let afterDialog = try await vane("browse", "text", "#out").out
        try require(answered.code == 0 && afterDialog == "yes",
                    "vane browse dialog accepts a confirm()")
        let chained = try await vane("batch", "browse get attr \"text=Next page\" href => link", "browse fill #q \"$link\"")
        let linked = try await vane("browse", "eval", "document.querySelector('#q').value").out
        try require(chained.code == 0 && linked == base + "/next", "batch passes a step's result on with => name and $name (\(linked))")
        let byHost = try await vane("browse", "title", "--tab", "127.0.0.1")
        let noHost = try await vane("browse", "title", "--tab", "no-such-site.example")
        try require(byHost.out == "Control Fixture" && byHost.err.contains("(--tab 127.0.0.1 is t") && noHost.code == 1
                    && noHost.err.contains("no tab no-such-site.example") && noHost.err.contains("127.0.0.1"),
                    "--tab finds a tab by its site, says which, and names tabs when none has it (\(byHost.err) \(noHost.err.prefix(160)))")
        let ambiguous = try await vane("browse", "click", "#go", "--tab", "127.0.0.1")
        try require(ambiguous.code == 1 && ambiguous.err.contains("ambiguous_tab") && ambiguous.err.contains(" matches "),
                    "an action refuses a --tab site more than one tab has, and lists them (\(ambiguous.err.prefix(160)))")
        let tabsNow = store.tabs.count
        let reused = try await vane("open", base + "/form")
        try require(reused.out.hasPrefix(tabID + "\n") && store.tabs.count == tabsNow,
                    "vane open reuses the tab already showing that url (\(reused.out.prefix(40)))")
        let failing = try await vane("batch", "browse title", "browse click #missing")
        try require(failing.code == 1 && failing.err.contains("batch step 2 failed: no_element")
                    && failing.err.contains("the page now:") && failing.err.contains("button \"Go\" [ref=e"),
                    "a failing step names its number and prints the page's snapshot (\(failing.err.prefix(200)))")
        let pdf = directory + "/page.pdf"
        _ = try await vane("browse", "pdf", "-o", pdf)
        try require(((try? Data(contentsOf: URL(fileURLWithPath: pdf))) ?? Data()).starts(with: Array("%PDF".utf8)),
                    "vane browse pdf writes a PDF")
        for command in [["windows"], ["spaces"], ["commands"], ["methods"], ["state"], ["browse", "snapshot"],
                        ["browse", "hover", "#go"], ["browse", "scroll", "--by", "0,100"], ["browse", "type", "#q", "!"],
                        ["browse", "wait", "--text", "Control fixture"], ["browse", "wait", "--selector", "role=button[name=\"Ask\"]"],
                        ["browse", "wait", "--url", "*/form"], ["browse", "wait", "--fn", "document.readyState === 'complete'"],
                        ["browse", "get", "box", "xpath=//button[1]"], ["browse", "find", "text", "Go"],
                        ["browse", "screenshot", "--full", "-o", directory + "/full.png"],
                        ["browse", "screenshot", "--el", "#go", "-o", directory + "/el.png"]] {
            let result = try await run(client, ["--data-dir", directory] + command, in: directory)
            try require(result.code == 0 && !result.out.isEmpty, "vane \(command.joined(separator: " ")) answers")
        }
        let tabs = try await vane("--json", "tabs")
        try require(tabs.code == 0 && tabs.out.contains("\(base)/form") && tabs.out.contains("\"\(tabID)\""),
                    "vane tabs lists the opened tab")
        let before = store.tabs.count
        let duplicate = try await vane("run", "Duplicate Tab")
        try require(duplicate.code == 0 && store.tabs.count == before + 1, "vane run runs a command-bar action")
        let refused = try await vane("run", "Clear Site Data…")
        let copy = try await vane("run", "Copy URL")
        try require(refused.code == 1 && copy.code == 1, "command-bar rows that delete data or write the clipboard are not offered")
        let quit = try await vane("call", "app.quit")
        try require(quit.code == 1 && quit.out.isEmpty, "there is no method to quit Vane")

        _ = try await vane("move", tabID, "--pin")
        try require(store.tabs.first { $0.title == "Control Fixture" && $0.kind == .pinned } != nil, "vane move --pin pins the tab")
        _ = try await vane("move", tabID, "--unpin")
        let count = store.tabs.count
        let listed = try JSONSerialization.jsonObject(with: Data(try await vane("--json", "tabs").out.utf8)) as? [String: Any]
        let other = (listed?["result"] as? [[String: Any]])?.compactMap { $0["id"] as? String }.first { $0 != tabID }
        _ = try await vane("close", other ?? "none")
        try require(store.tabs.count == count - 1, "vane close closes a tab")
        _ = try await vane("activate", tabID)
        _ = try await vane("browse", "reload")
        _ = try await vane("browse", "wait")
        let stale = try await vane("browse", "click", button!)
        try require(stale.code == 1, "a ref from before a reload is refused as stale")

        // The site's data, its requests, a video of it, events and scripts.
        _ = try await vane("browse", "cookies", "set", "flavour", "oat")
        let cookies = try await vane("browse", "cookies")
        try require(cookies.code == 0 && cookies.out.contains("flavour=oat"), "vane browse cookies sets and lists the site's cookies (\(cookies.out))")
        let cleared = try await vane("browse", "cookies", "clear", "flavour")
        let gone = try await vane("browse", "cookies")
        try require(cleared.out == "cleared 1" && !gone.out.contains("flavour"), "vane browse cookies clear NAME removes it (\(cleared.out))")
        _ = try await vane("browse", "storage", "local", "set", "colour", "teal")
        try require(try await vane("browse", "storage", "local", "get", "colour").out == "teal", "vane browse storage local set and get")
        _ = try await vane("browse", "network", "start")
        _ = try await vane("browse", "eval", "fetch('/ping').then(r => r.status)")
        try require(try await vane("browse", "wait", "--idle").code == 0, "vane browse wait --idle returns once requests stop")
        let network = try await vane("browse", "network", "--filter", "*/ping")
        try require(network.code == 0 && network.out.contains("/ping") && !network.out.contains("/form"),
                    "vane browse network lists requests since start, filtered (\(network.out))")
        _ = try await vane("browse", "record", "start")
        try await Task.sleep(for: .seconds(1))
        let movie = directory + "/recording.mov"
        let recorded = try await vane("browse", "record", "stop", "-o", movie)
        let movieSize = (try? FileManager.default.attributesOfItem(atPath: movie)[.size] as? Int) ?? 0
        try require(recorded.code == 0 && movieSize > 1000, "vane browse record writes a video (\(movieSize) bytes, \(recorded.err))")
        let stopAgain = try await vane("browse", "record", "stop", "-o", movie)
        let kept = (try? FileManager.default.attributesOfItem(atPath: movie)[.size] as? Int) ?? 0
        let parts = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter { $0.hasSuffix(".part") }
        try require(stopAgain.code == 1 && kept == movieSize && parts.isEmpty, "a failed record stop leaves the existing file as it was")
        func events(_ params: String) async throws -> [String: Any] {
            let out = try await vane("call", "events.wait", "--params", params).out
            return (try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]) ?? [:]
        }
        // `vane on` streams and runs a program per event, the event's JSON on its stdin.
        let heard = directory + "/heard.json"
        let listener = Process()
        listener.executableURL = client
        listener.arguments = ["--data-dir", directory, "on", "tab.opened", "--", "/bin/sh", "-c", "cat >> '\(heard)'"]
        try listener.run()
        defer { listener.terminate() }
        // `vane events` into a pipe: each event arrives as it happens, not when a buffer fills.
        let streamed = Pipe(), stream = Process()
        stream.executableURL = client
        stream.arguments = ["--data-dir", directory, "events", "tab.opened", "--json"]
        stream.standardOutput = streamed
        try stream.run()
        defer { stream.terminate() }
        let lines = Printed()
        streamed.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            DispatchQueue.main.async { lines.text += text }
        }
        try await Task.sleep(for: .milliseconds(500))
        let cursor = try await events(#"{"timeout": 0}"#)["next"] as? Int ?? 0
        _ = try await vane("open", "--background", "--new", base + "/events")
        let opening = try await events(#"{"after": \#(cursor - 1), "names": ["tab.opened"], "timeout": 5}"#)["events"] as? [[String: Any]]
        try require(opening?.first?["url"] as? String == base + "/events", "events.wait reports a tab opening (\(opening ?? []))")
        let ran = Date.now.addingTimeInterval(5)
        while !((try? String(contentsOfFile: heard, encoding: .utf8)) ?? "").contains("/events"), Date.now < ran {
            try await Task.sleep(for: .milliseconds(100))
        }
        let piped = Date.now.addingTimeInterval(5)
        while !lines.text.contains("/events"), Date.now < piped { try await Task.sleep(for: .milliseconds(100)) }
        try require(lines.text.contains(#""event":"tab.opened""#), "vane events --json streams into a pipe as events happen")
        let heardText = (try? String(contentsOfFile: heard, encoding: .utf8)) ?? ""
        try require(heardText.contains(#""event":"tab.opened""#) && heardText.contains("/events"), "vane on runs its program with the event on stdin (\(heardText))")
        let script = directory + "/title.js"
        try Data("const t = vane.title({tab: '\(tabID)'});\nreturn t + ' via script'".utf8).write(to: URL(fileURLWithPath: script))
        let scripted = try await vane("script", script)
        try require(scripted.out == "Control Fixture via script", "vane script runs vane calls from JavaScript (\(scripted.out) \(scripted.err))")

        // Raw sockets, as a misbehaving client would use them.
        let held = (0..<8).map { _ in connect(socket) }
        let ninth = connect(socket)
        try await Task.sleep(for: .milliseconds(300))
        try require(held.allSatisfy { $0 >= 0 } && closedByServer(ninth), "a ninth connection is refused")
        held.forEach { close($0) }
        close(ninth)
        try await Task.sleep(for: .milliseconds(300))
        let flood = connect(socket)
        var line = Data(repeating: 0x61, count: ControlRequest.maxLine + 2)
        line.append(0x0A)
        // Off the main actor: the write blocks until the server has read (or refused) it.
        let sent = await Task.detached { line.withUnsafeBytes { write(flood, $0.baseAddress!, $0.count) } }.value
        try await Task.sleep(for: .milliseconds(300))
        try require(sent != 0 && closedByServer(flood), "a request line over 1 MB closes the connection")
        close(flood)

        ControlServer.stop()
        let stopped = try await vane("tabs")
        try require(stopped.code == 2 && !FileManager.default.fileExists(atPath: socket),
                    "Stop closes the socket and the client reports Vane unreachable")
        server.listener.cancel()
        return assertions
    }

    private static func connect(_ path: String) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8.prefix(103)) + [0]) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return connected == 0 ? fd : -1
    }

    /// The server hung up: reading drains whatever it said last and then finds the end.
    private static func closedByServer(_ fd: Int32) -> Bool {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { return true }
            if n < 0 { return errno == ECONNRESET }
        }
    }

    /// `[ref=e3]` on the first snapshot line containing `line`, as `@e3`.
    private static func ref(in snapshot: String, line: String) -> String? {
        guard let row = snapshot.split(separator: "\n").first(where: { $0.contains(line) }),
              let range = row.range(of: #"\[ref=e\d+\]"#, options: .regularExpression) else { return nil }
        return "@" + row[range].dropFirst(5).dropLast()
    }

    private static func run(_ executable: URL, _ arguments: [String], in directory: String) async throws -> (code: Int32, out: String, err: String) {
        let output = URL(fileURLWithPath: directory).appendingPathComponent("client-\(UUID().uuidString).out")
        let errors = output.appendingPathExtension("err")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output), errorHandle = try FileHandle(forWritingTo: errors)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = errorHandle
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        try handle.close()
        try errorHandle.close()
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        let error = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
        print("  $ vane \(arguments.dropFirst(2).joined(separator: " ")) → \(code)")
        return (code, text.trimmingCharacters(in: .whitespacesAndNewlines), error.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `article` for /article and `html` for every other path, over plain HTTP on loopback.
    @MainActor private final class Fixture {
        let listener: NWListener
        var port: UInt16?

        init(html: String, article: String) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let page = Data(html.utf8), story = Data(article.utf8)
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { if case .ready = state { self?.port = self?.listener.port?.rawValue } }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .main)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { request, _, _, _ in
                    let body = request.map { $0.starts(with: Data("GET /article".utf8)) } == true ? story : page
                    var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                    response.append(body)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: .main)
        }
    }
}
