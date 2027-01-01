import Foundation
import XCTest
@testable import VaneCLI
@testable import VaneControl

/// The mistakes agents make with the `vane` client, and that each gets an answer saying what
/// to do instead of a wrong action, a silent "ok" or the whole help.
final class ControlMistakeTests: XCTestCase {
    private func call(_ words: String...) throws -> CLI.Call { try CLI.call(for: CLI.parse(words), stdin: { "" }) }

    /// What a command is refused with; fails when it isn't.
    private func refusal(_ words: [String], line: UInt = #line) -> String {
        do { _ = try CLI.call(for: CLI.parse(words), stdin: { "" }); XCTFail("took \(words)", line: line); return "" }
        catch CLI.Failure.refused(let message) { return message } catch { XCTFail("\(error)", line: line); return "" }
    }

    func testAWrongCommandNamesTheRightOneWithoutTheWholeHelp() {
        for (words, want) in [(["goto", "a.com"], "vane browse open"), (["click", "@e1"], "vane browse click"),
                              (["browse", "navigate", "a.com"], "vane browse open"), (["browse", "tabs"], "vane tabs"),
                              (["brwose", "url"], "vane browse"), (["browse", "snapshto"], "vane browse snapshot")] {
            let message = refusal(words)
            XCTAssertTrue(message.contains("did you mean `\(want)`"), message)
            XCTAssertLessThan(message.count, 200)
        }
        XCTAssertFalse(refusal(["xyzzy"]).contains("did you mean"))
        XCTAssertTrue(refusal(["browse", "click", "#a", "--dubble"]).contains("did you mean --double"))
        XCTAssertTrue(refusal(["browse"]).contains("quote each command"), "what `vane batch browse url` runs as its first line")
    }

    func testAWordTooManySaysWhatToDoInstead() {
        for (words, want) in [(["close", "t3", "t4"], "one tab at a time"), (["browse", "screenshot", "out.png"], "-o FILE"),
                              (["browse", "wait", "3"], "--timeout SECONDS"), (["script", "a.js", "extra"], "extra"),
                              (["browse", "click", "two", "words"], "in quotes")] {
            XCTAssertTrue(refusal(words).contains(want), refusal(words))
        }
        XCTAssertTrue(refusal(["script", "a.js", "--count", "3"]).contains("--count"))
    }

    func testAnOptionsValueMayFollowAnEqualsSign() throws {
        XCTAssertEqual(try call("browse", "url", "--tab=t1").params["tab"] as? String, "t1")
        XCTAssertEqual(try call("browse", "wait", "--text=a=b").params["text"] as? String, "a=b")
        XCTAssertEqual(try call("call", "x", "-p", "k=v").params["k"] as? String, "v")
    }

    func testWaitRefusesWhatItWouldNotWaitFor() throws {
        XCTAssertTrue(refusal(["browse", "wait", "--timeout", "5000"]).contains("seconds"), "milliseconds would be an hour")
        XCTAssertNoThrow(try call("browse", "wait", "--timeout", "600"))
        XCTAssertTrue(refusal(["browse", "wait", "--load", "banana"]).contains("banana"))
        for load in ["load", "domcontentloaded"] { XCTAssertNil(try call("browse", "wait", "--load", load).params["idle"]) }
        let gone = try call("browse", "wait", "--text", "Loading", "--gone", "--url", "*/x")
        XCTAssertEqual(gone.params["gone"] as? Bool, true)
        XCTAssertEqual(gone.params["url"] as? String, "*/x")
        XCTAssertTrue(refusal(["browse", "wait", "--gone"]).contains("--text or --selector"))
    }

    func testFillWithoutTextIsRefusedAndAnEmptyTextEmptiesTheField() throws {
        XCTAssertTrue(refusal(["browse", "fill", "#notes"]).contains("''"))
        XCTAssertTrue(refusal(["browse", "type", "#notes"]).contains("TEXT"))
        XCTAssertEqual(try call("browse", "fill", "#notes", "").params["text"] as? String, "")
    }

