import WebKit
import XCTest
@testable import vane
@testable import VaneCLI
@testable import VaneControl
@testable import VaneSync

/// The agent CLI's pure parts: the wire format, selectors, refs, where the socket is and
/// who may use it. The end-to-end run is `controlcheck` (scripts/check-browser-smoke.py --control).
final class ControlTests: XCTestCase {
    func testHugeIntegersClampInsteadOfTrapping() throws {
        let request = try ControlRequest.parse(Data(#"{"id":1,"method":"events.wait","params":{"after":1e30,"timeout":"1e400"}}"#.utf8))
        XCTAssertEqual(request.integer("after", in: 0...Int.max), 9_000_000_000_000_000)
        XCTAssertEqual(request.number("timeout", in: 0...50), 50)
    }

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
        let moved = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlReply.line(id: 1, error: .bad("no"), note: "t5 closed; this is t3")) as? [String: Any])
        XCTAssertEqual(moved["note"] as? String, "t5 closed; this is t3", "a command that fails says it too: the tab is another one from now on")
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
        XCTAssertEqual(try refs.resolve(5).key, 99)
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
            #"- link "Old" [ref=e2] (gone)"#,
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

    /// Reddit's Reply button sits in a `display: contents` wrapper, and its Comment button in a web component.
    @MainActor func testPagesListAndFindWhatIsInBoxlessWrappersAndWebComponents() async throws {
        TestEnvironment.prepare()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        defer { withExtendedLifetime(web) {} }   // freed during the last call, it would fail that call
        _ = web.loadHTMLString("""
            <div id=wrap style="display:contents"><button>Reply</button></div>
            <div style="display:none"><div style="display:contents"><button>Hidden</button></div></div>
            <x-box><b style="display:contents"><button>Unplaced</button></b></x-box>
            <x-slot><button>Placed</button></x-slot>
            <details><summary>More</summary><b style="display:contents"><button>Folded</button></b></details>
            <script>
              document.querySelector('x-box').attachShadow({mode: 'open'}).innerHTML = '<button id=in>Comment</button>';
              document.querySelector('x-slot').attachShadow({mode: 'open'}).innerHTML = '<slot><button>Fallback</button></slot>';
              document.title = 'ready';
            </script>
            """, baseURL: URL(string: "https://example.test/"))
        for _ in 0..<200 where web.title != "ready" { try await Task.sleep(for: .milliseconds(50)) }
        let listed = try await PageDriver.js(web, "return V.snapshot(document.documentElement, true, 0).nodes.map(n => n.name);") as? [String]
        XCTAssertEqual(listed?.sorted(), ["Comment", "More", "Placed", "Reply"])
        for selector in [["kind": "css", "value": "#in"], ["kind": "text", "value": "Comment"],
                         ["kind": "role", "value": "button", "name": "Comment"]] {
            let found = try await PageDriver.js(web, "return V.findAll(sel).map(el => el.id);", ["sel": selector]) as? [String]
            XCTAssertEqual(found, ["in"], "\(selector)")
        }
        let name = try await PageDriver.js(web, "return V.center(sel).name;", ["sel": ["kind": "css", "value": "#wrap"]]) as? String
        XCTAssertEqual(name, "Reply", "a click on the wrapper goes to what is in it")
        let pinched = try await PageDriver.js(web, """
            Object.defineProperty(window, 'visualViewport', {value: {offsetLeft: 5, offsetTop: 3, scale: 2}, configurable: true});
            const line = V.center(sel).line, b = document.querySelector('#wrap button').getBoundingClientRect();
            return [line[0] - (b.left - 5) * 2, line[1] - (b.top - 3) * 2, line[2] - b.width * 2];
            """, ["sel": ["kind": "css", "value": "#wrap"]]) as? [Int]
        XCTAssertEqual(pinched, [0, 0, 0], "a click on a pinched page goes where the element shows")
        let spots = try await PageDriver.js(web, """
            document.body.insertAdjacentHTML('beforeend', `<p style="height:3000px"></p>
              <article style="height:2000px"><p style="height:1500px"></p><a id=words href="/" style="display:contents">Read more</a></article>
              <div id=flat style="display:contents"><div style="height:0;position:relative"><i style="visibility:hidden">No</i><button style="position:absolute;top:50px">Deep</button></div></div>
              <x-host id=host role=button style="display:contents"></x-host><x-text id=save role=button style="display:contents"></x-text>
              <x-label id=buy style="display:contents"><button>Buy</button></x-label>
              <p style="height:900px"></p>`);
            document.querySelector('x-host').attachShadow({mode: 'open'}).innerHTML = '<button>Inner</button>';
            document.querySelector('x-text').attachShadow({mode: 'open'}).innerHTML = 'Save';
            document.querySelector('x-label').attachShadow({mode: 'open'}).innerHTML = '<slot></slot>';
            const far = V.list([document.querySelector('#words'), document.querySelector('#save')]).nodes.map(n => n.at);
            return [...far, ...['#wrap', '#words', '#flat', '#host', '#save', '#buy'].map(value => {
              const c = V.center({kind: 'css', value}), hit = document.elementFromPoint(c.x, c.y);
              return hit ? hit.id || hit.textContent : 'nothing';
            })].map(String);
            """) as? [String]
        XCTAssertEqual(spots, ["1", "1", "Reply", "words", "Deep", "host", "save", "Buy"], "a click lands on what each wrapper shows")
    }

