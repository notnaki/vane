import Foundation

/// `vane`: drives a running Vane over `<data dir>/VaneControl.sock`. Foundation only, and
/// deliberately no `vane` module import, so it starts instantly; the few facts it shares
/// with the app (where the data directory is, the socket's name) are repeated here.
/// See docs/CLI.md and the SKILL.md text in Skill.swift.
enum CLI {
    static let socketName = "VaneControl.sock"
    /// Left beside the socket by Stop (`ControlServer.stoppedName`).
    static let stoppedName = "VaneControl.stopped"
    /// The longest request line Vane reads (`ControlRequest.maxLine`).
    static let maxLine = 1 << 20
    static let bundleID = "io.github.notnaki.vane"

    enum Failure: Error {
        /// Exit 1: bad arguments, or Vane refused the request.
        case refused(String)
        /// Exit 2: no Vane to talk to.
        case unreachable(String)
        /// Exit 2: the person pressed Stop. Nothing waits for Vane or carries on after it.
        case stopped(String)
    }

    /// The agent asking, which keeps to a tab of its own (`ControlTabs`): `VANE_AGENT`, else the
    /// session its shell commands run in. Nil for a person's terminal, which means the tab in front.
    static func agent(_ environment: [String: String]) -> String? {
        ["VANE_AGENT", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "T3CODE_THREAD_ID"]
            .lazy.compactMap { environment[$0] }.first { !$0.isEmpty }
    }

    // MARK: Where Vane is

    /// Where to look for the socket, in order: `--data-dir`, then `$VANE_DATA_DIR`, then the
    /// sandboxed app's data directory and an unsandboxed build's. Mirrors `Store.directory`.
    static func socketDirectories(dataDir: String?, environment: [String: String], home: String) -> [String] {
        if let dataDir, !dataDir.isEmpty { return [dataDir] }
        if let env = environment["VANE_DATA_DIR"], !env.isEmpty { return [env] }
        return [home + "/Library/Containers/\(bundleID)/Data/Library/Application Support/Vane",
                home + "/Library/Application Support/Vane"]
    }

    // MARK: Arguments

    struct Arguments {
        var positional: [String] = []
        var flags: Set<String> = []
        var values: [String: String] = [:]
        var pairs: [String] = []

        func value(_ name: String) -> String? { values[name] }
        func has(_ name: String) -> Bool { flags.contains(name) }
    }

    static let valueFlags: Set<String> = ["--space", "--data-dir", "--max", "--tab", "--selector", "--depth", "--url",
                                          "--text", "--fn", "--timeout", "--el", "-o", "--by", "--name", "--params",
                                          "--target", "--only", "-p", "--folder", "--filter", "--fps",
                                          "--feed", "--prs", "--issues", "--from", "--count", "--at"]
    static let switchFlags: Set<String> = ["--json", "--background", "--pin", "--unpin", "-i", "--interactive", "--full",
                                           "--double", "--right", "--page-world", "--project", "--help", "-h",
                                           "--no-snapshot", "--urls", "--all", "--new", "--cancel", "--check",
                                           "--idle", "--gone", "--version",
                                           "--load"]  // `wait --load`: agent-browser's spelling of the default

    /// One line of `vane batch`: split like a shell would (quotes and backslashes), then
    /// given the outer `--data-dir`, `--tab`, `--max` and `--json` unless the line sets its own.
    /// `$name` and `${name}` take an earlier step's value (`… => name`), outside single
    /// quotes as in a shell; a value is never split, so one with spaces stays one argument.
    static func batchStep(_ line: String, inheriting outer: Arguments, variables: [String: String] = [:]) throws -> Arguments {
        try batchLine(line, inheriting: outer, variables: variables).step
    }

