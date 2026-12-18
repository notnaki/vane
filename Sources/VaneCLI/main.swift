import Foundation

// Everything printed goes through `sanitize`: Vane's replies carry page text, and even an
// error message or a path can hold a terminal escape.
func fail(_ message: String, _ code: Int32) -> Never {
    let clean = CLI.sanitize(message, max: Int.max)
    FileHandle.standardError.write(Data((clean.hasSuffix("\n") ? clean : clean + "\n").utf8))
    exit(code)
}

func say(_ text: String, max: Int = Int.max) { print(CLI.sanitize(text, max: max)) }

let environment = ProcessInfo.processInfo.environment
let home = NSHomeDirectory()
let arguments: CLI.Arguments
do { arguments = try CLI.parse(Array(CommandLine.arguments.dropFirst())) } catch CLI.Failure.refused(let m) { fail(m, 1) }
let json = arguments.has("--json")
let max = Swift.max(arguments.value("--max").flatMap(Int.init) ?? 12_000, 1)
let readStdin = { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }

switch arguments.positional.first {
case nil, "help":
    say(CLI.usage); exit(arguments.positional.isEmpty && !arguments.has("--help") && !arguments.has("-h") ? 1 : 0)
case "skills":
    switch arguments.positional.dropFirst().first {
    case "get": say(Skill.text); exit(0)
    case "install":
        do {
            let file = try CLI.installSkill(target: arguments.value("--target") ?? "claude-code",
                                            project: arguments.has("--project"), home: home,
                                            cwd: FileManager.default.currentDirectoryPath)
            say(file); exit(0)
        } catch CLI.Failure.refused(let m) { fail(m, 1) } catch { fail("\(error.localizedDescription)", 1) }
    default: fail("vane skills get | vane skills install --target claude-code|codex|general [--project]", 1)
    }
case "install-cli":
    do {
        let link = try CLI.installCLI(home: home)
        say(link)
        if !(environment["PATH"] ?? "").split(separator: ":").contains(Substring(home + "/.local/bin")) {
            say("add ~/.local/bin to your PATH to run `vane` by name")
        }
        exit(0)
    } catch CLI.Failure.refused(let m) { fail(m, 1) } catch { fail("\(error.localizedDescription)", 1) }
default: break
}

do {
    let call = try CLI.call(for: arguments, stdin: readStdin)
    let directories = CLI.socketDirectories(dataDir: arguments.value("--data-dir"), environment: environment, home: home)
    let reply = try CLI.send(call, directories: directories)
    if let error = reply["error"] as? [String: Any] {
        if json { say(String(decoding: try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)) }
        fail(CLI.sanitize("\(error["code"] ?? "error"): \(error["message"] ?? "")", max: max), 1)
    }
    if json {
        var out = reply
        // A picture goes to its file either way; the JSON says where.
        if case .image = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
        if case .pdf = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
        say(String(decoding: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
    } else {
        say(try CLI.render(reply["result"], as: call.output), max: max)
    }
} catch CLI.Failure.refused(let m) {
    fail(m, 1)
} catch CLI.Failure.unreachable(let m) {
    fail(m, 2)
} catch {
    fail(error.localizedDescription, 1)
}