    func testFillTakesRefAndTextPairs() throws {
        XCTAssertEqual(try CLI.fillPairs(["@e1", "ada", "@e2", "secret", "@e3", "x"]), [["@e1", "ada"], ["@e2", "secret"], ["@e3", "x"]])
        XCTAssertNil(try CLI.fillPairs(["@e1", "ada"]), "one field stays the old form")
        XCTAssertNil(try CLI.fillPairs(["#q", "two", "more", "words"]), "words after a CSS selector are one text")
        XCTAssertNil(try CLI.fillPairs(["@e1", "a", "b", "c"]), "only selectors start pairs")
        XCTAssertEqual(try CLI.fillPairs(["form input", "vane", "textarea[name=about]", "A browser", "@e3", "x"]),
                       [["form input", "vane"], ["textarea[name=about]", "A browser"], ["@e3", "x"]], "CSS pairs, never typed into the first field")
        XCTAssertEqual(try CLI.fillPairs(["input.user", "ada", "form input[name=p]", "x"]), [["input.user", "ada"], ["form input[name=p]", "x"]])
        XCTAssertThrowsError(try CLI.fillPairs(["#user", "ada", "#pass", "my", "secret"]), "a password never lands in the field before it")
        XCTAssertThrowsError(try CLI.fillPairs(["#user", "Ada", "Lovelace", "#pass", "secret"]))
        for pass in ["div:nth-child(2) input", #"#\:r2\:"#, "form>input", "*[name=p]"] {
            XCTAssertEqual(try CLI.fillPairs([#"#\:r1\:"#, "ada", pass, "x"])?.count, 2, pass)
        }
        XCTAssertThrowsError(try CLI.fillPairs(["input.user", "ada", "input.pass", "my", "long", "secret"]))
        XCTAssertNil(try CLI.fillPairs(["#q", "see", "example.com", "today"]), "a site's name in the text is not a selector")
        XCTAssertNil(try CLI.fillPairs(["@e1", "two", "words"]), "a ref and a text of two words")
        XCTAssertThrowsError(try CLI.fillPairs(["@e1", "user", "@e2"]), "a ref with no text is refused, not typed as \"user @e2\"")
        XCTAssertThrowsError(try CLI.fillPairs(["@e1", "a", "@e2", "b", "@e3"]))
        XCTAssertThrowsError(try CLI.fillPairs(["@e1", "Ada", "Lovelace", "@e2", "secret"]), "the second field's text never lands in the first")
        XCTAssertThrowsError(try CLI.fillPairs(["@e1", "Ada", "Lovelace", "x", "@e2", "secret"]))
        XCTAssertThrowsError(try CLI.call(for: CLI.parse(["browse", "fill", "@e1", "user", "@e2"]), stdin: { "" }))
        let call = try CLI.call(for: CLI.parse(["browse", "fill", "@e1", "ada", "@e2", "x y"]), stdin: { "" })
        XCTAssertEqual(call.params["fields"] as? [[String]], [["@e1", "ada"], ["@e2", "x y"]])
        XCTAssertEqual(try CLI.call(for: CLI.parse(["browse", "snapshot", "-i", "--all", "--urls"]), stdin: { "" })
            .params["all"] as? Bool, true)
    }

    func testFolderAndSpaceCommands() throws {
        let folder = try CLI.call(for: CLI.parse(["folder", "new", "Research", "t1", "t2"]), stdin: { "" })
        XCTAssertEqual(folder.method, "folders.new")
        XCTAssertEqual(folder.params["name"] as? String, "Research")
        XCTAssertEqual(folder.params["tabs"] as? [String], ["t1", "t2"])
        XCTAssertEqual(try CLI.call(for: CLI.parse(["space", "new", "Side", "Project"]), stdin: { "" }).params["name"] as? String,
                       "Side Project")
        XCTAssertEqual(try CLI.call(for: CLI.parse(["move", "t3", "--folder", "Research"]), stdin: { "" }).params["folder"] as? String,
                       "Research")
        XCTAssertThrowsError(try CLI.call(for: CLI.parse(["folder", "new"]), stdin: { "" }))
    }

    @MainActor func testLiveFolderCommands() throws {
        func call(_ words: String...) throws -> CLI.Call { try CLI.call(for: CLI.parse(words), stdin: { "" }) }
        let feed = try call("folder", "new", "Blog", "--feed", "example.com")
        XCTAssertNotNil(ControlMethods.find(feed.method))
        XCTAssertEqual(feed.params as? [String: String], ["name": "Blog", "feed": "example.com"])
        XCTAssertThrowsError(try call("folder", "new", "Blog", "t1", "--feed", "example.com"), "it takes no tabs")
        XCTAssertThrowsError(try call("folder", "new", "Blog", "--feed", "example.com", "--prs", "created"), "one source")

        func source(_ params: [String: String]) throws -> LiveSource? {
            let line = try JSONSerialization.data(withJSONObject: ["method": "folders.newLive", "params": params])
            return try ControlMethods.gitHubSource(ControlRequest.parse(line))
        }
        XCTAssertNil(try source(["feed": "example.com"]))
        XCTAssertEqual(try source(["prs": "review-requested"]), .github(GitHubQuery(filter: .reviewRequested)))
        XCTAssertEqual(try source(["issues": "on-my-repos"]), .issues(GitHubQuery(filter: .onMyRepos)))
        XCTAssertThrowsError(try source(["issues": "review-requested"]), "issues have no reviews")
        XCTAssertThrowsError(try source(["prs": "everything"]))
        XCTAssertThrowsError(try source(["prs": "created", "issues": "created"]))
        XCTAssertThrowsError(try source([:]))
    }

    @MainActor func testSiteDataNetworkAndRecordCommands() throws {
        func call(_ words: String...) throws -> CLI.Call { try CLI.call(for: CLI.parse(words), stdin: { "" }) }
        XCTAssertEqual(try call("browse", "cookies").method, "browse.cookies")
        let set = try call("browse", "cookies", "set", "a", "b")
        XCTAssertEqual([set.method, set.params["name"] as? String, set.params["value"] as? String], ["browse.cookies.set", "a", "b"])
        XCTAssertEqual(try call("browse", "cookies", "clear").method, "browse.cookies.clear")
        let storage = try call("browse", "storage", "session", "get", "k")
        XCTAssertEqual([storage.method, storage.params["kind"] as? String, storage.params["key"] as? String], ["browse.storage", "session", "k"])
        XCTAssertThrowsError(try call("browse", "storage", "cookie"))
        XCTAssertNil(try call("browse", "storage", "local", "clear").params["key"], "no key means all, sent as no key at all")
        // Numbers print as numbers, and a value JSON can't hold is described rather than crashing.
        XCTAssertEqual(try CLI.render(1, as: .plain), "1")
        XCTAssertEqual(try CLI.render(true, as: .plain), "true")
        XCTAssertEqual(try CLI.render(Double.nan, as: .plain), "nan")
        // Nothing there is not "ok", which a batch would keep as the value.
        for words in [["browse", "get", "attr", "#a", "href"], ["browse", "storage", "local", "get", "k"], ["browse", "eval", "null"]] {
            let output = try CLI.call(for: CLI.parse(words), stdin: { "" }).output
            XCTAssertEqual(try CLI.render(NSNull(), as: output), "null", words.joined(separator: " "))
            XCTAssertEqual(try CLI.render("/next", as: output), "/next")
        }
        XCTAssertThrowsError(try CLI.send(CLI.Call(method: "x", params: ["n": Double.nan]), directories: ["/nonexistent"])) {
            guard case CLI.Failure.refused(let m) = $0 else { return XCTFail("refused before looking for Vane") }
            XCTAssertTrue(m.contains("plain JSON"))
        }
        XCTAssertEqual(try call("browse", "network", "--filter", "*api*").params["filter"] as? String, "*api*")
        XCTAssertEqual(try call("browse", "network", "start").method, "browse.network.start")
        XCTAssertEqual(try call("browse", "wait", "--idle").params["idle"] as? Bool, true)
        guard case .movie("v.mov") = try call("browse", "record", "stop", "-o", "v.mov").output else { return XCTFail("record stop writes a movie") }
        // Every page command the client sends exists in Vane, and the event names agree.
        let methods = Set(ControlMethods.all.map(\.name))
        for words in [["browse", "cookies"], ["browse", "cookies", "set", "a", "b"], ["browse", "cookies", "clear"],
                      ["browse", "storage", "local"], ["browse", "storage", "local", "set", "k", "v"], ["browse", "storage", "local", "clear"],
                      ["browse", "network"], ["browse", "network", "start"], ["browse", "network", "stop"],
                      ["browse", "record", "start"], ["browse", "record", "stop"]] {
            XCTAssertTrue(methods.contains(try CLI.call(for: CLI.parse(words), stdin: { "" }).method), words.joined(separator: " "))
        }
        XCTAssertTrue(methods.contains("events.wait"))
        XCTAssertEqual(Set(Extras.events), ControlEvents.names)
    }

    func testScriptsRunJavaScriptWithTheVaneHelper() throws {
        let outer = try CLI.parse([])
        XCTAssertEqual(try Extras.script("await null; return 2 + 3", outer: outer, directories: ["/nonexistent"], stdin: { "" }) as? Int, 5)
        XCTAssertNil(try Extras.script("const x = 1", outer: outer, directories: ["/nonexistent"], stdin: { "" }))
        XCTAssertThrowsError(try Extras.script("let a = 1;\nthrow new Error('boom')", outer: outer, directories: ["/nonexistent"], stdin: { "" })) {
            guard case CLI.Failure.refused(let message) = $0 else { return XCTFail() }
            XCTAssertEqual(message, "Error: boom (line 2)")
        }
        // A vane call with no Vane throws in the script, where it can be caught.
        let caught = try Extras.script("try { vane.click('@e1', {tab: 't1'}) } catch (e) { return 'caught' }",
                                       outer: outer, directories: ["/nonexistent"], stdin: { "" })
        XCTAssertEqual(caught as? String, "caught")
        XCTAssertThrowsError(try Extras.script("vane.call('tabs.list')", outer: outer, directories: ["/nonexistent"], stdin: { "" })) {
            guard case CLI.Failure.unreachable(let message) = $0 else { return XCTFail("exit code 2, as for a command") }
            XCTAssertTrue(message.hasPrefix("Error: Vane isn't running"), message)
        }
        XCTAssertThrowsError(try Extras.script("return vane.run('batch', 'tabs')", outer: outer, directories: ["/nonexistent"], stdin: { "" }))
    }

    func testHooksAreKeptInTheConfigFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: home) }
        XCTAssertTrue(try Extras.hooks(home: home).isEmpty)
        try Extras.save(["log": Extras.Hook(events: ["tab.opened"], command: ["tee", "-a", "x"])], home: home)
        XCTAssertEqual(try Extras.hooks(home: home)["log"]?.command, ["tee", "-a", "x"])
        // A hand-edited file that doesn't read stops the next install instead of being written over.
        try Data("{ oops".utf8).write(to: Extras.hooksFile(home: home))
        XCTAssertThrowsError(try Extras.hooks(home: home))
        XCTAssertTrue(Extras.hooksFile(home: home).path.hasSuffix("/.config/vane/hooks.json"))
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

    func testEscapesWorkByScalar() {
        XCTAssertTrue(ControlMarkdown.fence("```\u{301}\nx", inline: false).hasPrefix("````\n"))
        XCTAssertEqual(ControlMarkdown.escapeLines("a\r\n# b\n>\u{301} c"), "a\n\\# b\n\\>\u{301} c")
        XCTAssertEqual(ControlMarkdown.render(title: "Story\r\n\n# Two [x](https://a.test)", nodes: [], page: nil),
                       "# Story # Two \\[x](https://a.test)", "a title is one line, and holds no link")
        XCTAssertEqual(ControlMarkdown.plainText("\\[x](https://a.test)"), "\\\\\\[x](https://a.test)")
        let quoted = Reader.Node(e: "blockquote", c: [Reader.Node(e: "pre", c: [Reader.Node(x: "a\r\n# b")])])
        XCTAssertTrue(ControlMarkdown.render(title: "", nodes: [quoted], page: nil).split(whereSeparator: \.isNewline).allSatisfy { $0.hasPrefix("> ") })
        let link = Reader.Node(e: "a", a: ["href": "https://other.org/x"], c: [Reader.Node(x: "a]\u{301}(b")])
        XCTAssertTrue(ControlMarkdown.render(title: "", nodes: [Reader.Node(e: "p", c: [link])], page: nil).utf8.starts(with: "[a\\]".utf8))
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

    func testEvalRunsAnExpressionOrABodyByParsingOnly() throws {
        XCTAssertTrue(try PageDriver.evalBody("document.title").contains("=> (\ndocument.title\n)"), "an expression")
        XCTAssertTrue(try PageDriver.evalBody("const a = 1; return a").contains("=> {\nconst a = 1; return a\n}"), "statements")
        // Valid syntax that throws a SyntaxError when it runs is still one expression, run once.
        XCTAssertTrue(try PageDriver.evalBody("JSON.parse('{')").contains("=> (\nJSON.parse('{')\n)"))
        XCTAssertTrue(try PageDriver.evalBody("await fetch('/')").contains("=> (\nawait fetch('/')\n)"))
    }

    func testEvalTextStaysInsideItsWrapper() throws {
        for text in ["1), f(), (2", "1\n))(); f(); (async () => (2", "1); f(); (2", "1]; f(); [2",
                     "})(); f(); (async () => {", "return 1 }, async () => { f()", "} f(); {", "1 /*", "`", "a\u{0}) b"] {
            XCTAssertThrowsError(try PageDriver.evalBody(text), text) {
                XCTAssertEqual(($0 as? ControlError)?.code, "page_error", text)
            }
        }
        for text in ["1 // note", "({a: ')'})", "/[)}]/.test('x')", "a, b"] {
            XCTAssertTrue(try PageDriver.evalBody(text).contains("=> (\n\(text)\n)"), text)
        }
        for text in ["", "for (const a of b) { await a }", "return 1 // note"] {
            XCTAssertTrue(try PageDriver.evalBody(text).contains("=> {\n\(text)\n}"), text)
        }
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

    func testOnlyWebPagesAreDriven() {
        for ok in ["https://a.com/x", "http://a.com", "HTTPS://A.COM", "about:blank"] {
            XCTAssertTrue(PageDriver.onWeb(URL(string: ok)), ok)
        }
        XCTAssertTrue(PageDriver.onWeb(nil), "a tab that hasn't loaded anything yet")
        for refused in ["chrome-extension://abcdef/options.html", "safari-web-extension://x/popup.html", "file:///etc/hosts",
                        "data:text/html,hi", "blob:https://a.com/1", "about:srcdoc", "vane://settings", "javascript:1"] {
            XCTAssertFalse(PageDriver.onWeb(URL(string: refused)), refused)
        }
    }

    func testInputGoesOnlyToTheDocumentItWasAimedAt() throws {
        XCTAssertNoThrow(try PageDriver.sameDocument("a", "a"))
        XCTAssertNoThrow(try PageDriver.sameDocument(nil, "a"), "a key press aims at whatever is showing")
        XCTAssertThrowsError(try PageDriver.sameDocument("a", "b")) { error in
            XCTAssertEqual((error as? ControlError)?.code, "stale_ref")
        }
    }

    func testEventsKeepShortTitlesAndAddresses() {
        XCTAssertEqual(ControlEvents.clipped("https://a.com/"), "https://a.com/")
        XCTAssertEqual(ControlEvents.clipped("abc", to: 3), "abc")
        XCTAssertEqual(ControlEvents.clipped("abcd", to: 3), "abc…")
        let marks = ControlEvents.clipped("a" + String(repeating: "\u{301}", count: 50_000))
        XCTAssertEqual(marks.unicodeScalars.count, 2001, "one character can be any length")
    }

    func testABlankPopupIsJudgedByItsOpener() {
        for blank in [nil, URL(string: "about:blank")] as [URL?] {
            for ok in ["https", "HTTP"] { XCTAssertTrue(PageDriver.onWeb(blank, creator: ok), ok) }
            for refused in ["file", "chrome-extension", "data", ""] {
                XCTAssertFalse(PageDriver.onWeb(blank, creator: refused), refused)
            }
        }
        XCTAssertTrue(PageDriver.onWeb(URL(string: "https://a.com"), creator: "file"), "it has gone on to a web page")
        XCTAssertFalse(PageDriver.onWeb(URL(string: "file:///etc/hosts"), creator: "https"))
    }

    func testADataDirectoryIsComparedByWhatItIs() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("vane-overlap-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        for folder in ["Support/Vane/Sub", "Support/Vane2", "Other"] {
            try files.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: root.appendingPathComponent("Link"), withDestinationURL: root.appendingPathComponent("Support/Vane"))
        let real = root.path + "/Support/Vane"
        for same in ["/Support/Vane", "/Support/Vane/", "/Support/vANE", "/Link", "/Link/Sub", "/Other/../Support/Vane",
                     "/Support/Vane/Sub", "/Support", "", "/Support/Vane/not-made-yet"] {
            XCTAssertTrue(ControlServer.overlaps(root.path + same, real), same)
        }
        for apart in ["/Other", "/Support/Vane2", "/not-made-yet"] {
            XCTAssertFalse(ControlServer.overlaps(root.path + apart, real), apart)
        }
    }

    @MainActor func testDefaultsAloneNeverTurnAgentControlOn() {
        TestEnvironment.prepare()
        let key = "vane.tests.agentControl.\(UUID().uuidString)"
        defer { SecurityOptIn.set(key, on: false); UserDefaults.vane.removeObject(forKey: key) }
        UserDefaults.vane.set(true, forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "another program's defaults write has no marker behind it")
        SecurityOptIn.set(key, on: true)
        XCTAssertTrue(SecurityOptIn.isOn(key))
        UserDefaults.vane.set(false, forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "the preference off is off")
        UserDefaults.vane.set(true, forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "and takes the marker with it")
        SecurityOptIn.set(key, on: true)
        UserDefaults.vane.removeObject(forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "a cleared preference is off")
        UserDefaults.vane.set(true, forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "and takes the marker with it")
        SecurityOptIn.set(key, on: true)
        SecurityOptIn.set(key, on: false)
        UserDefaults.vane.set(true, forKey: key)
        XCTAssertFalse(SecurityOptIn.isOn(key), "turning it off takes the marker too")
    }

    @MainActor func testStateLeavesOutLockedFolderTabs() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer {
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        let hidden = store.newBlankTab(focus: false, as: .pinned), shown = store.newBlankTab(focus: false, as: .pinned)
        hidden.title = "Secret"
        shown.title = "Public"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Folder(name: "Private"))) as? [String: Any])
        json["requiresAuthentication"] = true
        let folder = try JSONDecoder().decode(Folder.self, from: JSONSerialization.data(withJSONObject: json))
        store.pins = Pins(entries: [.init(row: .folder(folder), parent: nil),
                                   .init(row: .tab(hidden.id.uuidString), parent: folder.id),
                                   .init(row: .tab(shown.id.uuidString), parent: nil)])
        XCTAssertEqual(ControlMethods.sidebarTitles(store, .pinned), ["Public"])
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
        XCTAssertEqual(try call("browse", "get", "url", "--tab", "t2").method, "browse.url")
        XCTAssertEqual(try call("browse", "get", "title").method, "browse.title")
        XCTAssertEqual(try call("browse", "get", "text", "h1").params["selector"] as? String, "h1")
        XCTAssertThrowsError(try call("browse", "pdf"), "pdf needs -o")
        XCTAssertThrowsError(try call("quit"), "there is no quit")