    /// The step, and the variable `=> name` at the end of the line stores its result in.
    static func batchLine(_ line: String, inheriting outer: Arguments,
                          variables: [String: String]) throws -> (step: Arguments, store: String?) {
        var words: [String] = [], word = "", quote: Character?, escaped = false, started = false
        // Words with a variable's value in them: always text, never an option, whatever the value is.
        var substituted: Set<Int> = [], fromVariable = false
        var quoted: Set<Int> = [], hadQuote = false
        func end() {
            if fromVariable { substituted.insert(words.count) }
            if hadQuote { quoted.insert(words.count) }
            words.append(word)
            (word, started, fromVariable, hadQuote) = ("", false, false, false)
        }
        var line = line, store: String?
        if let match = line.firstMatch(of: /\s=>\s*([A-Za-z_][A-Za-z0-9_]*)\s*$/) {
            store = String(match.1)
            line = String(line[..<match.range.lowerBound])
        }
        var rest = Substring(line)
        while let c = rest.popFirst() {
            if escaped {
                // Inside double quotes a backslash escapes only " \ $ and `, as in a shell.
                if quote == "\"", !"\"\\$`".contains(c) { word.append("\\") }
                word.append(c); escaped = false; continue
            }
            if c == "\\", quote != "'" { escaped = true; started = true; continue }
            if c == "$", quote != "'", let name = variableName(&rest) {
                guard let value = variables[name] else {
                    throw Failure.refused("batch: no variable $\(name); set one with `… => \(name)` on an earlier step")
                }
                word += value; started = true; fromVariable = true
                continue
            }
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c; started = true; hadQuote = true
            } else if c == " " || c == "\t" {
                if started { end() }
            } else {
                word.append(c); started = true
            }
        }
        guard quote == nil, !escaped else { throw Failure.refused("batch: unclosed quote in: \(line)") }
        if started { end() }
        if let odd = words.indices.first(where: { ["&&", "||", "|", ";", "&", ">", ">>", "<", "#"].contains(words[$0]) && !quoted.contains($0) && !substituted.contains($0) }) {
            throw Failure.refused("batch: a line isn't a shell line, so it takes no \(words[odd]); give each command its own line or argument, and quote text that holds it")
        }
        if words.first == "vane", !substituted.contains(0) {
            words.removeFirst()
            substituted = Set(substituted.map { $0 - 1 })
        }
        var step = try parse(words, text: substituted)
        for key in ["--data-dir", "--tab", "--max"] where step.values[key] == nil { step.values[key] = outer.values[key] }
        if outer.has("--json") { step.flags.insert("--json") }
        if ["browse", "open"].contains(step.positional.first) { step.flags.formUnion(outer.flags.intersection(browseCommon)) }
        return (step, store)
    }

    /// `name` or `{name}` after a `$`, taken from `rest`; nil (and nothing taken) when the
    /// `$` starts no name, so `$` alone or `$(` stays as it is.
    private static func variableName(_ rest: inout Substring) -> String? {
        let braced = rest.first == "{"
        let body = braced ? rest.dropFirst() : rest
        guard let first = body.first, first == "_" || (first.isASCII && first.isLetter) else { return nil }
        let name = body.prefix { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        if braced {
            guard body.dropFirst(name.count).first == "}" else { return nil }
            rest = body.dropFirst(name.count + 1)
        } else {
            rest = body.dropFirst(name.count)
        }
        return String(name)
    }

    /// `text`: indexes of words that are positional whatever they look like (batch variables).
    static func parse(_ args: [String], text: Set<Int> = []) throws -> Arguments {
        var parsed = Arguments()
        var i = 0
        while i < args.count {
            let arg = args[i]
            if text.contains(i) { parsed.positional.append(arg); i += 1; continue }
            if arg == "--" { parsed.positional += args[(i + 1)...]; break }
            if arg.count > 1, arg.hasPrefix("-"), Double(arg) == nil {
                // `--tab t1`, or `--tab=t1`.
                let equals = arg.hasPrefix("--") ? arg.firstIndex(of: "=") : nil, name = equals.map { String(arg[..<$0]) } ?? arg
                if valueFlags.contains(name) {
                    guard equals != nil || i + 1 < args.count else { throw Failure.refused("\(name) needs a value") }
                    let value = equals.map { String(arg[arg.index(after: $0)...]) } ?? args[i + 1]
                    if name == "-p" { parsed.pairs.append(value) } else { parsed.values[name] = value }
                    i += equals == nil ? 2 : 1
                    continue
                }
                guard switchFlags.contains(arg) else {
                    throw Failure.refused("unknown option \(arg)" + (near(name, valueFlags.union(switchFlags)).map { "; did you mean \($0)? Text" } ?? "; text")
                        + " that starts with - goes after --, e.g. vane browse fill '#q' -- \(arg)")
                }
                parsed.flags.insert(arg)
            } else {
                parsed.positional.append(arg)
            }
            i += 1
        }
        for flag in ["--max", "--from", "--count", "--depth", "--timeout", "--fps"] {
            if let value = parsed.values[flag], ["--timeout", "--fps"].contains(flag) ? Double(value) == nil : Int(value).map({ $0 < 0 }) ?? true { throw Failure.refused("\(flag) takes a number, not \(value)") }
        }
        return parsed
    }

    // MARK: Commands

    /// What a command asks the socket for, and how its answer is printed.
    struct Call {
        var method: String
        var params: [String: Any] = [:]
        var output: Output = .plain
        /// Files sent open with the request (`upload`), in `params["files"][i].fd` order.
        var files: [String] = []
        /// Files created (or emptied) here and sent open for Vane to write (`record stop`), after `files`.
        var outputs: [String] = []
    }

    /// `changes`: an action's reply, whose `text` is what changed (or the old plain answer).
    /// `value`: something read from the page, where nothing there is `null`, not `ok`.
    enum Output { case plain, value, changes, tabs, windows, spaces, commands, settings, cookies, network, methods(String?), image(String), pdf(String), movie(String) }

    /// The most words after its own name each command takes, and the options it has beyond
    /// `common`. Anything more is refused: `close t3 t4` that closed t3 alone looked done.
    private static let takes: [String: (words: Int, options: Set<String>)] = [
        "tabs": (0, ["--space"]), "windows": (0, []), "spaces": (0, []),
        "open": (1, ["--space", "--background", "--new", "--no-snapshot", "--urls", "--all"]),
        "close": (1, ["--unpin"]), "activate": (1, []), "move": (1, ["--space", "--folder", "--pin", "--unpin"]),
        "folder": (.max, ["--feed", "--prs", "--issues"]), "space": (.max, []),
        "settings": (3, []), "commands": (0, []), "run": (.max, []), "state": (1, []),
        "methods": (1, []), "call": (1, ["--params", "-p"]),
        "browse open": (1, []), "browse back": (0, []), "browse forward": (0, []), "browse reload": (0, []),
        "browse url": (0, []), "browse title": (0, []), "browse read": (0, []), "browse text": (1, []),
        "browse wait": (0, ["--load", "--idle", "--url", "--text", "--selector", "--gone", "--fn", "--page-world", "--timeout"]),
        "browse snapshot": (0, ["-i", "--interactive", "--selector", "--depth"]),
        "browse get": (3, []), "browse find": (2, ["--name"]),
        "browse screenshot": (0, ["--full", "--el", "-o"]), "browse pdf": (0, ["-o"]),
        "browse click": (1, ["--double", "--right", "--at"]), "browse hover": (1, []), "browse focus": (1, []),
        "browse drag": (2, ["--by"]),
        "browse fill": (.max, []), "browse type": (.max, []), "browse press": (1, []), "browse select": (.max, []),
        "browse check": (1, []), "browse uncheck": (1, []), "browse scroll": (2, ["--by"]),
        "browse upload": (.max, ["--el", "--cancel"]), "browse dialog": (.max, []), "browse eval": (1, ["--page-world"]),
        "browse cookies": (3, []), "browse storage": (4, []), "browse network": (1, ["--filter"]),
        "browse record": (1, ["--fps", "-o"]),
        // Run by the client itself (main.swift).
        "batch": (.max, browseCommon), "script": (1, []), "events": (.max, ["--count", "--timeout"]),
        "on": (.max, ["--count", "--timeout"]), "hooks": (.max, []), "skills": (1, ["--target", "--project"]), "install-cli": (0, []), "install": (0, ["--check", "--only"]),
    ]
    /// Commands that only read, whose long answers `--from` reads on in: one that acts would act again.
    private static let resumable: Set<String> = ["tabs", "browse read", "browse text", "browse snapshot", "browse get", "browse find",
                                                 "browse cookies", "browse storage", "browse network"]
    static func resumes(_ a: Arguments) -> Bool { resumable.contains(name(a)) }
    private static func name(_ a: Arguments) -> String { a.positional.prefix(a.positional.first == "browse" ? 2 : 1).joined(separator: " ") }

    /// What a word too many was likely meant as.
    private static let instead: [String: String] = [
        "close": "it takes one tab at a time", "activate": "it takes one tab or Space",
        "install": "name the agents with --only claude-code,general",
        "browse screenshot": "name the file with -o FILE and an element with --el SEL", "browse pdf": "name the file with -o FILE",
        "browse wait": "say what for: --text T, --selector S, --url GLOB, --idle, or --timeout SECONDS at most; to pause, use sleep",
        "browse read": "`vane browse text SEL` reads one element", "browse snapshot": "one element's is --selector SEL",
    ]
    /// Every command has these; `--tab` also reaches a batch's app commands from outside.
    private static let common: Set<String> = ["--json", "--data-dir", "--max", "--tab"]
    private static let browseCommon: Set<String> = ["--no-snapshot", "--urls", "--all"]

    static func checkFits(_ a: Arguments) throws {
        let page = a.positional.first == "browse", name = name(a)
        // An unknown command gets its own error below.
        guard let (most, options) = takes[name] else { return }
        let words = a.positional.dropFirst(page ? 2 : 1)
        // `wait --load networkidle` is agent-browser's `--idle`.
        if words.count > most, !(name == "browse wait" && a.has("--load") && words.count == 1) {
            throw Failure.refused("vane \(name) doesn't take “\(words.dropFirst(most).first ?? "")”; "
                + (instead[name] ?? "put text with spaces in quotes") + " (`vane help \(name)` says more)")
        }
        let given = a.flags.union(a.values.keys).union(a.pairs.isEmpty ? [] : ["-p"])
        if let odd = given.subtracting(options).subtracting(common).subtracting(page ? browseCommon : [])
            .subtracting(resumable.contains(name) ? ["--from"] : []).min() {
            throw Failure.refused("vane \(name) has no \(odd) option (`vane help \(name)` lists its own)")
        }
        if name == "install", a.has("--check"), a.value("--only") != nil { throw Failure.refused("--check only looks; leave out --only") }
    }

    /// The option or command `word` was likely meant as, at most two letters off.
    static func near(_ word: String, _ known: some Sequence<String>) -> String? {
        func distance(_ a: [Character], _ b: [Character]) -> Int {
            var row = Array(0...b.count)
            for i in a.indices {
                var last = row[0]
                row[0] = i + 1
                for j in b.indices { (last, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, last + (a[i] == b[j] ? 0 : 1))) }
            }
            return row[b.count]
        }
        // `uninstall` is two letters from its opposite.
        return known.filter { word != "un" + $0 }.map { ($0, distance(Array(word), Array($0))) }.filter { $0.1 <= min(2, word.count / 3) }
            .min { ($0.1, $0.0) < ($1.1, $1.0) }?.0
    }

    /// Other tools' names for what `vane` does.
    private static let synonyms = ["goto": "browse open", "navigate": "browse open", "visit": "browse open", "refresh": "browse reload",
                                   "tap": "browse click", "keypress": "browse press", "key": "browse press", "evaluate": "browse eval",
                                   "exec": "browse eval", "js": "browse eval", "html": "browse get html", "list": "tabs", "new": "open"]

    /// An unknown command's error: the one that was likely meant, not the whole help.
    private static func unknown(_ word: String, page: Bool) -> Failure {
        let names = Array(takes.keys), pages = names.filter { $0.hasPrefix("browse ") }.map { String($0.dropFirst(7)) }
        let apps = names.filter { !$0.hasPrefix("browse ") } + ["browse", "help"]
        func browsing(_ name: String) -> String { "browse " + name }
        let meant = page && apps.contains(word) ? word : !page && pages.contains(word) ? browsing(word) : synonyms[word]
            ?? (page ? near(word, pages).map(browsing) : near(word, apps)) ?? (page ? near(word, apps) : near(word, pages).map(browsing))
        return .refused("unknown \(page ? "browse " : "")command \(word)" + (meant.map { "; did you mean `vane \($0)`?" } ?? "") + " (`vane help` lists them)")
    }

    /// `vane help browse click`: the lines of the help that are about it, or all of it.
    static func help(for words: [String]) -> String {
        guard let word = words.last(where: { $0 != "browse" }), let named = try? Regex("(^|\\s|\\|)\(NSRegularExpression.escapedPattern(for: word))(\\s|$|\\[|\\|)") else { return usage }
        let lines = usage.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [Substring] = [], taking = false
        for line in lines {
            let indent = line.prefix { $0 == " " }.count
            if indent < 20 { taking = (1...4).contains(indent) && line.contains(named) && !line.hasPrefix("  actions") }   // deeper lines go on from the one above
            if taking { kept.append(line) }
        }
        return kept.isEmpty ? usage : kept.joined(separator: "\n")
    }

    /// Where a picture, PDF or recording goes: `-o FILE`, refused when it is named for another
    /// kind of file or its folder isn't there, else a new file in the temporary folder.
    private static func output(_ a: Arguments, _ kind: String) throws -> String {
        guard let file = a.value("-o") else { return NSTemporaryDirectory() + "vane-\(UUID().uuidString.prefix(8).lowercased()).\(kind)" }
        let path = file as NSString, given = path.pathExtension.lowercased(), folder = path.deletingLastPathComponent
        guard given.isEmpty || given == kind else {
            throw Failure.refused("that writes a .\(kind) file; name it \((path.deletingPathExtension as NSString).lastPathComponent).\(kind)")
        }
        var isFolder: ObjCBool = false
        guard folder.isEmpty || FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) && isFolder.boolValue else {
            throw Failure.refused("there is no folder \(folder)")
        }
        return file
    }

    /// `X,Y`, as `--by` and `--at` take it.
    private static func pair(_ a: Arguments, _ flag: String) throws -> (Double, Double)? {
        guard let text = a.value(flag) else { return nil }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, let x = parts[0], let y = parts[1] else { throw Failure.refused("\(flag) takes two numbers, e.g. 0,300") }
        return (x, y)
    }

    static func call(for a: Arguments, stdin: () throws -> String) throws -> Call {
        // In a batch or a script, where the client's own check has not seen it.
        if a.has("--help") || a.has("-h") { throw Failure.refused(help(for: a.positional)) }
        try checkFits(a)
        var p = a.positional
        guard !p.isEmpty else { throw Failure.refused(usage) }
        let command = p.removeFirst()
        func need(_ what: String) throws -> String {
            guard !p.isEmpty else { throw Failure.refused("vane \(command): missing \(what)") }
            return p.removeFirst()
        }
        switch command {
        case "tabs": return Call(method: "tabs.list", params: a.value("--space").map { ["space": $0] } ?? [:], output: .tabs)
        case "windows": return Call(method: "windows.list", output: .windows)
        case "spaces": return Call(method: "spaces.list", output: .spaces)
        case "open":
            var params: [String: Any] = ["url": try need("URL"), "background": a.has("--background"), "new": a.has("--new"),
                                         "noSnapshot": a.has("--no-snapshot"), "urls": a.has("--urls"), "all": a.has("--all")]
            if let space = a.value("--space") { params["space"] = space }
            return Call(method: "tabs.open", params: params, output: .changes)
        case "close": return Call(method: "tabs.close", params: ["tab": try need("TAB"), "unpin": a.has("--unpin")])
        case "activate": return Call(method: "activate", params: ["target": try need("TAB or SPACE")])
        case "move":
            guard [a.has("--pin"), a.has("--unpin"), a.value("--space") != nil, a.value("--folder") != nil].count(where: { $0 }) == 1 else {
                throw Failure.refused("vane move takes one of --space S, --folder F, --pin or --unpin")
            }
            var params: [String: Any] = ["tab": try need("TAB"), "pin": a.has("--pin"), "unpin": a.has("--unpin")]
            if let space = a.value("--space") { params["space"] = space }
            if let folder = a.value("--folder") { params["folder"] = folder }
            return Call(method: "tabs.move", params: params)
        case "folder" where p.first == "rename" && p.count == 3, "space" where p.first == "rename" && p.count == 3:
            return Call(method: command + "s.rename", params: ["name": p[1], "to": p[2]])
        case "folder", "space":
            guard p.first == "new", p.count >= 2 else { throw Failure.refused("usage: vane \(command) new NAME" + (command == "folder" ? " [TAB…]" : "") + " | rename NAME NEW"
                + (p.first == "delete" ? "; deleting a \(command == "folder" ? "folder" : "Space") is the person's to do" : "")) }
            let live = ["feed", "prs", "issues"].filter { a.value("--" + $0) != nil }
            if command == "folder", !live.isEmpty {
                guard live.count == 1 else { throw Failure.refused("a folder takes one of --feed, --prs or --issues") }
                guard p.count == 2 else { throw Failure.refused("a live folder fills itself and takes no tabs; quote a name with spaces") }
                return Call(method: "folders.newLive", params: ["name": p[1], live[0]: a.value("--" + live[0]) ?? ""])
            }
            return command == "folder" ? Call(method: "folders.new", params: ["name": p[1], "tabs": Array(p.dropFirst(2))])
                : Call(method: "spaces.new", params: ["name": p.dropFirst().joined(separator: " ")])
        case "settings":
            if p.first == "set" {
                guard p.count == 3 else { throw Failure.refused("usage: vane settings set KEY VALUE") }
                return Call(method: "settings.set", params: ["key": p[1], "value": p[2]])
            }
            guard p.isEmpty else { throw Failure.refused("usage: vane settings | vane settings set KEY VALUE") }
            return Call(method: "settings.list", output: .settings)
        case "commands": return Call(method: "commands.list", output: .commands)
        case "run": return Call(method: "commands.run", params: ["name": p.joined(separator: " ")])
        case "state": return Call(method: "state", params: p.first.map { ["part": $0] } ?? [:])
        case "methods": return Call(method: "methods", output: .methods(p.first))
        case "call":
            var params: [String: Any] = [:]
            if let raw = a.value("--params") {
                let text = raw == "-" ? try stdin() : raw
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                    throw Failure.refused("--params must be a JSON object")
                }
                params = object
            }
            for pair in a.pairs {
                guard let eq = pair.firstIndex(of: "=") else { throw Failure.refused("-p takes key=value") }
                params[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
            }
            return Call(method: try need("METHOD"), params: params)
        case "browse": return try browse(a, &p, stdin: stdin)
        default: throw unknown(command, page: false)
        }
    }

    private static func browse(_ a: Arguments, _ p: inout [String], stdin: () throws -> String) throws -> Call {
        guard !p.isEmpty else {
            throw Failure.refused("vane browse takes a command, e.g. `vane browse snapshot -i`; in a batch quote each command: vane batch 'browse url' 'browse title'")
        }
        let sub = p.removeFirst()
        func need(_ what: String) throws -> String {
            guard !p.isEmpty else { throw Failure.refused("vane browse \(sub): missing \(what)") }
            return p.removeFirst()
        }
        var params: [String: Any] = [:]
        if let tab = a.value("--tab") { params["tab"] = tab }
        for (flag, key) in [("--no-snapshot", "noSnapshot"), ("--urls", "urls"), ("--all", "all")] where a.has(flag) {
            params[key] = true
        }
        // Actions answer with what they changed.
        let acts: Set = ["open", "back", "forward", "reload", "click", "hover", "fill", "type", "press", "select",
                         "check", "uncheck", "scroll", "upload", "dialog", "focus", "drag"]
        func make(_ method: String, _ extra: [String: Any] = [:], _ output: Output = .plain) -> Call {
            var output = output
            if case .plain = output, acts.contains(sub) { output = .changes }
            return Call(method: "browse." + method, params: params.merging(extra) { _, new in new }, output: output)
        }
        switch sub {
        case "open": return make("open", ["url": try need("URL")])
        case "back", "forward", "reload", "url", "title": return make(sub)
        case "wait":
            var extra: [String: Any] = [:]
            for key in ["--url", "--text", "--selector", "--fn", "--timeout"] {
                if let value = a.value(key) { extra[String(key.dropFirst(2))] = value }
            }
            if let seconds = a.value("--timeout").flatMap(Double.init), !(0...600).contains(seconds) {
                throw Failure.refused("--timeout is in seconds, 600 at most, not \(a.value("--timeout") ?? "")")
            }
            if let load = p.first, !["load", "domcontentloaded", "networkidle"].contains(load) {
                throw Failure.refused("vane browse wait --load takes load or networkidle, not \(load)")
            }
            if a.has("--idle") || p.first == "networkidle" { extra["idle"] = true }
            if a.has("--page-world") { extra["pageWorld"] = true }
            if a.has("--gone") {
                guard a.value("--text") != nil || a.value("--selector") != nil else { throw Failure.refused("vane browse wait --gone goes with --text or --selector") }
                extra["gone"] = true
            }
            return make("wait", extra)
        case "snapshot":
            var extra: [String: Any] = ["interactive": a.has("-i") || a.has("--interactive")]
            if let s = a.value("--selector") { extra["selector"] = s }
            if let d = a.value("--depth") { extra["depth"] = d }
            return make("snapshot", extra)
        case "text": return make("text", p.first.map { ["selector": $0] } ?? [:])
        case "read": return make("read")
        case "get":
            let what = try need("attr|value|html|box|text|url|title")
            if what == "url" || what == "title" {
                guard p.isEmpty else { throw Failure.refused("vane browse get \(what) takes nothing more") }
                return make(what)
            }
            if what == "text" { return make("text", ["selector": try need("SELECTOR")]) }
            if what == "attr" {
                // agent-browser's order: the element first, then the attribute.
                let selector = try need("SELECTOR")
                return make("get", ["what": what, "selector": selector, "name": try need("NAME")], .value)
            }
            return make("get", ["what": what, "selector": try need("SELECTOR")], .value)
        case "find":
            var extra: [String: Any] = ["by": try need("role|text|label"), "value": try need("VALUE")]
            if let name = a.value("--name") { extra["name"] = name }
            return make("find", extra)
        case "screenshot":
            var extra: [String: Any] = ["full": a.has("--full")]
            if let el = a.value("--el") { extra["selector"] = el }
            return make("screenshot", extra, .image(try output(a, "png")))
        case "pdf":
            guard a.value("-o") != nil else { throw Failure.refused("vane browse pdf: -o FILE is required") }
            return make("pdf", [:], .pdf(try output(a, "pdf")))
        case "click":
            var extra: [String: Any] = ["double": a.has("--double"), "right": a.has("--right")]
            if let (x, y) = try pair(a, "--at") { extra["x"] = x; extra["y"] = y }
            if !(p.isEmpty && a.value("--at") != nil) { extra["selector"] = try need("SELECTOR") }
            return make("click", extra)
        case "focus": return make("focus", ["selector": try need("SELECTOR")])
        case "drag":
            let selector = try need("SELECTOR")
            if let (dx, dy) = try pair(a, "--by") {
                guard p.isEmpty else { throw Failure.refused("vane browse drag takes a second selector or --by DX,DY, not both") }
                return make("drag", ["selector": selector, "dx": dx, "dy": dy])
            }
            return make("drag", ["selector": selector, "to": try need("SELECTOR to drag to (or --by DX,DY)")])
        case "hover": return make("hover", ["selector": try need("SELECTOR")])
        case "fill", "type":
            if sub == "fill", let pairs = try fillPairs(p) { return make("fill", ["fields": pairs]) }
            let selector = try need("SELECTOR")
            guard !p.isEmpty else { throw Failure.refused("vane browse \(sub): missing TEXT" + (sub == "fill" ? "; `fill \(selector) ''` empties the field" : "")) }
            return make(sub, ["selector": selector, "text": p.joined(separator: " ")])
        case "press": return make("press", ["key": try need("KEY")])
        case "select":
            let selector = try need("SELECTOR")
            guard !p.isEmpty else { throw Failure.refused("vane browse select: missing VALUE") }
            return make("select", ["selector": selector, "values": p])
        case "check", "uncheck": return make("check", ["selector": try need("SELECTOR"), "off": sub == "uncheck"])
        case "scroll":
            var extra: [String: Any] = [:]
            // `scroll down`, `scroll up 300`, `scroll top`: agent-browser's words.
            if let to = p.first, ["up", "down", "top", "bottom"].contains(to) {
                if let far = p.dropFirst().first {
                    guard let far = Double(far), to == "up" || to == "down" else { throw Failure.refused("vane browse scroll \(to) takes \(to == "up" || to == "down" ? "a number of pixels" : "nothing more")") }
                    extra["dy"] = to == "up" ? -far : far
                } else { extra["to"] = to }
            } else {
                guard p.count < 2 else { throw Failure.refused("vane browse scroll takes one selector; how far is --by DX,DY") }
                if let selector = p.first { extra["selector"] = selector }
            }
            if let (dx, dy) = try pair(a, "--by") { extra["dx"] = dx; extra["dy"] = dy }
            return make("scroll", extra)
        case "upload":
            if a.has("--cancel") { return make("upload", ["cancel": true]) }
            // `upload FILE…` answers the open chooser; `upload --el SEL FILE…` opens one first.
            // Every word is a file: a selector comes only with --el, so neither is taken for the other.
            let selector = a.value("--el")
            guard !p.isEmpty else { throw Failure.refused("vane browse upload: missing FILE (or --cancel)") }
            guard p.count <= maxFiles else { throw Failure.refused("vane browse upload: at most \(maxFiles) files") }
            // Opened here and passed open, not read by Vane: the sandboxed app can't open your files, and shouldn't.
            var call = make("upload", ["files": p.indices.map { ["name": (p[$0] as NSString).lastPathComponent, "fd": $0] }])
            if let selector { call.params["selector"] = selector }
            call.files = p
            return call
        case "dialog":
            let action = try need("accept|dismiss")
            guard action == "accept" || action == "dismiss" else { throw Failure.refused("dialog accept|dismiss [TEXT]") }
            var extra: [String: Any] = ["action": action]
            if !p.isEmpty { extra["text"] = p.joined(separator: " ") }
            return make("dialog", extra)
        case "cookies":
            switch p.first ?? "get" {
            case "get": return make("cookies", p.count > 1 ? ["name": p[1]] : [:], .cookies)
            case "set":
                guard p.count == 3 else { throw Failure.refused("vane browse cookies set NAME VALUE") }
                return make("cookies.set", ["name": p[1], "value": p[2]])
            case "clear": return make("cookies.clear", p.count > 1 ? ["name": p[1]] : [:])
            default: throw Failure.refused("vane browse cookies [get [NAME]] | set NAME VALUE | clear [NAME]")
            }
        case "storage":
            let kind = try need("local|session")
            guard kind == "local" || kind == "session" else { throw Failure.refused("vane browse storage local|session …") }
            switch p.first ?? "get" {
            case "get": return make("storage", p.count > 1 ? ["kind": kind, "key": p[1]] : ["kind": kind], .value)
            case "set":
                guard p.count == 3 else { throw Failure.refused("vane browse storage \(kind) set KEY VALUE") }
                return make("storage.set", ["kind": kind, "key": p[1], "value": p[2]])
            case "clear": return make("storage.clear", p.count > 1 ? ["kind": kind, "key": p[1]] : ["kind": kind])
            default: throw Failure.refused("vane browse storage local|session [get [KEY]] | set KEY VALUE | clear [KEY]")
            }
        case "network":
            switch p.first ?? "list" {
            case "list": return make("network", a.value("--filter").map { ["filter": $0] } ?? [:], .network)
            case "start", "stop": return make("network." + p[0])
            default: throw Failure.refused("vane browse network [list] [--filter GLOB] | start | stop")
            }
        case "record":
            switch p.first {
            case "start":
                if let fps = a.value("--fps").flatMap(Double.init), !(1...15).contains(fps) { throw Failure.refused("--fps takes 1 to 15") }
                return make("record.start", a.value("--fps").map { ["fps": $0] } ?? [:])
            case "stop":
                let file = try output(a, "mov")
                var call = make("record.stop", [:], .movie(file))
                call.outputs = [file]
                return call
            default: throw Failure.refused("vane browse record start [--fps N] | stop [-o FILE.mov]")
            }
        case "eval":
            let source = try need("JS")
            return make("eval", ["js": source == "-" ? try stdin() : source, "pageWorld": a.has("--page-world")], .value)
        default: throw unknown(sub, page: true)
        }
    }

    /// `fill @e1 ada '#q' secret`: selector and text pairs, filled in order. Nil for the one-field
    /// form, `fill SEL TEXT…`, whose words make one text. A later selector that doesn't fit the pairs
    /// (`fill @e1 ada @e2`, `fill '#user' ada '#pass' my secret`) is refused, never typed as text.
    static func fillPairs(_ words: [String]) throws -> [[String]]? {
        func ref(_ word: String) -> Bool { word.hasPrefix("@e") && (Int(word.dropFirst(2)) ?? 0) > 0 }
        // Plainly a selector: a bare word (`input`) could as well be the text's next one.
        func selector(_ word: String) -> Bool {
            ref(word) || word.contains(/^(text|role|xpath)=|\s>\s|^[a-z]+>[a-z]|^\*\[|:(nth|first|last)-|(^|[\s>+~])([#.][A-Za-z_\\]|(input|textarea|select)[.:]|[a-z][a-z-]*[#\[][A-Za-z_\\]|\[[a-z])/)
        }
        guard words.count >= 3, words.dropFirst().contains(where: selector) else { return nil }
        let later = stride(from: 2, to: words.count, by: 2).map { words[$0] }
        guard words.count.isMultiple(of: 2), later.allSatisfy(selector) else {
            throw Failure.refused("vane browse fill takes one text after each selector; quote text with spaces: fill @e1 \"two words\" '#email' more")
        }
        return stride(from: 0, to: words.count, by: 2).map { [words[$0], words[$0 + 1]] }
    }

    // MARK: Printing

    /// Page text can't write terminal escapes: control characters other than newline and tab go.
    /// `resumable`: what was cut can be read with `--from`, as running the command again only reads again.
    static func sanitize(_ text: String, max: Int, from: Int = 0, resumable: Bool = false) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x09 || !(v < 0x20 || (0x7F...0x9F).contains(v)) { out.append(scalar) }
        }
        let clean = String(out)
        guard from > 0 || clean.count > max else { return clean }
        let part = clean.dropFirst(from).prefix(max), end = from + part.count
        guard end < clean.count else { return String(part) }
        return part + "\n… (cut at \(end) of \(clean.count) characters; " + (resumable ? "--from \(end) reads on, " : "") + "--max N prints more)"
    }

    static func render(_ result: Any?, as output: Output) throws -> String {
        func rows(_ fields: ([String: Any]) -> String) -> String {
            ((result as? [[String: Any]]) ?? []).map(fields).joined(separator: "\n")
        }
        switch output {
        case .tabs:
            return rows { t in
                let marks = [(t["active"] as? Bool == true) ? "active" : nil,
                             (t["kind"] as? String).flatMap { $0 == "today" ? nil : $0 }].compactMap { $0 }
                let folder = (t["folder"] as? String).flatMap { $0.isEmpty ? nil : "/" + $0 } ?? ""
                let place = "\(t["space"] ?? "")\(folder)"     // none for a pop-up window
                return "\(t["id"] ?? "")\t\(t["title"] ?? "")\t\(t["url"] ?? "")\t"
                    + ((place.isEmpty ? [] : ["[\(place)]"]) + (marks.isEmpty ? [] : [marks.joined(separator: ", ")])).joined(separator: " ")
            }
        case .windows:
            return rows { "\($0["id"] ?? "")\t\($0["space"] ?? "")\t\($0["tabs"] ?? 0) tabs" + ($0["key"] as? Bool == true ? "\tkey" : "") }
        case .spaces:
            return rows { "\($0["name"] ?? "")\t\($0["id"] ?? "")" + ($0["current"] as? Bool == true ? "\tcurrent" : "") }
        case .commands:
            return rows { "\($0["title"] ?? "")" }
        case .settings:
            return rows { "\($0["key"] ?? "")\t\($0["value"] ?? "")\t(\(($0["choices"] as? [String] ?? []).joined(separator: "|")))\t\($0["summary"] ?? "")" }
        case .methods(let name):
            let list = ((result as? [[String: Any]]) ?? []).filter { name == nil || ($0["name"] as? String)?.contains(name!) == true }
            if list.isEmpty, let name { throw Failure.refused("no method is called \(name); `vane methods` lists them") }
            return list.map { "\($0["name"] ?? "")\t\($0["summary"] ?? "")" }.joined(separator: "\n")
        case .cookies:
            return rows { c in
                let flags = [(c["secure"] as? Bool == true) ? "secure" : nil, (c["httpOnly"] as? Bool == true) ? "HttpOnly (value hidden)" : nil]
                return "\(c["name"] ?? "")=\(c["value"] ?? "")\t\(c["domain"] ?? "")\(c["path"] ?? "")"
                    + ((c["expires"] as? String).map { "\texpires \($0)" } ?? "\tsession")
                    + (flags.compactMap { $0 }.isEmpty ? "" : "\t" + flags.compactMap { $0 }.joined(separator: ", "))
            }
        case .network:
            return rows { n in
                "\(n["ms"] ?? 0) ms\t\(n["bytes"] ?? 0) B\t\(n["type"] ?? "")\t\(n["url"] ?? "")"
            }
        case .movie(let file):
            // Vane wrote it straight into the file.
            return file
        case .image(let file), .pdf(let file):
            let key = if case .pdf = output { "pdf" } else { "png" }
            guard let b64 = (result as? [String: Any])?[key] as? String, let data = Data(base64Encoded: b64) else {
                throw Failure.refused("Vane sent no \(key)")
            }
            try data.write(to: URL(fileURLWithPath: file))
            return file
        case .changes:
            // An action's own answer (select's values, scroll's position) comes first.
            guard let reply = result as? [String: Any], let text = reply["text"] as? String else { return try render(result, as: .plain) }
            guard let value = reply["result"], !(value is NSNull) else { return text }
            let shown = value is String ? try render(value, as: .plain)
                : String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
            return shown + "\n" + text
        case .value where result == nil || result is NSNull: return "null"
        case .plain, .value:
            switch result {
            case let s as String: return s
            // 1 and 0 are numbers, not true and false: only a real boolean is printed as one.
            case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
            case let b as Bool: return b ? "true" : "false"
            case nil, is NSNull: return "ok"
            case let value? where !JSONSerialization.isValidJSONObject(value) && !(value is NSNumber): return String(describing: value)
            default:
                let data = try JSONSerialization.data(withJSONObject: result!, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
                return String(decoding: data, as: UTF8.self)
            }
        }
    }

    // MARK: The socket

    static func send(_ call: Call, directories: [String]) throws -> [String: Any] {
        var request: [String: Any] = ["id": 1, "method": call.method, "params": call.params]
        if let agent = agent(ProcessInfo.processInfo.environment) { request["agent"] = agent }
        // JSONSerialization raises (uncatchably) on NaN, Infinity or a date a script passed.
        guard JSONSerialization.isValidJSONObject(request) else {
            throw Failure.refused("the request's parameters aren't plain JSON (NaN, Infinity or a date?)")
        }
        let existing = directories.map { $0 + "/" + socketName }.filter { path in
            var info = stat()
            return lstat(path, &info) == 0 || errno == EPERM || errno == EACCES
        }
        // Why Vane isn't there, or hung up: Stop leaves a file that says so.
        func away(_ reason: String) -> Failure {
            guard directories.contains(where: { FileManager.default.fileExists(atPath: $0 + "/" + stoppedName) }) else { return .unreachable(reason) }
            return .stopped("the person using Vane pressed Stop, which ended agent control; don't carry on or ask them to turn it back on unless they say so")
        }
        guard var path = existing.first else {
            // One folder is the one --data-dir or VANE_DATA_DIR named.
            if directories.count == 1, !FileManager.default.fileExists(atPath: directories[0]) {
                throw Failure.unreachable("Vane isn't running there: there is no folder \(directories[0]) (from --data-dir or VANE_DATA_DIR)")
            }
            throw away("Vane isn't running, or agent control is off: turn on Settings → Advanced → "
                + "Allow agents to control Vane. (Looked in \(directories.joined(separator: ", ")).)")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var connected = connect(fd, to: path)
        // A Vane that has quit leaves its socket's file behind: another may be running further on.
        for other in existing.dropFirst() where connected != 0 && errno == ECONNREFUSED {
            path = other
            connected = connect(fd, to: path)
        }
        guard connected == 0 else {
            let reason = errno == EPERM || errno == EACCES
                ? "macOS didn't let this terminal reach Vane's data folder; allow it to access data from other apps"
                : "Vane isn't running (\(String(cString: strerror(errno))))"
            throw Failure.unreachable("\(reason): \(path)")
        }
        var line = try JSONSerialization.data(withJSONObject: request)
        // Vane closes a connection whose line passes the cap; say why here instead.
        guard line.count <= maxLine else { throw Failure.refused("the request is \(line.count / 1024) KB, over Vane's 1 MB limit") }
        line.append(0x0A)
        let inputs = try call.files.map { path in
            let file = open(path, O_RDONLY)
            guard file >= 0 else { throw Failure.refused("can't read \(path): \(String(cString: strerror(errno)))") }
            return file
        }
        // Vane writes a new file beside each output, which replaces it only once Vane says it is
        // done: a failed request never empties or removes a file that was there.
        for path in call.outputs {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
                inputs.forEach { close($0) }
                throw Failure.refused("\(path) is a folder; -o takes a file name")
            }
        }
        let temporary = call.outputs.map { path in
            ((path as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent(".\((path as NSString).lastPathComponent).\(UUID().uuidString).part")
        }
        var outputs: [Int32] = []
        for path in temporary {
            let file = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard file >= 0 else {
                outputs.forEach { close($0) }
                temporary.prefix(outputs.count).forEach { unlink($0) }
                inputs.forEach { close($0) }
                throw Failure.refused("can't write beside \(path): \(String(cString: strerror(errno)))")
            }
            outputs.append(file)
        }
        var answered = false
        defer { if !answered { temporary.forEach { unlink($0) } } }
        let files = inputs + outputs
        defer { files.forEach { close($0) } }
        // The files go with the line's first bytes, so Vane knows which request they belong to.
        var control = rights(files)
        let sent = line.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n: Int
                if offset == 0 && !control.isEmpty {
                    n = control.withUnsafeMutableBytes { control in
                        var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: raw.baseAddress!), iov_len: raw.count)
                        return withUnsafeMutablePointer(to: &vector) { vector in
                            var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                                                 msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                            return sendmsg(fd, &message, 0)
                        }
                    }
                } else {
                    n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        // Vane hung up on the request: what it said first is still there to read, then the end.
        if !sent { shutdown(fd, SHUT_WR) }
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        // Only the new chunk is scanned: rescanning the whole reply made large screenshots quadratic.
        var done = false
        while !done {
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { throw away("Vane closed the connection before answering") }
            done = chunk[0..<n].contains(0x0A)
            reply.append(contentsOf: chunk[0..<n])
        }
        guard let object = try? JSONSerialization.jsonObject(with: reply.prefix { $0 != 0x0A }) as? [String: Any] else {
            throw Failure.unreachable("Vane's answer wasn't readable")
        }
        if let error = object["error"] as? [String: Any] {
            if error["code"] as? String == "stopped" { throw away("Vane stopped") }
            return object
        }
        answered = true
        for (part, path) in zip(temporary, call.outputs) where rename(part, path) != 0 {
            throw Failure.refused("Vane wrote \(part) but it couldn't replace \(path): \(String(cString: strerror(errno)))")
        }
        return object
    }

    static let maxFiles = 16

    /// One `SCM_RIGHTS` control message carrying `files` (`ControlFiles` reads it in Vane).
    static func rights(_ files: [Int32]) -> [UInt8] {
        guard !files.isEmpty else { return [] }
        let header = (MemoryLayout<cmsghdr>.size + 3) & ~3
        var control = [UInt8](repeating: 0, count: header + files.count * 4)
        control.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: cmsghdr(cmsg_len: socklen_t(header + files.count * 4), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS),
                           toByteOffset: 0, as: cmsghdr.self)
            for (i, file) in files.enumerated() { raw.storeBytes(of: file, toByteOffset: header + i * 4, as: Int32.self) }
        }
        return control
    }

    /// `sun_path` holds 104 bytes and the sandboxed app's container path can be longer, so
    /// a long path is reached by name from inside its directory (this process is single-threaded).
    private static func connect(_ fd: Int32, to path: String) -> Int32 {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        var name = path
        var cwd: Int32 = -1
        if path.utf8.count >= capacity {
            // Come back afterwards, or a relative `-o FILE` would land in Vane's data folder.
            cwd = open(".", O_RDONLY)
            guard cwd >= 0, chdir((path as NSString).deletingLastPathComponent) == 0 else {
                if cwd >= 0 { close(cwd) }
                return -1
            }
            name = (path as NSString).lastPathComponent
        }
        defer { if cwd >= 0 { _ = fchdir(cwd); close(cwd) } }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(name.utf8.prefix(capacity - 1)) + [0]) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    // MARK: Local commands

    static func installSkill(target: String, project: Bool, home: String, cwd: String) throws -> String {
        guard let folder = skillFolder(target) else { throw Failure.refused("--target claude-code, codex or general") }
        let directory = (project ? cwd : home) + "/" + folder
        try refuseAnotherSkill(directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let file = directory + "/SKILL.md"
        try Data(Skill.text.utf8).write(to: URL(fileURLWithPath: file))
        return file
    }

    /// Where this binary is, inside Vane.app.
    static var me: String? { Bundle.main.executableURL?.resolvingSymlinksInPath().path }

    /// How `vane install` left things: the agents are those with Vane's skill, or while nothing is in
    /// place those who would get it. `line` is what `--check` prints and Settings reads.
    struct Installed {
        enum State: String { case installed, outdated, missing }
        var state: State, agents: [String]
        var line: String { "\(state.rawValue): " + (agents.isEmpty ? "no agents" : agents.joined(separator: ", ")) }
    }

    /// Who a skill can go to: any agent that reads ~/.agents (Codex, Cursor, Copilot…), and Claude Code, which reads only its own.
    private static let targets = ["general", "claude-code"]
    /// `--only claude-code,general`, or `none`.
    static func agents(named list: String) throws -> [String] {
        let names = list.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if names == ["none"] { return [] }
        let chosen = names.map { $0 == "codex" ? "general" : $0 }
        guard chosen.allSatisfy(targets.contains) else {
            throw Failure.refused("--only claude-code, general (Codex and other agents), both with a comma between, or none")
        }
        return targets.filter(chosen.contains)
    }
    private static func skillFolder(_ target: String) -> String? {
        switch target {
        case "claude-code": ".claude/skills/vane"
        case "codex", "general": ".agents/skills/vane"
        default: nil
        }
    }
    /// A link an installed Vane made, wherever that Vane was.
    private static func isOurs(_ destination: String) -> Bool { destination.hasSuffix(".app/Contents/Helpers/vane") }

    /// What every Vane's skill has said of itself; a `vane` skill without it is someone else's.
    private static func isOurSkill(_ text: String) -> Bool { text.contains("description: Drive the Vane browser") }
    private static func refuseAnotherSkill(_ directory: String) throws {
        let file = directory + "/SKILL.md"
        guard FileManager.default.fileExists(atPath: file), (try? String(contentsOfFile: file, encoding: .utf8)).map(isOurSkill) != true else { return }
        throw Failure.refused("\(file) isn't the skill Vane wrote, or its description was changed; move it out of the way first")
    }

    /// Where `path` leads, through any links, also when nothing is there yet.
    private static func real(_ path: String, links: Int = 0) -> String {
        if let found = realpath(path, nil) { defer { free(found) }; return String(cString: found) }
        let parent = (path as NSString).deletingLastPathComponent
        guard path.count > 1, !parent.isEmpty, links < 32 else { return path }
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            return real(target.hasPrefix("/") ? target : parent + "/" + target, links: links + 1)
        }
        return real(parent, links: links) + "/" + (path as NSString).lastPathComponent
    }

    /// `vane install`: the command and the skill at once, with nothing written when either is refused. Settings' Install button runs it too.
    /// With `only`, exactly those agents have Vane's skill afterwards; without, those who had it, or at first those who are here.
    static func install(home: String, only: [String]? = nil, me: String? = me) throws -> [String] {
        func folder(_ target: String) -> String { "\(home)/\(skillFolder(target) ?? "")" }
        func file(_ target: String) -> String { folder(target) + "/SKILL.md" }
        let had = installed(home: home, me: me).agents
        let chosen = only ?? (had.isEmpty ? found(home: home) : had), dropped = targets.filter { !chosen.contains($0) }
        for target in chosen { try refuseAnotherSkill(folder(target)) }
        if only != nil, let one = chosen.first, let other = dropped.first, real(file(one)) == real(file(other)) {
            throw Failure.refused("\(file(one)) and \(file(other)) lead to the same place on this Mac, so these agents get the skill together or not at all")
        }
        func hasOurs(_ file: String) -> Bool { (try? String(contentsOfFile: file, encoding: .utf8)).map(isOurSkill) == true }
        // Before anything is written: a link that leads nowhere yet may lead to what is written next.
        let leaving = dropped.map { file($0) }.filter(hasOurs)
        var done = try [installCLI(home: home, me: me)] + chosen.map { try installSkill(target: $0, project: false, home: home, cwd: home) }
        for file in leaving where hasOurs(file) {  // still: the two may have been one
            try FileManager.default.removeItem(atPath: file)
            rmdir((file as NSString).deletingLastPathComponent)  // only when nothing else is in it
            done.append("removed " + file)
        }
        return done
    }
    private static func found(home: String) -> [String] {
        targets.filter { $0 == "general" || FileManager.default.fileExists(atPath: home + "/.claude") }
    }

    /// `vane install --check`: whether the link leads to this Vane and the skills are its own.
    static func installed(home: String, me: String? = me) -> Installed {
        let link = try? FileManager.default.destinationOfSymbolicLink(atPath: home + "/.local/bin/vane")
        let skills = targets.compactMap { target in
            skillFolder(target).flatMap { try? String(contentsOfFile: "\(home)/\($0)/SKILL.md", encoding: .utf8) }.map { (target, $0) }
        }.filter { isOurSkill($0.1) }
        if link != nil, link == me, skills.allSatisfy({ $0.1 == Skill.text }) { return Installed(state: .installed, agents: skills.map(\.0)) }
        if link.map(isOurs) != true, skills.isEmpty { return Installed(state: .missing, agents: found(home: home)) }
        return Installed(state: .outdated, agents: skills.map(\.0))
    }

    /// `~/.local/bin/vane` → this binary inside Vane.app.
    static func installCLI(home: String, me: String? = me) throws -> String {
        guard let me else { throw Failure.refused("can't tell where this vane is") }
        let bin = home + "/.local/bin", link = bin + "/vane"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        if let existing = try? FileManager.default.destinationOfSymbolicLink(atPath: link) {
            if existing == me { return link }
            guard isOurs(existing) else {
                throw Failure.refused("\(link) already leads to another program (\(existing)); move it out of the way first")
            }
            try FileManager.default.removeItem(atPath: link)
        } else if FileManager.default.fileExists(atPath: link) {
            throw Failure.refused("\(link) exists and isn't a link; move it out of the way first")
        }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: me)
        return link
    }

    /// The version of the Vane this client is inside; a build outside an app has none.
    static func version() -> String {
        var url = Bundle.main.executableURL?.resolvingSymlinksInPath()
        while let here = url, here.path != "/" {
            if here.pathExtension == "app", let version = Bundle(url: here)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { return version }
            url = here.deletingLastPathComponent()
        }
        return "(not inside a Vane app)"
    }

    static let usage = """
        usage: vane [--json] [--data-dir DIR] [--max N] [--from N] COMMAND …
               vane help COMMAND   vane --version

        app:
          tabs [--space S]             windows        spaces
          open URL [--space S] [--background] [--new] close TAB [--unpin]   (prints the tab id and its snapshot -i;
                                       reuses a tab already showing URL, without loading it again, unless --new)
          activate TAB|SPACE           move TAB --space S|--folder F|--pin|--unpin
          folder new NAME [TAB…]       (pinned, in the front window's Space)   folder rename NAME NEW
          space new NAME   space rename NAME NEW
          folder new NAME --feed URL|--prs FILTER|--issues FILTER   (a live folder, which fills itself; FILTER:
                                       involved, review-requested (prs only), assigned, created, mentioned, on-my-repos)
          settings                     settings set KEY VALUE   (Battery Saver, search engine, sounds, tab previews, Max helpers)
          commands                     run "Command name"   ("New Tab" only opens the command bar; a new tab is open URL)
          events [EVENT…]              on EVENT[,EVENT…] -- PROGRAM…   (the event's JSON on stdin)
                                       both run until stopped, or for --count N events or --timeout SECONDS
          hooks list | install NAME EVENT[,…] -- PROGRAM… | uninstall NAME | run
                                       events: tab.opened|closed|navigated|activated, space.changed,
                                       download.finished, page.load
          script FILE.js|-             JavaScript with vane.click('@e3'), vane.eval(…), vane.run(…words)…
          state [sidebar|library|space|window]
          call METHOD [-p k=v]… [--params JSON|-]     methods [NAME]
          batch 'CMD …' 'CMD …'…  (or one command per stdin line): in order, stops at the first failure
                                       quote each command; its line isn't a shell line (no && | > #)
                                       'CMD … => name' keeps its output for $name in later steps
                                       '?CMD …' may fail (a cookie banner that isn't there): skipped, the rest go on
                                       a step's own --tab picks its tab, so one batch can copy from one site to another

        page (vane browse CMD [--tab tN|SITE|TITLE|active]):
          open URL | back | forward | reload | url | title
          wait [--idle|--url GLOB|--text T|--selector S|--fn JS [--page-world]] [--timeout SECONDS]   (default: page load, 10 s;
                                       at most 600; several: all of them; --gone: until the text or element has gone)
          snapshot [-i] [--all] [--urls] [--selector S] [--depth N]   (-i on a big page: what's on screen; --all for the rest)
          read (main content as Markdown)   text [SEL]   get attr SEL NAME | get value|html|box|text SEL | get url|title   find role|text|label VALUE [--name N]
          screenshot [--full] [--el SEL] [-o FILE.png]    pdf -o FILE.pdf   (no -o: a new file in the temporary folder)
          click SEL [--double|--right]   click [SEL] --at X,Y (a point in the element, or on the page)   hover SEL   focus SEL
          fill SEL TEXT | fill SEL1 T1 SEL2 T2…   type SEL TEXT   press KEY   drag SEL SEL2 | drag SEL --by DX,DY
          select SEL VALUE…   check SEL   uncheck SEL   scroll [SEL] [--by DX,DY] | scroll up|down [PIXELS] | scroll top|bottom
          upload FILE… | upload --cancel (answer an open file chooser)   upload --el SEL FILE… (open and answer)
          dialog accept|dismiss [TEXT]   eval JS|- [--page-world]
          cookies [get [NAME]] | set NAME VALUE | clear [NAME]   (the tab's site; HttpOnly values hidden)
          storage local|session [get [KEY]] | set KEY VALUE | clear [KEY]
          network [--filter GLOB] | start | stop   record start [--fps N] | stop [-o FILE.mov]
          actions wait for the page to settle and print what changed (+ added, ~ changed, - … (gone))
          or the new page's own list; --no-snapshot prints ok at once
          links show as /path (same site) or host/path, cut at 60 characters; --urls prints them whole
          a cut answer says how much is left: --from N reads on, --max N prints more at once
          without --tab an agent stays on the tab it opened or activated last, whatever tab the person looks at;
          --tab active is the one in front (an agent: VANE_AGENT, or a Claude Code, Codex or T3 Code session)
          selectors: @e3 (snapshot ref), CSS, text=…, role=button[name="…"], xpath=…

        setup:
          install [--only AGENTS]      (both of the two below: the command, and the skill for the agents on this Mac.
                                       AGENTS: claude-code, general (Codex and others), both with a comma, or none;
                                       Vane's skill is taken away from the rest)
          install --check              (only looks: installed, outdated or missing, and for which agents)
          skills get                   skills install --target claude-code|codex|general [--project]
          install-cli                  (links ~/.local/bin/vane to this binary)

        exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable, agent control off or stopped by the person
        """
}
