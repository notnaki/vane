import XCTest
@testable import VaneCLI
@testable import VaneControl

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

        XCTAssertEqual(refs.assign(document: "b", keys: [99]), [1], "a new document starts over")
        XCTAssertEqual(try refs.resolve(1).document, "b")
        XCTAssertThrowsError(try refs.resolve(2), "refs from the old document are stale") {
            XCTAssertEqual(($0 as? ControlError)?.code, "stale_ref")
        }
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
        XCTAssertEqual(CLI.socketName, ControlSocket.name, "the client and the app agree on the socket's name")
    }

    func testOnlyTheSameUserMayConnect() throws {
        XCTAssertTrue(ControlPeer.allowed(uid: 501, ours: 501))
        XCTAssertFalse(ControlPeer.allowed(uid: 0, ours: 501), "not even root")
        XCTAssertFalse(ControlPeer.allowed(uid: 502, ours: 501))

        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        XCTAssertEqual(ControlPeer.uid(of: fds[0]), getuid(), "the kernel reports the peer's uid")
        XCTAssertTrue(ControlPeer.allowed(uid: try XCTUnwrap(ControlPeer.uid(of: fds[0]))))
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
    }

    func testPageTextCannotWriteTerminalEscapes() {
        XCTAssertEqual(CLI.sanitize("a\u{1B}[2Jb\u{9B}c\td\ne\u{7}", max: 100), "a[2Jbc\td\ne")
        XCTAssertTrue(CLI.sanitize(String(repeating: "x", count: 20), max: 5).hasPrefix("xxxxx\n…"))
    }

    @MainActor func testNoMethodQuitsDeletesOrChangesSettings() {
        let names = ControlMethods.all.map(\.name)
        for word in ["quit", "delete", "clear", "password", "setting", "extension", "install", "cookie"] {
            XCTAssertFalse(names.contains { $0.lowercased().contains(word) }, word)
        }
    }
}
