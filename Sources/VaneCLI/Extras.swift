import Foundation
import JavaScriptCore

/// `vane events`, `vane on`, `vane hooks` and `vane script`: the commands that run for a
/// while in the client rather than as one request. All of them reach Vane only through the
/// socket, one request at a time, so they can do nothing a single command couldn't.
enum Extras {
    static let events = ["tab.opened", "tab.closed", "tab.navigated", "tab.activated",
                         "space.changed", "download.finished", "page.load"]

    // MARK: Events

    /// Long-polls `events.wait` and hands `each` every event, for ever. Vane quitting is
    /// waited out (the numbering starts again with it); only the first connection must work,
    /// unless `waits`: a LaunchAgent starts before anyone has opened Vane.
    static func stream(_ names: [String], directories: [String], waits: Bool = false, each: ([String: Any]) throws -> Void) throws -> Never {
        if let unknown = names.first(where: { !events.contains($0) }) {
            throw CLI.Failure.refused("no event \(unknown); events: \(events.joined(separator: ", "))")
        }
        var after: Int?, launch: String?, run: Int?, connected = false, away = false
        while true {
            var params: [String: Any] = ["names": names, "timeout": 50]
            if let after, let launch { params["after"] = after; params["launch"] = launch; params["run"] = run ?? 0 }
            let reply: [String: Any]
            do { reply = try CLI.send(CLI.Call(method: "events.wait", params: params), directories: directories) } catch CLI.Failure.unreachable(let m) {
                guard connected || waits else { throw CLI.Failure.unreachable(m) }
                if !away { FileHandle.standardError.write(Data("vane: \(connected ? "Vane went away" : m); waiting for it\n".utf8)) }
                away = true
                // `after`, `launch` and `run` are kept: Vane says what was missed when it answers again.
                Thread.sleep(forTimeInterval: 2)
                continue
            }
            if connected || waits, (reply["error"] as? [String: Any])?["code"] as? String == "busy" {
                Thread.sleep(forTimeInterval: 2)   // every place is taken for now, which is no reason to stop listening
                continue
            }
            connected = true
            away = false
            if let error = reply["error"] as? [String: Any] {
                throw CLI.Failure.refused("\(error["code"] ?? "error"): \(error["message"] ?? "")")
            }
            let result = reply["result"] as? [String: Any] ?? [:]
            if result["missed"] as? Bool == true {
                FileHandle.standardError.write(Data("vane: some events were missed (Vane relaunched, or nothing listened for a while)\n".utf8))
            }
            launch = result["launch"] as? String
            run = result["run"] as? Int
            for event in result["events"] as? [[String: Any]] ?? [] { try each(event) }
            after = ((result["next"] as? Int) ?? 1) - 1
        }
    }

