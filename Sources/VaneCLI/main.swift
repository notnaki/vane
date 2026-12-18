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

/// One command: its output, or a thrown `CLI.Failure`. `batch` runs several over this.
@MainActor func execute(_ arguments: CLI.Arguments) throws -> String {
    let call = try CLI.call(for: arguments, stdin: readStdin)
    let directories = CLI.socketDirectories(dataDir: arguments.value("--data-dir"), environment: environment, home: home)
    let reply = try CLI.send(call, directories: directories)
    if let error = reply["error"] as? [String: Any] {
        if json { say(String(decoding: try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)) }
        throw CLI.Failure.refused("\(error["code"] ?? "error"): \(error["message"] ?? "")")
    }
    guard json else { return try CLI.render(reply["result"], as: call.output) }
    var out = reply
    // A picture goes to its file either way; the JSON says where.
    if case .image = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
    if case .pdf = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
    return String(decoding: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

do {
    if arguments.positional.first == "batch" {
        // `vane batch 'browse fill @e1 hi' 'browse press Enter'`, or one command per stdin line.
        // Each runs in order and the first failure stops the rest, with that command's exit code.
        let given = Array(arguments.positional.dropFirst())
        let lines = given.isEmpty ? readStdin().split(separator: "\n").map(String.init) : given
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty && !line.hasPrefix("#") {
            let step = try CLI.batchStep(line, inheriting: arguments)
            guard step.positional.first != "batch" else { throw CLI.Failure.refused("batch can't run batch") }
            if !json { say("$ vane " + line) }
            say(try execute(step), max: max)
        }
    } else {
        say(try execute(arguments), max: max)
    }
} catch CLI.Failure.refused(let m) {
    fail(m, 1)
} catch CLI.Failure.unreachable(let m) {
    fail(m, 2)
} catch {
    fail(error.localizedDescription, 1)
}
