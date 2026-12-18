import XCTest
@testable import vane
@testable import VaneCLI
@testable import VaneControl
@testable import VaneSync

/// The agent CLI's pure parts: the wire format, selectors, refs, where the socket is and
/// who may use it. The end-to-end run is `controlcheck` (scripts/check-browser-smoke.py --control).
final class ControlTests: XCTestCase {
    func testRequestParsing() throws {
        let request = try ControlRequest.parse(Data(#"{"id":7,"method":"tabs.open","params":{"url":"a.com","background":true}}"#.utf8))
        XCTAssertEqual(request.id, 7)
        XCTAssertEqual(request.method, "tabs.open")
        XCTAssertEqual(request.string("url"), "a.com")
        XCTAssertTrue(request.bool("background"))
        XCTAssertEqual(try ControlRequest.parse(Data(#"{"method":"methods"}"#.utf8)).params.count, 0,
                       "params are optional")

        for bad in [#"[1,2]"#, #"{"id":1}"#, #"{"method":""}"#, #"{"method":"x","params":[1]}"#, "not json"] {
            XCTAssertThrowsError(try ControlRequest.parse(Data(bad.utf8)), bad) {
                XCTAssertEqual(($0 as? ControlError)?.code, "bad_request")
            }
        }
        let huge = Data(#"{"method":"x","params":{"s":""#.utf8) + Data(repeating: 0x61, count: ControlRequest.maxLine) + Data(#""}}"#.utf8)
        XCTAssertThrowsError(try ControlRequest.parse(huge), "a line over 1 MB is refused")
        XCTAssertThrowsError(try ControlRequest.parse(Data(#"{"method":"m"}"#.utf8)).require("url"))
    }

    func testReplyIsOneLineOfJSON() throws {
        let line = ControlReply.line(id: 3, error: ControlError("refused", "no\nnewlines"))
        XCTAssertEqual(line.last, 0x0A)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1, "a reply is exactly one line")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual((object["error"] as? [String: Any])?["code"] as? String, "refused")
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlReply.line(id: 1, result: nil)) as? [String: Any])
        XCTAssertTrue(result["result"] is NSNull)
    }

    func testSelectorGrammar() throws {
        XCTAssertEqual(try ControlSelector.parse("@e12"), .ref(12))
        XCTAssertEqual(try ControlSelector.parse("#email"), .css("#email"))
        XCTAssertEqual(try ControlSelector.parse("form button[type=submit]"), .css("form button[type=submit]"))
        XCTAssertEqual(try ControlSelector.parse("text=Sign in"), .text("Sign in"))
        XCTAssertEqual(try ControlSelector.parse(#"text="Sign in""#), .text("Sign in"))
        XCTAssertEqual(try ControlSelector.parse("role=button"), .role("button", name: nil))
        XCTAssertEqual(try ControlSelector.parse(#"role=button[name="Save draft"]"#), .role("button", name: "Save draft"))
        XCTAssertEqual(try ControlSelector.parse("xpath=//a[1]"), .xpath("//a[1]"))
        for bad in ["", "@e", "@e0", "@x3", "@e3x", #"role=button[label="x"]"#, #"role=[name="x"]"#] {
            XCTAssertThrowsError(try ControlSelector.parse(bad), bad)
        }
    }

    func testRefsAreStableWithinADocumentAndStaleAfterIt() throws {
        var refs = ControlRefs()
        XCTAssertThrowsError(try refs.resolve(1), "no snapshot yet")
        XCTAssertEqual(refs.assign(document: "a", keys: [10, 20]), [1, 2])
        XCTAssertEqual(refs.assign(document: "a", keys: [20, 30, 10]), [2, 3, 1],
                       "an element keeps its ref across snapshots of one document")
        XCTAssertEqual(try refs.resolve(3).key, 30)
        XCTAssertEqual(try refs.resolve(3).document, "a")
        XCTAssertThrowsError(try refs.resolve(9)) { XCTAssertEqual(($0 as? ControlError)?.code, "stale_ref") }

        XCTAssertEqual(refs.assign(document: "b", keys: [10, 99]), [4, 5],
                       "a new document's refs carry on counting, so no old ref names one of its elements")
        XCTAssertEqual(try refs.resolve(4).document, "b")
        XCTAssertEqual(refs.ref(for: 99), 5)
        XCTAssertNil(refs.ref(for: 20))
        XCTAssertThrowsError(try refs.resolve(1), "refs from the old document are stale") {
            XCTAssertEqual(($0 as? ControlError)?.code, "stale_ref")
        }
    }

    func testChangesListAddedChangedAndRemovedElements() {
        typealias Row = ControlChanges.Row
        let before = [Row(key: 1, line: #"- textbox "Email" [ref=e1]"#), Row(key: 2, line: #"- link "Old" [ref=e2]"#),
                      Row(key: 3, line: #"- button "Go" [ref=e3]"#)]
        let after = [Row(key: 1, line: #"- textbox "Email" value="a@b.c" [ref=e1]"#), Row(key: 3, line: #"- button "Go" [ref=e3]"#),
                     Row(key: 4, line: #"- button "Save" [ref=e4]"#)]
        let changes = ControlChanges.diff(before: before, after: after)
        XCTAssertEqual(changes.map(\.kind), [.changed, .added, .removed])
        XCTAssertEqual(ControlChanges.text(changes), [
            "changes:",
            #"~ textbox "Email" value="a@b.c" [ref=e1]"#,
            #"+ - button "Save" [ref=e4]"#,
            #"- link "Old" [ref=e2]"#,
        ].joined(separator: "\n"))
        XCTAssertEqual(ControlChanges.text(ControlChanges.diff(before: before, after: before)), "ok (no changes)")
        XCTAssertEqual(ControlChanges.diff(before: [], after: before).map(\.kind), [.added, .added, .added])
    }

    func testSnapshotLinksAreShort() {
        let page = URL(string: "https://shop.example.com/cart?x=1")
        XCTAssertEqual(ControlSnapshot.shortURL("https://shop.example.com/items/42?ref=nav#top", page: page), "/items/42?ref=nav#top",
                       "the page's own origin shows its path")
        XCTAssertEqual(ControlSnapshot.shortURL("https://shop.example.com/", page: page), "/")
        XCTAssertEqual(ControlSnapshot.shortURL("https://docs.example.org/guide", page: page), "docs.example.org/guide",
                       "another origin shows host and path")
        XCTAssertEqual(ControlSnapshot.shortURL("https://docs.example.org/", page: page), "docs.example.org")
        XCTAssertEqual(ControlSnapshot.shortURL("http://shop.example.com/a", page: page), "shop.example.com/a", "another scheme is another origin")
        XCTAssertEqual(ControlSnapshot.shortURL("http://127.0.0.1:8080/next", page: URL(string: "http://127.0.0.1:9090/")), "127.0.0.1:8080/next")
        let long = ControlSnapshot.shortURL("https://shop.example.com/" + String(repeating: "a", count: 100), page: page)
        XCTAssertEqual(long.count, 60)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertEqual(ControlSnapshot.shortURL("mailto:ada@example.com", page: page), "mailto:ada@example.com")
    }

    func testBigInteractiveSnapshotsKeepToTheViewport() {
        let small = [-1, 0, 1]
        XCTAssertEqual(ControlSnapshot.trim(small).keep, [0, 1, 2], "a small page prints everything")
        let big = Array(repeating: -1, count: 5) + Array(repeating: 0, count: 10) + Array(repeating: 1, count: 30)
        let trimmed = ControlSnapshot.trim(big)
        XCTAssertEqual(trimmed.keep, Array(5..<15))
        XCTAssertEqual(trimmed.above, 5)
        XCTAssertEqual(trimmed.below, 30)
    }

    func testFillTakesRefAndTextPairs() throws {
        XCTAssertEqual(CLI.fillPairs(["@e1", "ada", "@e2", "secret", "@e3", "x"]), [["@e1", "ada"], ["@e2", "secret"], ["@e3", "x"]])
        XCTAssertNil(CLI.fillPairs(["@e1", "ada"]), "one field stays the old form")
        XCTAssertNil(CLI.fillPairs(["#q", "two", "more", "words"]), "words after a CSS selector are one text")
        XCTAssertNil(CLI.fillPairs(["@e1", "a", "b", "c"]), "only refs start pairs")
        XCTAssertNil(CLI.fillPairs(["@e1", "a", "@e2"]))
        let call = try CLI.call(for: CLI.parse(["browse", "fill", "@e1", "ada", "@e2", "x y"]), stdin: { "" })
        XCTAssertEqual(call.params["fields"] as? [[String]], [["@e1", "ada"], ["@e2", "x y"]])
        XCTAssertEqual(try CLI.call(for: CLI.parse(["browse", "snapshot", "-i", "--all", "--urls"]), stdin: { "" })
            .params["all"] as? Bool, true)
    }

    func testReadTurnsReaderExtractionIntoMarkdown() {
        typealias N = Reader.Node
        func el(_ tag: String, _ kids: N..., attrs: [String: String]? = nil) -> N { N(e: tag, a: attrs, c: kids) }
        func t(_ text: String) -> N { N(x: text) }
        let nodes = [
            el("h2", t("Getting  started")),
            el("p", t("Read the "), el("a", t("guide"), attrs: ["href": "/docs/guide"]), t(", then "),
               el("strong", t("install")), t(" it. "), el("a", t("Elsewhere"), attrs: ["href": "https://other.org/x"]),
               el("a", t("bad"), attrs: ["href": "javascript:alert(1)"]), el("img", attrs: ["src": "/a.png"])),
            el("ul", el("li", t("one")), el("li", t("two"), el("ol", el("li", t("nested"))))),
            el("", el("p", t("wrapped"))),
            el("blockquote", el("p", t("quoted"))),
            el("pre", t("let x = 1")),
            el("table", el("tr", el("th", t("A")), el("th", t("B"))), el("tr", el("td", t("1")), el("td", t("2")))),
        ]
        XCTAssertEqual(ControlMarkdown.render(title: "Docs", nodes: nodes, page: URL(string: "https://site.com/start")), """
            # Docs

            ## Getting started

            Read the [guide](/docs/guide), then **install** it. [Elsewhere](other.org/x)bad

            - one
            - two
              1. nested

            wrapped

            > quoted

            ```
            let x = 1
            ```

            | A | B |
            | --- | --- |
            | 1 | 2 |
            """)
    }

    func testActionsPrintWhatChanged() throws {
        let changed: [String: Any] = ["text": "changes:\n+ - button \"Save\" [ref=e9]", "changes": [["change": "added"]]]
        XCTAssertEqual(try CLI.render(changed, as: .changes), "changes:\n+ - button \"Save\" [ref=e9]")
        XCTAssertEqual(try CLI.render(nil, as: .changes), "ok", "--no-snapshot answers as before")
        XCTAssertEqual(try CLI.render("t4", as: .changes), "t4")
        func call(_ args: String...) throws -> CLI.Call { try CLI.call(for: CLI.parse(args), stdin: { "" }) }
        guard case .changes = try call("browse", "click", "@e1").output else { return XCTFail("click prints changes") }
        guard case .changes = try call("open", "a.com").output else { return XCTFail("open prints its snapshot") }
        guard case .plain = try call("browse", "text").output else { return XCTFail("reads print as before") }
        XCTAssertEqual(try call("browse", "click", "@e1", "--no-snapshot").params["noSnapshot"] as? Bool, true)
        XCTAssertEqual(try call("open", "a.com", "--no-snapshot").params["noSnapshot"] as? Bool, true)
        XCTAssertThrowsError(try CLI.call(for: CLI.parse(["browse", "eval", "-"]), stdin: { throw CLI.Failure.refused("taken") }),
                             "a refused stdin read fails the command instead of sending an empty script")
    }

    func testSocketPathResolution() {
        let home = "/Users/ada"
        XCTAssertEqual(CLI.socketDirectories(dataDir: "/tmp/x", environment: ["VANE_DATA_DIR": "/tmp/y"], home: home),
                       ["/tmp/x"], "--data-dir wins")
        XCTAssertEqual(CLI.socketDirectories(dataDir: nil, environment: ["VANE_DATA_DIR": "/tmp/y"], home: home),
                       ["/tmp/y"], "then VANE_DATA_DIR")
        XCTAssertEqual(CLI.socketDirectories(dataDir: "", environment: ["VANE_DATA_DIR": ""], home: home), [
            "/Users/ada/Library/Containers/io.github.notnaki.vane/Data/Library/Application Support/Vane",
            "/Users/ada/Library/Application Support/Vane",
        ], "then the sandboxed app's data directory, then an unsandboxed build's")
        XCTAssertEqual(CLI.socketName, ControlServer.socketName, "the client and the app agree on the socket's name")
        XCTAssertEqual(CLI.maxLine, ControlRequest.maxLine, "and on the longest request")
    }

    func testNumbersAreClampedBeforeTheyBecomeInts() throws {
        func request(_ value: Any) throws -> ControlRequest {
            try ControlRequest.parse(JSONSerialization.data(withJSONObject: ["method": "m", "params": ["n": value]]))
        }
        for (value, depth) in [("nan", nil), ("inf", 1000), ("-inf", 0), ("1e400", 1000), ("-5", 0), ("7.9", 7)] as [(String, Int?)] {
            XCTAssertEqual(try request(value).integer("n", in: 0...1000), depth, value)
        }
        XCTAssertEqual(try request(1e300).integer("n", in: 0...1000), 1000, "a huge JSON number")
        XCTAssertEqual(try request(-1e300).number("n", in: 0.1...55), 0.1)
        XCTAssertNil(try request("x").number("n", in: 0...1), "not a number")
        XCTAssertNil(try request(1).integer("missing", in: 0...1))
    }

    func testEvalRunsAnExpressionOrABodyByParsingOnly() {
        XCTAssertTrue(PageDriver.evalBody("document.title").contains("=> (\ndocument.title\n)"), "an expression")
        XCTAssertTrue(PageDriver.evalBody("const a = 1; return a").contains("=> {\nconst a = 1; return a\n}"), "statements")
        // Valid syntax that throws a SyntaxError when it runs is still one expression, run once.
        XCTAssertTrue(PageDriver.evalBody("JSON.parse('{')").contains("=> (\nJSON.parse('{')\n)"))
        XCTAssertTrue(PageDriver.evalBody("await fetch('/')").contains("=> (\nawait fetch('/')\n)"))
    }

    func testSnapshotTextCannotForgeARef() throws {
        let quoted = PageDriver.quoted(#"Go" [ref=e1] "x"#)
        XCTAssertEqual(quoted, #""Go\" [ref=e1] \"x""#)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(quoted.utf8), options: .fragmentsAllowed) as? String,
                       #"Go" [ref=e1] "x"#, "an agent can read the name back exactly")
    }

    @MainActor func testRunTakesOnlyAllowedCommands() {
        for id in [Command.newTab, .back, .reload, .toggleSidebar, .toggleToolbar, .nextSpace, .pinTab, .showLibrary].map(\.rawValue)
            + ["Duplicate Tab", "New Folder", "moveToSpace:" + UUID().uuidString] {
            XCTAssertTrue(ControlMethods.runnable(id), id)
        }
        for id in [Command.copyPageURL, .newPrivateWindow, .closeTab, .clearTabs, .tidyTabs, .toggleDeveloperMode,
                   .showWebInspector, .settings, .keyboardShortcutsHelp, .savePageAs, .addToDock, .sharePage,
                   .translatePage, .newLittleArc, .newWindow].map(\.rawValue)
            + ["Copy URL as Markdown", "Clear Site Data…", "manageExtensions", "Link Preferences", "Rename Tab", "Ask on Page"] {
            XCTAssertFalse(ControlMethods.runnable(id), id)
        }
    }

    func testARestoredBackupNeverTurnsAgentControlOn() throws {
        let domain = "vane.tests.control.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let library = BackupLibrary(directory: FileManager.default.temporaryDirectory, defaults: defaults, domain: domain)
        let file = try PropertyListSerialization.data(fromPropertyList: [ControlHooks.allowKey: true, "searchEngine": "x"],
                                                      format: .binary, options: 0)
        try library.applyPreferences(file)
        XCTAssertEqual(defaults.string(forKey: "searchEngine"), "x", "other preferences are restored")
        XCTAssertFalse(defaults.bool(forKey: ControlHooks.allowKey))
    }

    func testClientMapsCommandsToMethods() throws {
        func call(_ args: String...) throws -> CLI.Call { try CLI.call(for: CLI.parse(args), stdin: { "from stdin" }) }
        XCTAssertEqual(try call("tabs", "--space", "Work").params["space"] as? String, "Work")
        XCTAssertEqual(try call("browse", "click", "@e3", "--double", "--tab", "t2").method, "browse.click")
        XCTAssertEqual(try call("browse", "click", "@e3", "--tab", "t2").params["tab"] as? String, "t2")
        XCTAssertEqual(try call("browse", "fill", "#q", "two", "words").params["text"] as? String, "two words")
        XCTAssertEqual(try call("browse", "eval", "-").params["js"] as? String, "from stdin")
        XCTAssertEqual(try call("browse", "uncheck", "#a").params["off"] as? Bool, true)
        XCTAssertEqual(try call("call", "browse.text", "-p", "selector=h1").params["selector"] as? String, "h1")
        XCTAssertThrowsError(try call("browse", "pdf"), "pdf needs -o")
        XCTAssertThrowsError(try call("quit"), "there is no quit")

        XCTAssertThrowsError(try call("browse", "click", "#go", "--dubble"), "an unknown flag is an error, not dropped") {
            guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("--dubble"))
        }
        XCTAssertThrowsError(try call("browse", "fill", "#q", "-foo"))
        XCTAssertEqual(try call("browse", "fill", "#q", "--", "-foo", "bar").params["text"] as? String, "-foo bar",
                       "text that starts with - goes after --")
        XCTAssertEqual(try call("browse", "wait", "--text", "-5 items").params["text"] as? String, "-5 items",
                       "a flag's value may start with -")
        XCTAssertEqual(try call("browse", "scroll", "--by", "0,-600").params["dy"] as? Double, -600)
        XCTAssertEqual(try call("browse", "eval", "-").params["js"] as? String, "from stdin", "a lone - is an argument")
    }

    func testBatchLinesSplitLikeAShellAndInheritTheOuterFlags() throws {
        let outer = try CLI.parse(["batch", "--data-dir", "/tmp/d", "--tab", "t2", "--json"])
        let step = try CLI.batchStep(#"vane browse fill @e1 "two words" "it's" 'a\b' c\ d"#, inheriting: outer)
        XCTAssertEqual(step.positional, ["browse", "fill", "@e1", "two words", "it's", #"a\b"#, "c d"])
        XCTAssertEqual(step.value("--data-dir"), "/tmp/d")
        XCTAssertEqual(step.value("--tab"), "t2")
        XCTAssertTrue(step.has("--json"))
        XCTAssertEqual(try CLI.batchStep("browse text --tab t5", inheriting: outer).value("--tab"), "t5",
                       "a line's own --tab wins")
        XCTAssertEqual(try CLI.batchStep(#"browse fill @e1 """#, inheriting: outer).positional.last, "",
                       "an empty quoted word is still a word")
        XCTAssertThrowsError(try CLI.batchStep(#"browse fill @e1 "open"#, inheriting: outer))
        XCTAssertEqual(try CLI.batchStep(#"browse eval "/\d+/.test(\"a\\b\$\`\")""#, inheriting: outer).positional.last,
                       #"/\d+/.test("a\b$`")"#, "inside double quotes a backslash escapes only \" \\ $ and `, as in a shell")
        XCTAssertEqual(try CLI.call(for: CLI.parse(["browse", "get", "attr", "#q", "data-x"]), stdin: { "" })
            .params["name"] as? String, "data-x", "get attr takes the element first, as agent-browser does")
    }

    func testPageTextCannotWriteTerminalEscapes() {
        XCTAssertEqual(CLI.sanitize("a\u{1B}[2Jb\u{9B}c\td\ne\u{7}\u{7F}", max: 100), "a[2Jbc\td\ne")
        XCTAssertTrue(CLI.sanitize(String(repeating: "x", count: 20), max: 5).hasPrefix("xxxxx\n…"))
    }

    @MainActor func testNoMethodQuitsDeletesOrChangesSettings() {
        let names = ControlMethods.all.map(\.name)
        XCTAssertEqual(ControlMethods.find("browse.wait")?.touch(try! ControlRequest.parse(Data(#"{"method":"browse.wait","params":{"fn":"1"}}"#.utf8))),
                       .acts, "wait --fn runs the agent's script, so it shows the acting pill")
        XCTAssertEqual(ControlMethods.find("browse.snapshot")?.touch, .reads, "reads show the pill too")
        for word in ["quit", "delete", "clear", "password", "setting", "extension", "install", "cookie"] {
            XCTAssertFalse(names.contains { $0.lowercased().contains(word) }, word)
        }
    }
}