    static func line(_ event: [String: Any]) -> String {
        [event["event"], event["tab"] ?? event["window"], event["url"] ?? event["space"] ?? event["name"]]
            .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: "\t")
    }

    static func json(_ object: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Runs `command` with the event's JSON on stdin and its name in `VANE_EVENT`, and waits for it.
    static func run(_ command: [String], for event: [String: Any]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.environment = ProcessInfo.processInfo.environment.merging(["VANE_EVENT": event["event"] as? String ?? ""]) { _, new in new }
        let input = Pipe()
        process.standardInput = input

        do { try process.run() } catch {
            FileHandle.standardError.write(Data("vane: can't run \(command.first ?? ""): \(error.localizedDescription)\n".utf8))
            return
        }
        // A program that exits without reading its stdin must not take this process with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data((json(event) + "\n").utf8))
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    // MARK: Hooks

    /// `~/.config/vane/hooks.json`: name → events and command. The client runs them
    /// (`vane hooks run`): sandboxed Vane can't start your programs, and shouldn't.
    struct Hook: Codable { var events: [String]; var command: [String] }

    static func hooksFile(home: String) -> URL { URL(fileURLWithPath: home + "/.config/vane/hooks.json") }

    /// A file that exists but doesn't read is an error, so the next install can't write over every hook in it.
    static func hooks(home: String) throws -> [String: Hook] {
        let file = hooksFile(home: home)
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        do { return try JSONDecoder().decode([String: Hook].self, from: Data(contentsOf: file)) } catch {
            throw CLI.Failure.refused("\(file.path) isn't valid hooks JSON (\(error.localizedDescription)); fix it or move it away")
        }
    }

    static func save(_ hooks: [String: Hook], home: String) throws {
        let file = hooksFile(home: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(hooks).write(to: file, options: .atomic)
    }

    // MARK: Script

    /// `vane script FILE.js`: the agent's JavaScript, run here in JavaScriptCore with a
    /// `vane` object whose calls are ordinary `vane` commands (`vane.click('@e3')` is
    /// `vane browse click @e3`). Calls block until Vane answers, so `await` is optional.
    /// Returns what the script returns.
    static func script(_ source: String, outer: CLI.Arguments, directories: [String],
                       stdin: @escaping () throws -> String) throws -> Any? {
        guard let context = JSContext() else { throw CLI.Failure.refused("JavaScriptCore didn't start") }
        func throwInJS(_ message: String) {
            JSContext.current()?.exception = JSValue(newErrorFromMessage: message, in: JSContext.current())
        }
        // What a call couldn't reach Vane with: the script ends with exit code 2, as a command would.
        var away: String?
        let run: @convention(block) (JSValue, JSValue) -> Any? = { words, flags in
            let args = (words.toArray() ?? []).map { "\($0)" }, options = (flags.toArray() ?? []).map { "\($0)" }
            do {
                var step = try CLI.parse(args + options, text: Set(args.indices))
                for key in ["--data-dir", "--tab", "--max"] where step.values[key] == nil { step.values[key] = outer.values[key] }
                guard let first = step.positional.first, !["batch", "script", "events", "on", "hooks"].contains(first) else {
                    throw CLI.Failure.refused("vane.run can't run \(step.positional.first ?? "nothing")")
                }
                let call = try CLI.call(for: step, stdin: stdin)
                // A call's own --data-dir picks its Vane, as in batch: never the outer one by mistake.
                let reply = try CLI.send(call, directories: CLI.socketDirectories(
                    dataDir: step.value("--data-dir"), environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory()))
                if let error = reply["error"] as? [String: Any] {
                    throw CLI.Failure.refused("\(error["code"] ?? "error"): \(error["message"] ?? "")")
                }
                switch call.output {
                case .image, .pdf, .movie: return try CLI.render(reply["result"], as: call.output)
                default: return reply["result"]
                }
            } catch CLI.Failure.refused(let m) { throwInJS(m) } catch CLI.Failure.unreachable(let m) { away = m; throwInJS(m) } catch {
                throwInJS(error.localizedDescription)
            }
            return nil
        }
        let call: @convention(block) (String, JSValue) -> Any? = { method, params in
            do {
                let reply = try CLI.send(CLI.Call(method: method, params: params.toDictionary() as? [String: Any] ?? [:]), directories: directories)
                if let error = reply["error"] as? [String: Any] {
                    throwInJS("\(error["code"] ?? "error"): \(error["message"] ?? "")")
                    return nil
                }
                return reply["result"]
            } catch CLI.Failure.refused(let m) { throwInJS(m) } catch CLI.Failure.unreachable(let m) { away = m; throwInJS(m) } catch {
                throwInJS(error.localizedDescription)
            }
            return nil
        }
        let sleep: @convention(block) (Double) -> Void = { Thread.sleep(forTimeInterval: Swift.max(0, $0) / 1000) }
        let print: @convention(block) (String) -> Void = { say($0) }
        var outcome: Result<Any?, CLI.Failure>?
        let done: @convention(block) (JSValue) -> Void = { value in
            outcome = .success(value.isUndefined ? nil : value.isString ? value.toString() : value.toObject())
        }
        let fail: @convention(block) (String) -> Void = { message in
            outcome = .failure(away.map { message.contains($0) } == true ? .unreachable(message) : .refused(message))
        }
        for (name, block) in [("__run", run), ("__call", call), ("__sleep", sleep), ("__print", print),
                              ("__done", done), ("__fail", fail)] as [(String, Any)] {
            context.setObject(block, forKeyedSubscript: name as NSString)
        }
        context.evaluateScript(prelude)
        // The file's line for an error the script threw itself, not for one from a vane call.
        context.evaluateScript("(async () => {\n" + source + "\n})().then(__done, e => __fail(String(e) + (e && e.line && e.sourceURL === 'script' ? ' (line ' + (e.line - 1) + ')' : '')))",
                               withSourceURL: URL(string: "script"))
        if let exception = context.exception, outcome == nil { throw CLI.Failure.refused(exception.toString()) }
        guard let outcome else { throw CLI.Failure.refused("the script ended waiting for something that never came (vane calls need no await)") }
        return try outcome.get()
    }

    static let browseCommands = ["back", "forward", "reload", "url", "title", "wait", "snapshot", "text", "read", "get", "find",
                                 "screenshot", "pdf", "click", "hover", "fill", "type", "press", "select", "check", "uncheck",
                                 "scroll", "upload", "dialog", "eval", "cookies", "storage", "network", "record"]
    static let appCommands = ["open", "tabs", "windows", "spaces", "close", "activate", "move", "folder", "space",
                              "settings", "commands", "run", "state"]

    private static let prelude = """
        const vane = {
          // vane.run('browse', 'click', '@e3', {tab: 'github.com'}): any command; a last object gives options.
          run(...words) {
            const last = words[words.length - 1];
            const options = last && typeof last === 'object' && !Array.isArray(last) ? words.pop() : {};
            const flags = [];
            for (const [k, v] of Object.entries(options)) {
              if (v === false || v == null) continue;
              flags.push((k.length === 1 ? '-' : '--') + k.replace(/[A-Z]/g, c => '-' + c.toLowerCase()));
              if (v !== true) flags.push(String(v));
            }
            return __run(words.flat().map(String), flags);
          },
          call: (method, params) => __call(method, params || {}),
          sleep: ms => __sleep(ms),
          goto: (url, options) => vane.run('browse', 'open', url, options || {}),
        };
        for (const c of \(json(browseCommands))) vane[c] = (...a) => vane.run('browse', c, ...a);
        for (const c of \(json(appCommands))) vane[c === 'run' ? 'command' : c] = (...a) => vane.run(c, ...a);
        const console = { log: (...a) => __print(a.map(x => typeof x === 'string' ? x : JSON.stringify(x, null, 2)).join(' ')) };
        console.error = console.log;
        """
}
