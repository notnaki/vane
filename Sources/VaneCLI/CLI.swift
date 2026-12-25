import Foundation

/// `vane`: drives a running Vane over `<data dir>/VaneControl.sock`. Foundation only, and
/// deliberately no `vane` module import, so it starts instantly; the few facts it shares
/// with the app (where the data directory is, the socket's name) are repeated here.
/// See docs/CLI.md and the SKILL.md text in Skill.swift.
enum CLI {
    static let socketName = "VaneControl.sock"
    /// The longest request line Vane reads (`ControlRequest.maxLine`).
    static let maxLine = 1 << 20
    static let bundleID = "io.github.notnaki.vane"

    enum Failure: Error {
        /// Exit 1: bad arguments, or Vane refused the request.
        case refused(String)
        /// Exit 2: no Vane to talk to.
        case unreachable(String)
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
                                          "--target", "-p", "--folder", "--filter", "--fps",
                                          "--feed", "--prs", "--issues"]
    static let switchFlags: Set<String> = ["--json", "--background", "--pin", "--unpin", "-i", "--interactive", "--full",
                                           "--double", "--right", "--page-world", "--project", "--help", "-h",
                                           "--no-snapshot", "--urls", "--all", "--new", "--cancel",
                                           "--idle",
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
                quote = c; started = true
            } else if c == " " || c == "\t" {
                if started {
                    if fromVariable { substituted.insert(words.count) }
                    words.append(word); word = ""; started = false; fromVariable = false
                }
            } else {
                word.append(c); started = true
            }
        }
        guard quote == nil, !escaped else { throw Failure.refused("batch: unclosed quote in: \(line)") }
        if started {
            if fromVariable { substituted.insert(words.count) }
            words.append(word)
        }
        if words.first == "vane", !substituted.contains(0) {
            words.removeFirst()
            substituted = Set(substituted.map { $0 - 1 })
        }
        var step = try parse(words, text: substituted)
        for key in ["--data-dir", "--tab", "--max"] where step.values[key] == nil { step.values[key] = outer.values[key] }
        if outer.has("--json") { step.flags.insert("--json") }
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
                if valueFlags.contains(arg) {
                    guard i + 1 < args.count else { throw Failure.refused("\(arg) needs a value") }
                    if arg == "-p" { parsed.pairs.append(args[i + 1]) } else { parsed.values[arg] = args[i + 1] }
                    i += 2
                    continue
                }
                guard switchFlags.contains(arg) else {
                    throw Failure.refused("unknown option \(arg); text that starts with - goes after --, e.g. vane browse fill '#q' -- \(arg)")
                }
                parsed.flags.insert(arg)
            } else {
                parsed.positional.append(arg)
            }
            i += 1
        }
        for flag in ["--max", "--depth", "--timeout", "--fps"] {
            if let value = parsed.values[flag], flag == "--max" || flag == "--depth" ? Int(value) == nil : Double(value) == nil { throw Failure.refused("\(flag) takes a number, not \(value)") }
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
        "close": (1, []), "activate": (1, []), "move": (1, ["--space", "--folder", "--pin", "--unpin"]),
        "folder": (.max, ["--feed", "--prs", "--issues"]), "space": (.max, []),
        "settings": (3, []), "commands": (0, []), "run": (.max, []), "state": (1, []),
        "methods": (1, []), "call": (1, ["--params", "-p"]),
        "browse open": (1, []), "browse back": (0, []), "browse forward": (0, []), "browse reload": (0, []),
        "browse url": (0, []), "browse title": (0, []), "browse read": (0, []), "browse text": (1, []),
        "browse wait": (0, ["--load", "--idle", "--url", "--text", "--selector", "--fn", "--timeout"]),
        "browse snapshot": (0, ["-i", "--interactive", "--selector", "--depth"]),
        "browse get": (3, []), "browse find": (2, ["--name"]),
        "browse screenshot": (0, ["--full", "--el", "-o"]), "browse pdf": (0, ["-o"]),
        "browse click": (1, ["--double", "--right"]), "browse hover": (1, []),
        "browse fill": (.max, []), "browse type": (.max, []), "browse press": (1, []), "browse select": (.max, []),
        "browse check": (1, []), "browse uncheck": (1, []), "browse scroll": (1, ["--by"]),
        "browse upload": (.max, ["--el", "--cancel"]), "browse dialog": (.max, []), "browse eval": (1, ["--page-world"]),
        "browse cookies": (3, []), "browse storage": (4, []), "browse network": (1, ["--filter"]),
        "browse record": (1, ["--fps", "-o"]),
    ]
    /// Every command has these; `--tab` also reaches a batch's app commands from outside.
    private static let common: Set<String> = ["--json", "--data-dir", "--max", "--tab"]
    private static let browseCommon: Set<String> = ["--no-snapshot", "--urls", "--all"]

    private static func checkFits(_ a: Arguments) throws {
        let page = a.positional.first == "browse"
        let name = a.positional.prefix(page ? 2 : 1).joined(separator: " ")
        // An unknown command gets its own error below.
        guard let (most, options) = takes[name] else { return }
        let words = a.positional.dropFirst(page ? 2 : 1)
        // `wait --load networkidle` is agent-browser's `--idle`.
        if words.count > most, !(name == "browse wait" && a.has("--load") && words.count == 1) {
            throw Failure.refused("vane \(name) doesn't take “\(words.dropFirst(most).first ?? "")”; put text with spaces in quotes (`vane help` lists commands)")
        }
        let given = a.flags.union(a.values.keys).union(a.pairs.isEmpty ? [] : ["-p"])
        if let odd = given.subtracting(options).subtracting(common).subtracting(page ? browseCommon : []).min() {
            throw Failure.refused("vane \(name) has no \(odd) option (`vane help` lists commands)")
        }
    }

    static func call(for a: Arguments, stdin: () throws -> String) throws -> Call {
        // In a batch or a script, where the client's own check has not seen it.
        if a.has("--help") || a.has("-h") { throw Failure.refused(usage) }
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
        case "close": return Call(method: "tabs.close", params: ["tab": try need("TAB")])
        case "activate": return Call(method: "activate", params: ["target": try need("TAB or SPACE")])
        case "move":
            guard [a.has("--pin"), a.has("--unpin"), a.value("--space") != nil, a.value("--folder") != nil].count(where: { $0 }) == 1 else {
                throw Failure.refused("vane move takes one of --space S, --folder F, --pin or --unpin")
            }
            var params: [String: Any] = ["tab": try need("TAB"), "pin": a.has("--pin"), "unpin": a.has("--unpin")]
            if let space = a.value("--space") { params["space"] = space }
            if let folder = a.value("--folder") { params["folder"] = folder }
            return Call(method: "tabs.move", params: params)
        case "folder", "space":
            guard p.first == "new", p.count >= 2 else { throw Failure.refused("usage: vane \(command) new NAME" + (command == "folder" ? " [TAB…]" : "")) }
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
        default: throw Failure.refused("unknown command \(command)\n\n" + usage)
        }
    }

    private static func browse(_ a: Arguments, _ p: inout [String], stdin: () throws -> String) throws -> Call {
        guard !p.isEmpty else { throw Failure.refused(usage) }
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
                         "check", "uncheck", "scroll", "upload", "dialog"]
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
            if a.has("--idle") || p.first == "networkidle" { extra["idle"] = true }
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
            return make("screenshot", extra, .image(a.value("-o") ?? "vane-screenshot.png"))
        case "pdf":
            guard let file = a.value("-o") else { throw Failure.refused("vane browse pdf: -o FILE is required") }
            return make("pdf", [:], .pdf(file))
        case "click": return make("click", ["selector": try need("SELECTOR"), "double": a.has("--double"), "right": a.has("--right")])
        case "hover": return make("hover", ["selector": try need("SELECTOR")])
        case "fill", "type":
            if sub == "fill", let pairs = try fillPairs(p) { return make("fill", ["fields": pairs]) }
            let selector = try need("SELECTOR")
            return make(sub, ["selector": selector, "text": p.joined(separator: " ")])
        case "press": return make("press", ["key": try need("KEY")])
        case "select":
            let selector = try need("SELECTOR")
            guard !p.isEmpty else { throw Failure.refused("vane browse select: missing VALUE") }
            return make("select", ["selector": selector, "values": p])
        case "check", "uncheck": return make("check", ["selector": try need("SELECTOR"), "off": sub == "uncheck"])
        case "scroll":
            var extra: [String: Any] = [:]
            if let selector = p.first { extra["selector"] = selector }
            if let by = a.value("--by") {
                let parts = by.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 2 else { throw Failure.refused("--by takes DX,DY") }
                extra["dx"] = parts[0]; extra["dy"] = parts[1]
            }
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
            case "start": return make("record.start", a.value("--fps").map { ["fps": $0] } ?? [:])
            case "stop":
                var call = make("record.stop", [:], .movie(a.value("-o") ?? "vane-recording.mov"))
                call.outputs = [a.value("-o") ?? "vane-recording.mov"]
                return call
            default: throw Failure.refused("vane browse record start [--fps N] | stop [-o FILE.mov]")
            }
        case "eval":
            let source = try need("JS")
            return make("eval", ["js": source == "-" ? try stdin() : source, "pageWorld": a.has("--page-world")], .value)
        default: throw Failure.refused("unknown browse command \(sub)\n\n" + usage)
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
    static func sanitize(_ text: String, max: Int) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x09 || !(v < 0x20 || (0x7F...0x9F).contains(v)) { out.append(scalar) }
        }
        let clean = String(out)
        guard clean.count > max else { return clean }
        return String(clean.prefix(max)) + "\n… (cut at \(max) characters; --max N for more)"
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
                return "\(t["id"] ?? "")\t\(t["title"] ?? "")\t\(t["url"] ?? "")\t[\(t["space"] ?? "")\(folder)]"
                    + (marks.isEmpty ? "" : " " + marks.joined(separator: ", "))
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
            let list = ((result as? [[String: Any]]) ?? []).filter { name == nil || ($0["name"] as? String)?.hasPrefix(name!) == true }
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
        let request: [String: Any] = ["id": 1, "method": call.method, "params": call.params]
        // JSONSerialization raises (uncatchably) on NaN, Infinity or a date a script passed.
        guard JSONSerialization.isValidJSONObject(request) else {
            throw Failure.refused("the request's parameters aren't plain JSON (NaN, Infinity or a date?)")
        }
        let existing = directories.map { $0 + "/" + socketName }.filter { path in
            var info = stat()
            return lstat(path, &info) == 0 || errno == EPERM || errno == EACCES
        }
        guard var path = existing.first else {
            throw Failure.unreachable("Vane isn't running, or agent control is off: turn on Settings → Advanced → "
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
            guard n > 0 else { throw Failure.unreachable("Vane closed the connection before answering") }
            done = chunk[0..<n].contains(0x0A)
            reply.append(contentsOf: chunk[0..<n])
        }
        guard let object = try? JSONSerialization.jsonObject(with: reply.prefix { $0 != 0x0A }) as? [String: Any] else {
            throw Failure.unreachable("Vane's answer wasn't readable")
        }
        guard object["error"] == nil else { return object }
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
        let folder = switch target {
        case "claude-code": ".claude/skills/vane"
        case "codex", "general": ".agents/skills/vane"
        default: throw Failure.refused("--target claude-code, codex or general")
        }
        let directory = (project ? cwd : home) + "/" + folder
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let file = directory + "/SKILL.md"
        try Data(Skill.text.utf8).write(to: URL(fileURLWithPath: file))
        return file
    }

    /// `~/.local/bin/vane` → this binary inside Vane.app.
    static func installCLI(home: String) throws -> String {
        guard let me = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
            throw Failure.refused("can't tell where this vane is")
        }
        let bin = home + "/.local/bin", link = bin + "/vane"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        if let existing = try? FileManager.default.destinationOfSymbolicLink(atPath: link) {
            if existing == me { return link }
            try FileManager.default.removeItem(atPath: link)
        } else if FileManager.default.fileExists(atPath: link) {
            throw Failure.refused("\(link) exists and isn't a link; move it out of the way first")
        }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: me)
        return link
    }

    static let usage = """
        usage: vane [--json] [--data-dir DIR] [--max N] COMMAND …

        app:
          tabs [--space S]             windows        spaces
          open URL [--space S] [--background] [--new] close TAB   (prints the tab id and its snapshot -i;
                                       reuses a tab already showing URL unless --new)
          activate TAB|SPACE           move TAB --space S|--folder F|--pin|--unpin
          folder new NAME [TAB…]       (pinned, in the front window's Space)   space new NAME
          folder new NAME --feed URL|--prs FILTER|--issues FILTER   (a live folder, which fills itself; FILTER:
                                       involved, review-requested (prs only), assigned, created, mentioned, on-my-repos)
          settings                     settings set KEY VALUE   (Battery Saver, search engine, sounds, tab previews, Max helpers)
          commands                     run "Command name"
          events [EVENT…] [--json]     on EVENT[,EVENT…] -- PROGRAM…   (the event's JSON on stdin)
          hooks list | install NAME EVENT[,…] -- PROGRAM… | uninstall NAME | run
                                       events: tab.opened|closed|navigated|activated, space.changed,
                                       download.finished, page.load
          script FILE.js|-             JavaScript with vane.click('@e3'), vane.eval(…), vane.run(…words)…
          state [sidebar|library|space|window]
          call METHOD [-p k=v]… [--params JSON|-]     methods [NAME]
          batch 'CMD …' 'CMD …'…  (or one command per stdin line): in order, stops at the first failure
                                       'CMD … => name' keeps its output for $name in later steps
                                       '?CMD …' may fail (a cookie banner that isn't there): skipped, the rest go on
                                       a step's own --tab picks its tab, so one batch can copy from one site to another

        page (vane browse CMD [--tab tN|SITE|TITLE]; the active tab otherwise):
          open URL | back | forward | reload | url | title
          wait [--load|--idle|--url GLOB|--text T|--selector S|--fn JS] [--timeout S]   (default: page load, 10 s; at most 600)
          snapshot [-i] [--all] [--urls] [--selector S] [--depth N]   (-i on a big page: what's on screen; --all for the rest)
          read (main content as Markdown)   text [SEL]   get attr SEL NAME | get value|html|box|text SEL | get url|title   find role|text|label VALUE [--name N]
          screenshot [--full] [--el SEL] [-o FILE]    pdf -o FILE
          click SEL [--double|--right]   hover SEL   fill SEL TEXT | fill SEL1 T1 SEL2 T2…   type SEL TEXT   press KEY
          select SEL VALUE…   check SEL   uncheck SEL   scroll [SEL] [--by DX,DY]
          upload FILE… | upload --cancel (answer an open file chooser)   upload --el SEL FILE… (open and answer)
          dialog accept|dismiss [TEXT]   eval JS|- [--page-world]
          cookies [get [NAME]] | set NAME VALUE | clear [NAME]   (the tab's site; HttpOnly values hidden)
          storage local|session [get [KEY]] | set KEY VALUE | clear [KEY]
          network [--filter GLOB] | start | stop   record start [--fps N] | stop [-o FILE.mov]
          actions wait for the page to settle and print what changed (+ added, ~ changed, - removed)
          or the new page's snapshot -i; --no-snapshot prints ok at once
          links show as /path (same site) or host/path, cut at 60 characters; --urls prints them whole
          selectors: @e3 (snapshot ref), CSS, text=…, role=button[name="…"], xpath=…

        setup:
          skills get                   skills install --target claude-code|codex|general [--project]
          install-cli                  (links ~/.local/bin/vane to this binary)

        exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable or agent control off
        """
}