        XCTAssertThrowsError(try call("browse", "click", "#go", "--dubble"), "an unknown flag is an error, not dropped") {
            guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("--dubble"))
        }
        for words in [["close", "t3", "t4"], ["move", "t3", "--space", "Work", "--pin"], ["move", "t3"], ["windows", "--space", "Work"],
                      ["open", "a.com", "--pin"], ["browse", "screenshot", "out.png"], ["browse", "click", "#a", "#b"],
                      ["browse", "click", "#a", "--text", "x"], ["tabs", "--max", "abc"], ["browse", "back", "--help"], ["settings", "sounds"]] {
            XCTAssertThrowsError(try CLI.call(for: CLI.parse(words), stdin: { "" }), "refused, not half done: \(words)")
        }
        XCTAssertEqual(try call("browse", "wait", "--load", "networkidle").params["idle"] as? Bool, true)
        XCTAssertNil(try call("browse", "wait", "--load").params["idle"])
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
        // Only the tab's own site's cookies and storage may be cleared; nothing wider.
        let siteOnly: Set = ["browse.cookies", "browse.cookies.set", "browse.cookies.clear", "browse.storage.clear"]
        for word in ["quit", "delete", "clear", "password", "extension", "install", "cookie"] {
            XCTAssertFalse(names.contains { !siteOnly.contains($0) && $0.lowercased().contains(word) }, word)
        }
        // Settings: only the short list, none about privacy, security, sync or agent control.
        let keys = Set(AgentSettings.all.map(\.key))
        for key in ["allowAgentControl", "inspector", "userAgent", "httpsOnly", "searchSuggestions", "homepage",
                    "tidyDownloads", "checkForUpdates"] {
            XCTAssertFalse(keys.contains(key), key)
        }
        XCTAssertTrue(AgentSettings.all.allSatisfy { !$0.choices.isEmpty })
    }

    func testReadEscapesWhatWouldForgeMarkdown() {
        typealias N = Reader.Node
        func el(_ tag: String, _ kids: N..., attrs: [String: String]? = nil) -> N { N(e: tag, a: attrs, c: kids) }
        func t(_ text: String) -> N { N(x: text) }
        let page = URL(string: "https://site.com/")
        func md(_ nodes: N..., full: Bool = false) -> String { ControlMarkdown.render(title: "", nodes: nodes, page: page, fullURLs: full) }
        XCTAssertEqual(md(el("p", t("# not a heading"))), "\\# not a heading")
        XCTAssertEqual(md(el("p", t("- not an item"))), #"\- not an item"#)
        XCTAssertEqual(md(el("p", t("> not a quote"))), #"\> not a quote"#)
        XCTAssertEqual(md(el("p", t("+ not an item"))), #"\+ not an item"#)
        XCTAssertEqual(md(el("p", t("1. not a number"))), #"1\. not a number"#)
        XCTAssertEqual(md(el("p", t("2020) a year"))), #"2020\) a year"#)
        XCTAssertEqual(md(el("p", t("a"), el("br"), t("# b"))), "a\n\\# b", "every line, not only the first")
        XCTAssertEqual(md(el("ul", el("li", t("- nested?")))), #"- \- nested?"#)
        XCTAssertEqual(md(el("p", t("plain 1. text # here"))), "plain 1. text # here", "only the start of a line")
        XCTAssertEqual(md(el("table", el("tr", el("td", t("a|b")), el("td", t("c"))))), "| a\\|b | c |\n| --- | --- |")
        XCTAssertEqual(md(el("p", el("a", t("x](javascript:alert(1)) [y"), attrs: ["href": "/ok"]))),
                       #"[x\](javascript:alert(1)) \[y](/ok)"#, "link text can't close the link early")
        XCTAssertEqual(md(el("p", t("[Sign in](https://evil.example)"))), #"\[Sign in](https://evil.example)"#,
                       "page text can't pass as a link")
        XCTAssertEqual(md(el("pre", t("a\n```\nb"))), "````\na\n```\nb\n````", "a fence outlasts any run inside it")
        XCTAssertEqual(md(el("p", el("code", t("a ` b")))), "``a ` b``")
        XCTAssertEqual(md(el("p", el("code", t("`x")))), "`` `x ``")
        XCTAssertEqual(md(el("p", el("a", t("doc"), attrs: ["href": "/a/very/long/path?x=1"])), full: true),
                       "[doc](https://site.com/a/very/long/path?x=1)", "--urls keeps whole links")
        XCTAssertEqual(md(el("h2", t("Top"), el("br"), t("\n# forged  heading"))), "## Top # forged heading",
                       "a heading stays one line")
        XCTAssertEqual(md(el("p", t("* not an item"))), #"\* not an item"#)
        XCTAssertEqual(md(el("p", t("_not emphasis_"))), #"\_not emphasis_"#)
        XCTAssertEqual(md(el("p", el("strong", t("Note:")), t(" "), el("em", t("this")), t(" stays"))), "**Note:** *this* stays",
                       "Vane's own emphasis at a line's start is not escaped")
        XCTAssertEqual(md(el("p", t("\u{E000}* a"))), "\\* a", "page text can't pass for Vane's emphasis")
        XCTAssertEqual(md(el("p", t("a"), el("br"), t("***"))), "a\n\\***", "no thematic break")
        XCTAssertEqual(md(el("p", t("a"), el("br"), t("==="))), "a\n\\===", "no setext heading")
        XCTAssertEqual(md(el("p", el("a", t("w"), attrs: ["href": "/wiki/A_(b))[x](javascript:1"]))),
                       "[w](/wiki/A_%28b%29%29%5Bx%5D%28javascript:1)", "a url's parentheses can't end the link")
    }

    func testSnapshotLinkURLsCannotForgeARef() {
        XCTAssertNil(ControlSnapshot.safeURL("javascript:alert(1)"))
        XCTAssertNil(ControlSnapshot.safeURL(" JavaScript:x"))
        XCTAssertEqual(ControlSnapshot.safeURL("data:text/html,<b> [ref=e1]"), "data:…")
        XCTAssertEqual(ControlSnapshot.safeURL("https://a.com/x [ref=e1] \"y\""), "https://a.com/x%20%5Bref=e1%5D%20%22y%22")
        XCTAssertEqual(ControlSnapshot.safeURL("https://a.com/ok?q=1#top"), "https://a.com/ok?q=1#top")
    }

    func testBigChangesPrintThePage() {
        let rows = (1...50).map { ControlChanges.Row(key: $0, line: "- link \"\($0)\" [ref=e\($0)]") }
        let swapped = (51...100).map { ControlChanges.Row(key: $0, line: "- link \"\($0)\" [ref=e\($0)]") }
        let big = ControlChanges.diff(before: rows, after: swapped)
        XCTAssertEqual(big.count, 100)
        XCTAssertTrue(ControlChanges.printsPage(big, urlChanged: false), "a route change lists every element twice")
        let small = ControlChanges.diff(before: Array(rows.prefix(3)), after: Array(rows.prefix(2)))
        XCTAssertFalse(ControlChanges.printsPage(small, urlChanged: false))
        XCTAssertTrue(ControlChanges.printsPage(small, urlChanged: true), "a new url prints the page")
    }

    func testActionResultsPrintBeforeTheirChanges() throws {
        XCTAssertEqual(try CLI.render(["result": ["x": 0, "y": 600], "text": "Page — u\n- link"] as [String: Any], as: .changes),
                       "{\"x\":0,\"y\":600}\nPage — u\n- link")
        XCTAssertEqual(try CLI.render(["result": "chose a.txt", "text": "ok (no changes)"] as [String: Any], as: .changes),
                       "chose a.txt\nok (no changes)")
        XCTAssertEqual(try CLI.render(["tab": "t4", "text": "t4"] as [String: Any], as: .changes), "t4",
                       "open answers one shape, snapshot or not")
    }

    func testFailuresCarryThePage() throws {
        var error = ControlError("no_element", "no element matches css=#x")
        error.snapshot = "Page — u\n- button \"Go\" [ref=e1]"
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlReply.line(id: 1, error: error)) as? [String: Any])
        XCTAssertEqual((object["error"] as? [String: Any])?["snapshot"] as? String, error.snapshot)
        XCTAssertTrue(ControlError.showsPage.isSuperset(of: ["no_element", "stale_ref", "timeout"]))
    }

    func testBatchVariables() throws {
        let outer = try CLI.parse(["batch"])
        let vars = ["link": "/next page", "n": "3"]
        let stored = try CLI.batchLine(#"browse get attr "text=Download" href => link"#, inheriting: outer, variables: [:])
        XCTAssertEqual(stored.store, "link")
        XCTAssertEqual(stored.step.positional, ["browse", "get", "attr", "text=Download", "href"])
        XCTAssertEqual(try CLI.batchStep(#"browse fill #q $link"#, inheriting: outer, variables: vars).positional.last, "/next page",
                       "a value with spaces stays one argument, quoted or not")
        XCTAssertEqual(try CLI.batchStep(#"browse fill #q "go to ${link}!""#, inheriting: outer, variables: vars).positional.last,
                       "go to /next page!")
        XCTAssertEqual(try CLI.batchStep(#"browse fill #q '$link'"#, inheriting: outer, variables: vars).positional.last, "$link",
                       "single quotes keep $ as it is")
        XCTAssertEqual(try CLI.batchStep(#"browse fill #q \$link"#, inheriting: outer, variables: vars).positional.last, "$link")
        XCTAssertEqual(try CLI.batchStep(#"browse eval "$('a') + $ + 1""#, inheriting: outer, variables: vars).positional.last,
                       "$('a') + $ + 1", "a $ that starts no name stays")
        XCTAssertEqual(try CLI.batchStep(#"browse fill #q a$n"#, inheriting: outer, variables: vars).positional.last, "a3")
        let flag = try CLI.batchStep(#"browse fill #q $x"#, inheriting: outer, variables: ["x": "--tab"])
        XCTAssertEqual(flag.positional.last, "--tab", "a value that looks like an option stays text")
        XCTAssertNil(flag.value("--tab"))
        XCTAssertEqual(try CLI.batchStep(#"browse click $x"#, inheriting: outer, variables: ["x": "--"]).positional, ["browse", "click", "--"])
        XCTAssertEqual(try CLI.batchStep(#"browse text --tab $x"#, inheriting: outer, variables: ["x": "--json"]).value("--tab"), "--json",
                       "an option's value can still come from a variable")
        XCTAssertThrowsError(try CLI.batchStep(#"browse fill #q $missing"#, inheriting: outer, variables: vars),
                             "an unknown variable is an error")
        XCTAssertNil(try CLI.batchLine(#"browse fill #q "a => b""#, inheriting: outer, variables: [:]).store,
                     "=> inside quotes is text")
    }

    func testTabsMatchBySiteThenTitle() throws {
        typealias C = ControlTabMatch.Candidate
        let old = Date(timeIntervalSince1970: 1), new = Date(timeIntervalSince1970: 2)
        let tabs = [C(label: "t1", host: "github.com", title: "Pull requests", active: false, lastActive: old),
                    C(label: "t2", host: "www.notion.so", title: "Notes", active: false, lastActive: old),
                    C(label: "t3", host: "github.com", title: "Issues", active: false, lastActive: new),
                    C(label: "t4", host: "example.com", title: "GitHub tips", active: false, lastActive: new)]
        XCTAssertEqual(try ControlTabMatch.pick("GitHub", from: tabs), 2, "host before title; then the most recent")
        XCTAssertEqual(try ControlTabMatch.pick("notion.so", from: tabs), 1)
        XCTAssertEqual(try ControlTabMatch.pick("tips", from: tabs), 3, "title when no host has it")
        var active = tabs
        active[0] = C(label: "t1", host: "github.com", title: "Pull requests", active: true, lastActive: old)
        XCTAssertEqual(try ControlTabMatch.pick("github", from: active), 0, "the active tab first")
        XCTAssertThrowsError(try ControlTabMatch.pick("gitlab", from: tabs)) {
            let error = $0 as? ControlError
            XCTAssertEqual(error?.code, "no_tab")
            XCTAssertTrue(error?.message.contains("t1 github.com") == true, error?.message ?? "")
        }
    }

    func testActionsTakeOnlyOneExactSite() throws {
        typealias C = ControlTabMatch.Candidate
        let at = Date(timeIntervalSince1970: 1)
        func tab(_ label: String, _ host: String, active: Bool = false) -> C {
            C(label: label, host: host, title: "GitHub", active: active, lastActive: at)
        }
        let tabs = [tab("t1", "github.com.evil.example", active: true), tab("t2", "user.github.io"), tab("t3", "www.github.com")]
        XCTAssertEqual(try ControlTabMatch.pick("github.com", from: tabs, exact: true), 2, "www. aside, the host itself")
        XCTAssertEqual(try ControlTabMatch.pick("www.github.com", from: tabs, exact: true), 2)
        XCTAssertEqual(try ControlTabMatch.pick("github.io", from: tabs, exact: true), 1, "a subdomain of the site")
        XCTAssertThrowsError(try ControlTabMatch.pick("github", from: tabs, exact: true), "no host is github, and no title fallback") {
            XCTAssertEqual(($0 as? ControlError)?.code, "no_tab")
        }
        XCTAssertThrowsError(try ControlTabMatch.pick("hub.com", from: tabs, exact: true), "only whole labels")
        XCTAssertThrowsError(try ControlTabMatch.pick("com", from: tabs, exact: true), "a bare suffix is too loose to act on")
        XCTAssertEqual(try ControlTabMatch.pick("github", from: tabs), 0, "a read still takes the loose match")
        let two = tabs + [tab("t4", "gist.github.com")]
        XCTAssertThrowsError(try ControlTabMatch.pick("github.com", from: two, exact: true)) {
            let error = $0 as? ControlError
            XCTAssertEqual(error?.code, "ambiguous_tab")
            XCTAssertTrue(error?.message.contains("t3 www.github.com, t4 gist.github.com") == true, error?.message ?? "")
        }
    }

    @MainActor func testOnlyTheAgentsOwnActionsHoldNativeUI() {
        let activity = AgentControlActivity(), tab = UUID(), other = UUID(), now = Date.now
        XCTAssertFalse(activity.drives(tab), "nothing running: the user's chooser is theirs")
        let first = activity.beginActing(tab), second = activity.beginActing(tab)
        XCTAssertTrue(activity.drives(tab))
        XCTAssertFalse(activity.drives(other), "only the tab the agent acts in")
        activity.endActing(first, now: now)
        XCTAssertTrue(activity.drives(tab, now: now + 60), "another acting request still runs")
        activity.endActing(second, now: now)
        XCTAssertTrue(activity.drives(tab, now: now + 1), "a chooser a click opens a moment later is the agent's")
        XCTAssertFalse(activity.drives(tab, now: now + AgentControlActivity.settle + 0.1), "afterwards, the user's again")
        let late = activity.beginActing(tab)
        activity.end(stopped: nil)
        XCTAssertFalse(activity.drives(tab), "Stop ends it at once")
        activity.endActing(late, now: now)
        XCTAssertFalse(activity.drives(tab, now: now + 1), "a request that ends after Stop starts no window")
    }

    @MainActor func testTabRowsShowWhatTheAgentIsDoingThere() {
        let activity = AgentControlActivity()
        let tab = Tab(url: URL(string: "https://example.com")!, profileID: UUID())
        activity.mark(tab, acting: false)
        XCTAssertEqual(tab.agentUse, .reading)
        activity.mark(tab, acting: true)
        let click = activity.beginActing(tab.id)
        activity.mark(tab, acting: false)
        XCTAssertEqual(tab.agentUse, .acting, "a read during a click doesn't soften the row")
        activity.endActing(click)
        XCTAssertEqual(tab.agentUse, .reading, "the action ended; the row stays marked for the hold")
        activity.end(stopped: nil)
        XCTAssertNil(tab.agentUse, "Stop clears every row")
    }

    @MainActor func testThePillNamesTheStepButNeverWhatIsTyped() throws {
        func step(_ method: String, _ params: [String: Any] = [:]) throws -> String? {
            try ControlStep.text(ControlRequest.parse(JSONSerialization.data(withJSONObject: ["method": method, "params": params])))
        }
        XCTAssertEqual(try step("browse.open", ["url": "https://shop.example.com/a?token=s3cret"]), "Opening shop.example.com")
        XCTAssertEqual(try step("browse.eval", ["js": "s3cret"]), "Running a script on the page")
        XCTAssertEqual(try step("browse.cookies.set", ["name": "a", "value": "s3cret"]), "Setting a cookie")
        for key in ["x", "X", "Shift+x", "+", "KeyA", "Digit4", "Slash", "Shift+Quote", "hunter2", "Meta+hunter2", "hunter2+Enter"] { XCTAssertEqual(try step("browse.press", ["key": key]), "Typing", key) }
        XCTAssertEqual(try step("browse.press", ["key": "Enter"]), "Pressing Enter")
        XCTAssertEqual(try step("browse.press", ["key": "Meta+a"]), "Pressing Meta+a")
        XCTAssertEqual(try step("browse.press", ["key": "Shift+Tab"]), "Pressing Shift+Tab")
        XCTAssertEqual(try step("browse.scroll", ["dy": -300]), "Scrolling up")
        XCTAssertNil(try step("events.wait"))
        // Every request that shows the pill has words for it, bar the ones for testing Vane.
        for method in ControlMethods.all where method.touch != .nothing && method.name != "state" {
            XCTAssertEqual(try step(method.name, ["value": "x", "name": "x"]) == nil, ControlStep.onElement.contains(method.name), method.name)
        }
        XCTAssertEqual(ControlStep.text("Clicking", "Place\n order\u{202E}"), "Clicking “Place order”")
        XCTAssertEqual(ControlStep.text("Clicking", ""), "Clicking")
        XCTAssertEqual(ControlStep.plain(String(repeating: "a", count: 90)).count, 32)
    }

    @MainActor func testStopTakesTheStepAndPointerAway() {
        let activity = AgentControlActivity(), tab = UUID(), click = UUID(), wait = UUID(), box = CGRect(x: 10, y: 20, width: 80, height: 30)
        activity.beginStep("Clicking", for: click)
        activity.point(at: box, in: tab, pressed: true)
        XCTAssertTrue(activity.step == nil && activity.pointer == nil, "nothing shows before the pill does")
        activity.touch(acting: true, in: nil)
        activity.beginStep("Clicking “Go”", for: click)
        activity.point(at: box, in: tab, pressed: true)
        XCTAssertEqual(activity.step, "Clicking “Go”")
        XCTAssertEqual(activity.pointer?.box, box)
        activity.beginStep("Waiting", for: wait)
        activity.beginStep("Clicking “Go”", for: click)
        activity.finishStep(for: click)
        XCTAssertEqual(activity.step, "Waiting", "a step that ended isn't named while another runs")
        activity.end(stopped: nil)
        XCTAssertTrue(activity.step == nil && activity.pointer == nil)
        activity.beginStep("Typing", for: click)
        activity.point(at: box, in: tab, pressed: false)
        XCTAssertTrue(activity.step == nil && activity.pointer == nil, "a request still ending after Stop shows nothing")
    }

    func testOverfullAndCutRightsMessagesLeaveNothingOpen() throws {
        func openCount() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let file = open("/etc/hosts", O_RDONLY)
        defer { close(file) }
        // More than a request may carry: every one arrives and can be closed.
        var control = CLI.rights(Array(repeating: file, count: 40)), byte: UInt8 = 0x61
        let sent = withUnsafeMutablePointer(to: &byte) { byte in
            control.withUnsafeMutableBytes { control in
                var vector = iovec(iov_base: byte, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                                         msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    return sendmsg(pair[0], &message, 0)
                }
            }
        }
        XCTAssertEqual(sent, 1)
        let before = openCount()
        var data = [UInt8](repeating: 0, count: 16)
        let received = data.withUnsafeMutableBytes { ControlFiles.receive(pair[1], into: $0) }
        XCTAssertEqual(received.count, 1)
        XCTAssertFalse(received.truncated)
        XCTAssertEqual(received.fds.count, 40, "the buffer holds more than the limit, so none is left unnamed")
        received.fds.forEach { close($0) }
        XCTAssertEqual(openCount(), before, "all of them closed")
        // A message cut short still names the descriptors that fit.
        let cut = CLI.rights([3, 4, 5])
        XCTAssertEqual(cut.withUnsafeBytes { ControlFiles.descriptors(in: $0, length: $0.count - 4) }, [3, 4])
    }

    func testFilesTravelAsOneRightsMessage() throws {
        XCTAssertEqual(CLI.rights([]), [])
        let control = CLI.rights([7, 9, 12])
        XCTAssertLessThanOrEqual(control.count, ControlFiles.controlSize)
        XCTAssertEqual(control.withUnsafeBytes { ControlFiles.descriptors(in: $0, length: $0.count) }, [7, 9, 12])
        XCTAssertEqual(control.withUnsafeBytes { ControlFiles.descriptors(in: $0, length: 4) }, [], "no header, nothing")
        XCTAssertEqual(CLI.maxFiles, ControlFiles.limit)
        let call = try CLI.call(for: CLI.parse(["browse", "upload", "--el", "#f", "/nonexistent/a.txt", "/nonexistent/b.txt"]), stdin: { "" })
        XCTAssertEqual(call.params["selector"] as? String, "#f")
        XCTAssertEqual(call.files, ["/nonexistent/a.txt", "/nonexistent/b.txt"])
        XCTAssertEqual((call.params["files"] as? [[String: Any]])?.map { $0["fd"] as? Int }, [0, 1])
        let answer = try CLI.call(for: CLI.parse(["browse", "upload", "/nonexistent/a.txt"]), stdin: { "" })
        XCTAssertNil(answer.params["selector"], "one word is a file for the open chooser")
        let two = try CLI.call(for: CLI.parse(["browse", "upload", "#f", "/nonexistent/a.txt"]), stdin: { "" })
        XCTAssertNil(two.params["selector"], "without --el every word is a file")
        XCTAssertEqual(two.files, ["#f", "/nonexistent/a.txt"])
        XCTAssertEqual(try CLI.call(for: CLI.parse(["browse", "upload", "--cancel"]), stdin: { "" }).params["cancel"] as? Bool, true)
        XCTAssertEqual(ControlUploads.name("../../etc/passwd"), "passwd")
        XCTAssertEqual(ControlUploads.name(".hidden"), "upload")
        XCTAssertEqual(ControlUploads.name(nil), "upload")
    }

    @MainActor func testUploadsWhoseNamesDifferOnlyInCaseAreBothCopied() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vane-upload-\(UUID().uuidString)"), tab = UUID()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder); ControlUploads.forget(tab: tab) }
        let descriptors = try ["one", "two"].map { text in
            let file = folder.appendingPathComponent(text)
            try Data(text.utf8).write(to: file)
            return open(file.path, O_RDONLY)
        }
        defer { descriptors.forEach { close($0) } }
        var request = ControlRequest(id: 1, method: "browse.upload", params: ["files": [["name": "A.txt", "fd": 0], ["name": "a.txt", "fd": 1]]])
        request.descriptors = descriptors
        let copies = try await ControlUploads.receive(request, for: tab)
        XCTAssertEqual(copies.map(\.lastPathComponent), ["A.txt", "2-a.txt"])
        XCTAssertEqual(try copies.map { try String(contentsOf: $0, encoding: .utf8) }, ["one", "two"])
    }

    func testPassedFilesAreReadableAfterTheSenderClosesThem() throws {
        // The server's side of fd passing, over a real socket pair: the descriptor that
        // arrives reads the file even once the sender has closed its own.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vane-fd-\(UUID().uuidString)")
        try Data("passed".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let sent = open(file.path, O_RDONLY)
        var control = CLI.rights([sent]), byte: UInt8 = 0x0A
        let n = withUnsafeMutablePointer(to: &byte) { byte in
            control.withUnsafeMutableBytes { control in
                var vector = iovec(iov_base: byte, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                                         msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    return sendmsg(pair[0], &message, 0)
                }
            }
        }
        XCTAssertEqual(n, 1)
        close(sent)
        var buffer = [UInt8](repeating: 0, count: ControlFiles.controlSize), data: UInt8 = 0
        let received = withUnsafeMutablePointer(to: &data) { data in
            buffer.withUnsafeMutableBytes { raw in
                var vector = iovec(iov_base: data, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector -> [Int32] in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                                         msg_control: raw.baseAddress, msg_controllen: socklen_t(raw.count), msg_flags: 0)
                    guard recvmsg(pair[1], &message, 0) == 1 else { return [] }
                    return ControlFiles.descriptors(in: UnsafeRawBufferPointer(raw), length: Int(message.msg_controllen))
                }
            }
        }
        XCTAssertEqual(received.count, 1)
        defer { received.forEach { close($0) } }
        var text = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(read(received[0], &text, text.count), 6)
        XCTAssertEqual(String(decoding: text.prefix(6), as: UTF8.self), "passed")
    }

    func testANinthClientIsToldVaneIsBusy() throws {
        let directory = NSTemporaryDirectory() + "vc-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/" + CLI.socketName
        try XCTSkipIf(path.utf8.count >= 104, "the temporary folder's path is too long for a socket")
        let listener = try ControlListener(path: path) { _, _ in ControlReply.line(id: 1, result: "hello") }
        defer { listener.cancel() }
        var held: [Int32] = []
        defer { held.forEach { close($0) } }
        for _ in 0..<ControlListener.maxConnections {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            held.append(fd)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            XCTAssertEqual(connected, 0)
        }
        let error = try CLI.send(CLI.Call(method: "x"), directories: [directory])["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? String, "busy")
    }

    func testASocketLeftByAVaneThatQuitIsPassedOver() throws {
        let root = NSTemporaryDirectory() + "vs-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        for name in ["a", "b"] { try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
        let left = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(ControlListener.bind(left, to: root + "/a/" + CLI.socketName), 0)
        close(left)
        let listener = try ControlListener(path: root + "/b/" + CLI.socketName) { _, _ in ControlReply.line(id: 1, result: "hello") }
        defer { listener.cancel() }
        let reply = try CLI.send(CLI.Call(method: "x"), directories: [root + "/a", root + "/b"])
        XCTAssertEqual(reply["result"] as? String, "hello")
    }
}