    func testScrollTakesADirection() throws {
        XCTAssertEqual(try call("browse", "scroll", "down").params["to"] as? String, "down")
        XCTAssertNil(try call("browse", "scroll", "bottom").params["selector"])
        XCTAssertEqual(try call("browse", "scroll", "up", "300").params["dy"] as? Double, -300)
        XCTAssertEqual(try call("browse", "scroll", "#list").params["selector"] as? String, "#list")
        XCTAssertTrue(refusal(["browse", "scroll", "#list", "300"]).contains("--by"))
    }

    func testANewFileIsNamedForWhatIsInIt() throws {
        XCTAssertTrue(refusal(["browse", "screenshot", "-o", "x.jpg"]).contains("x.png"))
        XCTAssertTrue(refusal(["browse", "record", "stop", "-o", "demo.mp4"]).contains("demo.mov"))
        XCTAssertTrue(refusal(["browse", "screenshot", "-o", "/no/such/folder/x.png"]).contains("no folder /no/such/folder"))
        XCTAssertTrue(refusal(["browse", "record", "start", "--fps", "60"]).contains("1 to 15"))
        guard case .image(let file) = try call("browse", "screenshot").output else { return XCTFail("a picture") }
        XCTAssertTrue(file.hasPrefix(NSTemporaryDirectory()), "not into the current folder, which may be a git repo: \(file)")
        guard case .image(let other) = try call("browse", "screenshot").output else { return XCTFail("a picture") }
        XCTAssertNotEqual(file, other)
    }

    func testABatchLineIsNotAShellLine() throws {
        let outer = try CLI.parse(["batch", "--no-snapshot"])
        for line in ["browse url && browse title", "browse url | head", "browse url # note", "browse url > x", "tabs ; windows"] {
            XCTAssertThrowsError(try CLI.batchStep(line, inheriting: outer), line) {
                guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
                XCTAssertTrue(message.contains("isn't a shell line"), message)
            }
        }
        XCTAssertEqual(try CLI.batchStep("browse fill '#q' '&&'", inheriting: outer).positional.last, "&&", "quoted, it is text")
        XCTAssertEqual(try CLI.batchStep("browse click #go", inheriting: outer).positional.last, "#go")
        XCTAssertTrue(try CLI.batchStep("browse click #go", inheriting: outer).has("--no-snapshot"), "the batch's own option reaches its steps")
        XCTAssertFalse(try CLI.batchStep("tabs", inheriting: outer).has("--no-snapshot"))
    }

    func testACutSaysHowMuchIsMissingAndHowToReadOn() throws {
        let text = String(repeating: "x", count: 10) + String(repeating: "y", count: 10)
        let cut = CLI.sanitize(text, max: 10, resumable: true)
        XCTAssertTrue(cut.hasPrefix(String(repeating: "x", count: 10) + "\n…") && cut.contains("10 of 20") && cut.contains("--from 10"), cut)
        XCTAssertEqual(CLI.sanitize(text, max: 10, from: 10, resumable: true), String(repeating: "y", count: 10))
        XCTAssertFalse(CLI.sanitize(text, max: 10).contains("--from"), "a command that acts would act again")
        XCTAssertEqual(CLI.sanitize(text, max: 30), text)
        XCTAssertNoThrow(try call("browse", "read", "--from", "12000"))
        XCTAssertTrue(refusal(["browse", "click", "#a", "--from", "5"]).contains("--from"))
    }

    func testAMethodIsFoundByAnyPartOfItsName() throws {
        let all = [["name": "tabs.open", "summary": "url"], ["name": "browse.open", "summary": "url"], ["name": "activate", "summary": "tab"]]
        XCTAssertEqual(try CLI.render(all, as: .methods("open")), "tabs.open\turl\nbrowse.open\turl")
        XCTAssertThrowsError(try CLI.render(all, as: .methods("opne")), "nothing printed reads as done")
    }

