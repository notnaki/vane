import Foundation

// Everything printed goes through `sanitize`: Vane's replies carry page text, and even an
// error message or a path can hold a terminal escape.
/// With `--json` the error is JSON on stdout and nothing else, so a tool that reads both
/// outputs gets it once.
func fail(_ message: String, _ code: Int32, max: Int = Int.max, name: String = "bad_request") -> Never {
    if CommandLine.arguments.prefix(while: { $0 != "--" }).contains("--json") {
        if !errorShown { say(Extras.json(["error": ["code": name, "message": message]])) }
        exit(code)
    }
    let clean = CLI.sanitize(message, max: max)
    FileHandle.standardError.write(Data((clean.hasSuffix("\n") ? clean : clean + "\n").utf8))
    exit(code)
}

/// Set once an error's own JSON is out.
nonisolated(unsafe) var errorShown = false

func say(_ text: String, max: Int = Int.max, from: Int = 0, resumable: Bool = false) {
    print(CLI.sanitize(text, max: max, from: from, resumable: resumable))
}

// `vane events | handler` sees each event as it comes, not when a block fills up.
setvbuf(stdout, nil, _IOLBF, 0)
let environment = ProcessInfo.processInfo.environment
let home = NSHomeDirectory()
let arguments: CLI.Arguments
do { arguments = try CLI.parse(Array(CommandLine.arguments.dropFirst())) } catch CLI.Failure.refused(let m) { fail(m, 1) }
// Before any command runs: `--help` after one is a question about it.
if arguments.has("--help") || arguments.has("-h") { say(CLI.help(for: arguments.positional)); exit(0) }
if arguments.has("--version") { say("vane \(CLI.version())"); exit(0) }
// The commands below that never become a request are checked here; `CLI.call` checks the rest.
if let first = arguments.positional.first, ["batch", "script", "events", "on", "hooks", "skills", "install-cli", "install"].contains(first) {
    do { try CLI.checkFits(arguments) } catch CLI.Failure.refused(let m) { fail(m, 1) }
}
func limit(_ a: CLI.Arguments) -> Int { Swift.max(a.value("--max").flatMap(Int.init) ?? 12_000, 1) }
let max = limit(arguments)
/// Stdin can be read once: by `batch` for its lines, or by one `-` argument.
var stdinTaken: String?
@MainActor func readStdin() throws -> String {
    if let stdinTaken { throw CLI.Failure.refused(stdinTaken) }
    stdinTaken = "stdin was already read by an earlier command; pass the text inline"
    return String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

switch arguments.positional.first {
case nil, "help":
    say(CLI.help(for: Array(arguments.positional.dropFirst()))); exit(arguments.positional.isEmpty ? 1 : 0)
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
case "install" where arguments.has("--check"): say(CLI.installed(home: home).line); exit(0)
case "install", "install-cli":
    do {
        say(try (arguments.positional.first == "install" ? CLI.install(home: home, only: arguments.value("--only").map { try CLI.agents(named: $0) }) : [CLI.installCLI(home: home)]).joined(separator: "\n"))
        if !(environment["PATH"] ?? "").split(separator: ":").contains(Substring(home + "/.local/bin")) {
            say("add ~/.local/bin to your PATH to run `vane` by name")
        }
        exit(0)
    } catch CLI.Failure.refused(let m) { fail(m, 1) } catch { fail("\(error.localizedDescription)", 1) }
default: break
}

/// One command: its output, or a thrown `CLI.Failure`. `batch` runs several over this, and
/// names the failing `step`. JSON is printed whole; only plain text is cut at `--max`. A
/// command that couldn't find its element prints the page's snapshot with the error.
/// The code of the last error Vane answered with, for `batch`'s `?` steps.
var lastErrorCode: String?

@MainActor func execute(_ arguments: CLI.Arguments, step: Int? = nil) throws -> (text: String, json: Bool, plain: String) {
    lastErrorCode = nil
    let json = arguments.has("--json")
    let call = try CLI.call(for: arguments, stdin: readStdin)
    let directories = CLI.socketDirectories(dataDir: arguments.value("--data-dir"), environment: environment, home: home)
    var reply = try CLI.send(call, directories: directories)
    if !json, let note = reply["note"] as? String { FileHandle.standardError.write(Data(CLI.sanitize("(\(note))\n", max: 400).utf8)) }
    if var error = reply["error"] as? [String: Any] {
        lastErrorCode = error["code"] as? String
        if json {
            if let step { error["step"] = step; reply["error"] = error }
            say(String(decoding: try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            errorShown = true
        }
        throw CLI.Failure.refused((step.map { "batch step \($0) failed: " } ?? "") + "\(error["code"] ?? "error"): \(error["message"] ?? "")"
            + ((error["snapshot"] as? String).map { "\nthe page now:\n" + $0 } ?? ""))
    }
    let plain = try CLI.render(reply["result"], as: call.output)
    // The tab a `--tab SITE` picked, beside the output rather than in it, so `=> name` keeps only the result.
    if !json, let tab = reply["tab"] as? String {
        FileHandle.standardError.write(Data(CLI.sanitize("(\(arguments.value("--tab").map { "--tab \($0)" } ?? "that") is \(tab))\n", max: 200).utf8))
    }
    guard json else { return (plain, false, plain) }
    var out = reply
    // A picture goes to its file either way; the JSON says where.
    if case .image = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
    if case .pdf = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
    if case .movie = call.output { out["result"] = ["path": try CLI.render(reply["result"], as: call.output)] }
    return (String(decoding: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self), true, plain)
}

func show(_ output: (text: String, json: Bool, plain: String), of a: CLI.Arguments) {
    if output.json { say(output.text) } else { say(output.text, max: limit(a), from: a.value("--from").flatMap(Int.init) ?? 0, resumable: CLI.resumes(a)) }
}

do {
    let directories = CLI.socketDirectories(dataDir: arguments.value("--data-dir"), environment: environment, home: home)
    let rest = Array(arguments.positional.dropFirst())
    switch arguments.positional.first {
    case "events":
        // One event per line: `event  tab  url`, or its JSON with --json.
        try Extras.stream(rest, directories: directories, until: arguments) { say(arguments.has("--json") ? Extras.json($0) : Extras.line($0)) }
    case "on":
        // `vane on tab.opened,page.load -- ./notify.sh`: the program gets each event's JSON on stdin.
        guard rest.count >= 2 else { throw CLI.Failure.refused("usage: vane on EVENT[,EVENT…] -- PROGRAM [ARG…]") }
        try Extras.stream(rest[0].split(separator: ",").map(String.init), directories: directories, until: arguments) { Extras.run(Array(rest.dropFirst()), for: $0) }
    case "hooks":
        var hooks = try Extras.hooks(home: home)
        switch rest.first {
        case "list", nil:
            say(hooks.sorted { $0.key < $1.key }.map { "\($0.key)\t\($0.value.events.joined(separator: ","))\t\($0.value.command.joined(separator: " "))" }
                .joined(separator: "\n"))
        case "install":
            guard rest.count >= 4 else { throw CLI.Failure.refused("usage: vane hooks install NAME EVENT[,EVENT…] -- PROGRAM [ARG…]") }
            let events = rest[2].split(separator: ",").map(String.init)
            if let unknown = events.first(where: { !Extras.events.contains($0) }) {
                throw CLI.Failure.refused("no event \(unknown); events: \(Extras.events.joined(separator: ", "))")
            }
            hooks[rest[1]] = Extras.Hook(events: events, command: Array(rest.dropFirst(3)))
            try Extras.save(hooks, home: home)
            say("installed \(rest[1]); `vane hooks run` runs every hook while Vane is open")
        case "uninstall":
            guard rest.count == 2, hooks.removeValue(forKey: rest[1]) != nil else { throw CLI.Failure.refused("no hook \(rest.dropFirst().first ?? ""); `vane hooks list`") }
            try Extras.save(hooks, home: home)
        case "run":
            guard !hooks.isEmpty else { throw CLI.Failure.refused("no hooks; `vane hooks install NAME EVENT -- PROGRAM` adds one") }
            try Extras.stream(Array(Set(hooks.values.flatMap(\.events))), directories: directories, waits: true) { event in
                for hook in hooks.values where hook.events.contains(event["event"] as? String ?? "") { Extras.run(hook.command, for: event) }
            }
        default: throw CLI.Failure.refused("usage: vane hooks list | install NAME EVENT[,EVENT…] -- PROGRAM [ARG…] | uninstall NAME | run")
        }
    case "script":
        guard let file = rest.first else { throw CLI.Failure.refused("usage: vane script FILE.js|-") }
        let source = file == "-" ? try readStdin() : try String(contentsOfFile: file, encoding: .utf8)
        if file == "-" { stdinTaken = "the script was read from stdin, so `-` can't read it too" }
        if let value = try Extras.script(source, outer: arguments, directories: directories, stdin: readStdin) {
            say(try CLI.render(value, as: .plain), max: max)
        }
    case "batch":
        // `vane batch 'browse fill @e1 hi' 'browse press Enter'`, or one command per stdin line.
        // Each runs in order and the first failure stops the rest, with that command's exit code.
        let given = Array(arguments.positional.dropFirst())
        var lines = given
        if given.isEmpty {
            lines = try readStdin().split(whereSeparator: \.isNewline).map(String.init)
            stdinTaken = "batch read its commands from stdin, so `-` can't read it too; pass the text inline"
        }
        // `… => name` keeps a step's printed result for `$name` in later steps.
        var variables: [String: String] = [:], number = 0
        for line in lines {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            // `?click text=Accept`: a step that may not apply (a cookie banner that isn't
            // there); its failure is printed and the batch goes on.
            let optional = trimmed.hasPrefix("?")
            if optional { trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) }
            number += 1
            let parsed: (step: CLI.Arguments, store: String?)
            do { parsed = try CLI.batchLine(trimmed, inheriting: arguments, variables: variables) } catch CLI.Failure.refused(let m) {
                throw CLI.Failure.refused("batch step \(number) failed: " + m)
            }
            let (step, store) = parsed
            guard step.positional.first != "batch" else { throw CLI.Failure.refused("batch can't run batch") }
            if !step.has("--json") { say("$ vane " + trimmed) }
            let output: (text: String, json: Bool, plain: String)
            // Only "the page isn't like that" is skipped: a typo, Stop or a question for the user still ends the batch.
            do { output = try execute(step, step: number) } catch CLI.Failure.refused(let m)
                where optional && ["no_element", "stale_ref", "timeout"].contains(lastErrorCode ?? "") {
                // First line only: the page's snapshot rides along on a not-found error. JSON already printed the error.
                errorShown = false   // a later step's error is still to be printed
                if !step.has("--json") { say("skipped: " + (m.split(separator: "\n").first.map(String.init) ?? m), max: limit(step)) }
                continue
            }
            show(output, of: step)
            if let store { variables[store] = output.plain.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    default:
        show(try execute(arguments), of: arguments)
    }
} catch CLI.Failure.refused(let m) {
    fail(m, 1, max: max)
} catch CLI.Failure.unreachable(let m) {
    fail(m, 2, max: max, name: "unreachable")
} catch CLI.Failure.stopped(let m) {
    fail(m, 2, max: max, name: "stopped")
} catch {
    fail(error.localizedDescription, 1, max: max)
}