    func testHelpForOneCommandIsOnlyItsOwn() {
        XCTAssertTrue(CLI.help(for: ["browse", "click"]).contains("click SEL"))
        XCTAssertFalse(CLI.help(for: ["browse", "click"]).contains("live folder"))
        XCTAssertTrue(CLI.help(for: ["tabs"]).contains("tabs [--space S]"))
        XCTAssertEqual(CLI.help(for: []), CLI.usage)
        XCTAssertEqual(CLI.help(for: ["nonsense"]), CLI.usage)
    }

    func testUninstallIsNotAnsweredWithInstall() {
        let message = refusal(["uninstall"])
        XCTAssertTrue(message.contains("unknown command uninstall") && !message.contains("vane install"), message)
    }

    /// `vane install` in a home folder of its own, as Settings' Install button runs it.
    func testInstallLinksTheCommandAndTeachesTheAgentsThatAreHere() throws {
        let files = FileManager.default, home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString
        defer { try? files.removeItem(atPath: home) }
        try files.createDirectory(atPath: home, withIntermediateDirectories: true)
        let me = "/Applications/Vane.app/Contents/Helpers/vane", link = home + "/.local/bin/vane"
        let general = home + "/.agents/skills/vane/SKILL.md", claude = home + "/.claude/skills/vane/SKILL.md"

        XCTAssertNoThrow(try CLI.checkFits(CLI.parse(["install", "--check"])), "what the button asks first")
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "missing: general", "and who would get it")
        XCTAssertEqual(try CLI.install(home: home, me: me), [link, general])
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link), me)
        XCTAssertEqual(try String(contentsOfFile: general, encoding: .utf8), Skill.text)
        XCTAssertFalse(files.fileExists(atPath: home + "/.claude"), "no folder for an agent that isn't here")
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general")

        try files.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general", "Claude Code came later: theirs to pick, nothing to nag about")
        XCTAssertEqual(try CLI.install(home: home, me: me), [link, general], "a plain install keeps to what was picked")
        XCTAssertEqual(try CLI.install(home: home, only: ["general", "claude-code"], me: me), [link, general, claude])
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general, claude-code")

        try Data((Skill.text + "\n- A line from an older Vane.").utf8).write(to: URL(fileURLWithPath: claude))
        XCTAssertEqual(CLI.installed(home: home, me: me).state, .outdated)
        _ = try CLI.install(home: home, me: me)
        let moved = "/Users/ada/Applications/Vane.app/Contents/Helpers/vane"
        XCTAssertEqual(CLI.installed(home: home, me: moved).state, .outdated, "Vane was moved")
        _ = try CLI.install(home: home, me: moved)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link), moved)
    }

    /// The ticks under the Install button: exactly the agents picked have the skill afterwards.
    func testInstallForOnlyTheAgentsPicked() throws {
        let files = FileManager.default, home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString
        defer { try? files.removeItem(atPath: home) }
        try files.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        let me = "/Applications/Vane.app/Contents/Helpers/vane", link = home + "/.local/bin/vane"
        let general = home + "/.agents/skills/vane", claude = home + "/.claude/skills/vane"
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "missing: general, claude-code")

        XCTAssertEqual(try CLI.install(home: home, only: ["claude-code"], me: me), [link, claude + "/SKILL.md"])
        XCTAssertFalse(files.fileExists(atPath: home + "/.agents"))
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: claude-code")

        XCTAssertEqual(try CLI.install(home: home, only: ["general"], me: me), [link, general + "/SKILL.md", "removed " + claude + "/SKILL.md"])
        XCTAssertFalse(files.fileExists(atPath: claude))
        XCTAssertTrue(files.fileExists(atPath: home + "/.claude/skills"), "only Vane's own folder goes")
        XCTAssertEqual(try CLI.install(home: home, me: me), [link, general + "/SKILL.md"], "an update doesn't bring back what was taken away")

        // Something of theirs beside the skill keeps the folder.
        try Data("mine".utf8).write(to: URL(fileURLWithPath: general + "/notes.md"))
        XCTAssertEqual(try CLI.install(home: home, only: [], me: me), [link, "removed " + general + "/SKILL.md"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: general), ["notes.md"])
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: no agents")
        XCTAssertEqual(try CLI.install(home: home, me: me), [link, general + "/SKILL.md", claude + "/SKILL.md"], "asked for in so many words, with none to keep to")

        // Another skill called `vane`, for an agent that wasn't picked, is nobody's business here.
        let theirs = "---\nname: vane\ndescription: Reads weather vanes.\n---\n"
        try Data(theirs.utf8).write(to: URL(fileURLWithPath: claude + "/SKILL.md"))
        XCTAssertEqual(try CLI.install(home: home, only: ["general"], me: me), [link, general + "/SKILL.md"])
        XCTAssertEqual(try String(contentsOfFile: claude + "/SKILL.md", encoding: .utf8), theirs)
        XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general")
    }

    /// Where one agent's skill is a link to the other's, taking it from one takes it from both: linked
    /// by the skills folder, Vane's own in it, or only the file, whether or not what it leads to is there yet.
    func testInstallForOneAgentIsRefusedWhereTheSkillsAreOne() throws {
        let files = FileManager.default, me = "/Applications/Vane.app/Contents/Helpers/vane"
        for (link, target) in [("skills", "../.agents/skills"), ("skills/vane", "../../.agents/skills/vane"),
                               ("skills/vane/SKILL.md", "../../../.agents/skills/vane/SKILL.md")] {
            let home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString, general = home + "/.agents/skills/vane/SKILL.md"
            defer { try? files.removeItem(atPath: home) }
            try files.createDirectory(atPath: ((home + "/.claude/" + link) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: home + "/.claude/" + link, withDestinationPath: target)
            func refused(_ only: [String], line: UInt = #line) {
                XCTAssertThrowsError(try CLI.install(home: home, only: only, me: me), link, line: line) {
                    guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\(link): \($0)", line: line) }
                    XCTAssertTrue(message.contains("lead to the same place"), message, line: line)
                }
            }
            refused(["claude-code"])
            XCTAssertFalse(files.fileExists(atPath: home + "/.local") || files.fileExists(atPath: general), "\(link): all of it or none")
            _ = try CLI.install(home: home, me: me)
            XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general, claude-code", link)
            refused(["claude-code"]); refused(["general"])
            XCTAssertEqual(try String(contentsOfFile: general, encoding: .utf8), Skill.text, link)
            _ = try CLI.install(home: home, only: [], me: me)
            XCTAssertFalse(files.fileExists(atPath: general), link)
            refused(["claude-code"])
            _ = try CLI.install(home: home, only: ["general", "claude-code"], me: me)
            XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general, claude-code", "\(link): and back again")
        }
        // A link that leads nowhere until the skill is written: what was just written isn't taken away again.
        for (link, target, only) in [(".claude", ".agents", nil), (".claude/skills", "../.agents/./skills", ["general"])] as [(String, String, [String]?)] {
            let home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString
            defer { try? files.removeItem(atPath: home) }
            try files.createDirectory(atPath: ((home + "/" + link) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: home + "/" + link, withDestinationPath: target)
            XCTAssertEqual(try CLI.install(home: home, only: only, me: me), [home + "/.local/bin/vane", home + "/.agents/skills/vane/SKILL.md"], link)
            XCTAssertEqual(CLI.installed(home: home, me: me).line, "installed: general, claude-code", link)
        }
        // A link that leads to itself is an error, not a hang.
        let home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString
        defer { try? files.removeItem(atPath: home) }
        try files.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: home + "/.claude/skills", withDestinationPath: "skills")
        XCTAssertThrowsError(try CLI.install(home: home, only: ["claude-code"], me: me))
    }

    func testTheAgentsToInstallForAreNamed() throws {
        XCTAssertNoThrow(try CLI.checkFits(CLI.parse(["install", "--only", "claude-code,general"])))
        XCTAssertEqual(try CLI.agents(named: "claude-code, general"), ["general", "claude-code"])
        XCTAssertEqual(try CLI.agents(named: "codex,general"), ["general"], "the folder Codex reads")
        XCTAssertEqual(try CLI.agents(named: "none"), [])
        for wrong in ["", "claude", "none,codex", "claude-code,nope"] {
            XCTAssertThrowsError(try CLI.agents(named: wrong), wrong) {
                guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
                XCTAssertTrue(message.contains("claude-code") && message.contains("none"), message)
            }
        }
        for words in [["install", "claude-code"], ["install", "--check", "--only", "general"]] {
            XCTAssertThrowsError(try CLI.checkFits(CLI.parse(words))) {
                guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
                XCTAssertTrue(message.contains("--only"), message)
            }
        }
    }

    func testInstallLeavesAnotherProgramCalledVaneAlone() throws {
        let files = FileManager.default, home = NSTemporaryDirectory() + "vane-install-" + UUID().uuidString
        defer { try? files.removeItem(atPath: home) }
        try files.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        let me = "/Applications/Vane.app/Contents/Helpers/vane", link = home + "/.local/bin/vane", other = home + "/.local/pipx/venvs/vane/bin/vane"
        try files.createSymbolicLink(atPath: link, withDestinationPath: other)
        XCTAssertEqual(CLI.installed(home: home, me: me).state, .missing)
        XCTAssertThrowsError(try CLI.install(home: home, me: me)) {
            guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains(other), message)
        }
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link), other)
        XCTAssertFalse(files.fileExists(atPath: home + "/.agents"), "all of it or none")

        try files.removeItem(atPath: link)
        let skill = home + "/.agents/skills/vane/SKILL.md", theirs = "---\nname: vane\ndescription: Reads weather vanes.\n---\n"
        try files.createDirectory(atPath: home + "/.agents/skills/vane", withIntermediateDirectories: true)
        try Data(theirs.utf8).write(to: URL(fileURLWithPath: skill))
        XCTAssertEqual(CLI.installed(home: home, me: me).state, .missing)
        for install in [{ _ = try CLI.install(home: home, me: me) },
                        { _ = try CLI.installSkill(target: "codex", project: false, home: home, cwd: home) }] {
            XCTAssertThrowsError(try install()) {
                guard case CLI.Failure.refused(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
                XCTAssertTrue(message.contains(skill), message)
            }
        }
        XCTAssertEqual(try String(contentsOfFile: skill, encoding: .utf8), theirs)
        XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: link), "all of it or none")
    }

    func testAMissingDataFolderIsNotAVaneThatIsOff() {
        XCTAssertThrowsError(try CLI.send(CLI.Call(method: "tabs.list"), directories: ["/no/such/folder"])) {
            guard case CLI.Failure.unreachable(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("no folder /no/such/folder") && !message.contains("turn on"), message)
        }
    }

    func testStopIsToldApartFromAVaneThatIsNotThere() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        XCTAssertThrowsError(try CLI.send(CLI.Call(method: "tabs.list"), directories: [folder])) {
            guard case CLI.Failure.unreachable? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
        }
        try Data().write(to: URL(fileURLWithPath: folder + "/" + CLI.stoppedName))
        XCTAssertEqual(CLI.stoppedName, ControlServer.stoppedName)
        XCTAssertThrowsError(try CLI.send(CLI.Call(method: "tabs.list"), directories: [folder])) {
            guard case CLI.Failure.stopped(let message)? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("pressed Stop") && !message.contains("turn on"), message)
        }
        // A script can't catch it and carry on.
        let outer = try CLI.parse(["--data-dir", folder])
        XCTAssertThrowsError(try Extras.script("try { vane.tabs() } catch {} return 'went on'", outer: outer, directories: [folder], stdin: { "" })) {
            guard case CLI.Failure.stopped? = $0 as? CLI.Failure else { return XCTFail("\($0)") }
        }
    }

    func testAScriptsMistakesAreNamedWithTheirLine() throws {
        let outer = try CLI.parse([])
        func failure(_ source: String) -> String {
            do { _ = try Extras.script(source, outer: outer, directories: ["/nonexistent"], stdin: { "" }); XCTFail(source); return "" }
            catch CLI.Failure.refused(let m) { return m } catch CLI.Failure.unreachable(let m) { return m } catch { return "\(error)" }
        }
        let undefined = failure("const row = {};\nvane.fill('#name', row.missing)")
        XCTAssertTrue(undefined.contains("undefined") && undefined.contains("(line 2)"), undefined)
        XCTAssertTrue(failure("\n\nvane.click('#a', '#b')").contains("(line 3)"), "a refused call has a line too")
        XCTAssertTrue(failure("await fetch('https://a.com')").contains("vane.eval"))
        XCTAssertTrue(failure("setTimeout(() => {}, 100)").contains("vane.sleep"))
    }

    func testAScriptTakesTheWordsACommandLineDoes() throws {
        let made = try Extras.script("return [typeof print, typeof vane.browse, ...['click', 'fill', 'open', 'wait'].map(c => typeof vane.browse[c])].join()",
                                     outer: CLI.parse([]), directories: [], stdin: { "" })
        XCTAssertEqual(made as? String, Array(repeating: "function", count: 6).joined(separator: ","))
    }

    func testAPageTooBigToCompareDoesNotReadAsUnchanged() {
        XCTAssertEqual(ControlChanges.text([]), "ok (no changes)")
        XCTAssertTrue(ControlChanges.text([], partial: true).contains("too big"))
    }

    func testNewPageCommandsExistInVane() throws {
        let click = try call("browse", "click", "canvas", "--at", "30,40")
        XCTAssertEqual([click.params["x"] as? Double, click.params["y"] as? Double], [30, 40])
        XCTAssertNil(try call("browse", "click", "--at", "30,40").params["selector"], "a point on the page itself")
        XCTAssertTrue(refusal(["browse", "click"]).contains("SELECTOR"))
        let drag = try call("browse", "drag", "#a", "--by", "0,50")
        XCTAssertEqual([drag.params["dx"] as? Double, drag.params["dy"] as? Double], [0, 50])
        XCTAssertEqual(try call("browse", "drag", "#a", "#b").params["to"] as? String, "#b")
        XCTAssertEqual(try call("close", "t3", "--unpin").params["unpin"] as? Bool, true)
        XCTAssertEqual(try call("folder", "rename", "Old", "New").params as? [String: String], ["name": "Old", "to": "New"])
        XCTAssertEqual(try call("space", "rename", "Old", "New").params as? [String: String], ["name": "Old", "to": "New"])
        for kind in ["space", "folder"] {
            let refused = refusal([kind, "delete", "Old"])
            XCTAssertTrue(refused.contains("rename") && refused.contains("person's to do"), refused)
        }
        for words in [["browse", "focus", "#a"], ["browse", "drag", "#a", "#b"], ["folder", "rename", "a", "b"],
                      ["space", "rename", "a", "b"]] {
            let method = try CLI.call(for: CLI.parse(words), stdin: { "" }).method
            MainActor.assumeIsolated { XCTAssertNotNil(ControlMethods.find(method), method) }
        }
    }

    func testAnAgentIsKnownByItsSession() {
        XCTAssertNil(CLI.agent(["PATH": "/bin", "TERM_SESSION_ID": "x"]), "a person's terminal follows the tab in front")
        XCTAssertEqual(CLI.agent(["CLAUDE_CODE_SESSION_ID": "a", "VANE_AGENT": "mine"]), "mine")
        XCTAssertNotNil(CLI.agent(["CODEX_THREAD_ID": "b"]))
    }
}
