import Foundation
import VaneCore

/// The wire format of `VaneControl.sock`: one JSON object per line each way.
/// A request is `{"id":N,"method":"tabs.list","params":{…}}`; a reply carries the same id
/// and either `result` or `error: {code, message}`. Everything here is pure, so the unit
/// tests reach it without a socket or a browser. See docs/CLI.md.
package struct ControlError: Error, Equatable {
    package let code: String
    package let message: String
    /// The tab's `snapshot -i` when a page command failed to find its element, so the
    /// agent can fix the step without another round trip.
    package var snapshot: String?
    package init(_ code: String, _ message: String) { self.code = code; self.message = message }

    /// The codes that come with the page's snapshot.
    package static let showsPage: Set<String> = ["no_element", "stale_ref", "timeout", "covered"]

    package static func bad(_ message: String) -> ControlError { ControlError("bad_request", message) }
    package static func refused(_ message: String) -> ControlError { ControlError("refused", message) }
}

package struct ControlRequest {
    package let id: Int
    package let method: String
    package var params: [String: Any]
    /// Who asks (`CLI.agent`): an agent keeps to a tab of its own (`ControlTabs`). Nil for a person's terminal.
    package var agent: String?
    /// Open files the client passed with the line (`ControlFiles`), by `files[i].fd` index.
    /// The server closes them once the request is done.
    package var descriptors: [Int32] = []

    package static let maxLine = 1 << 20

    package static func parse(_ line: Data) throws -> ControlRequest {
        guard line.count <= maxLine else { throw ControlError.bad("request is longer than 1 MB") }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw ControlError.bad("request is not a JSON object")
        }
        guard let method = object["method"] as? String, !method.isEmpty else {
            throw ControlError.bad("request has no method")
        }
        let params = object["params"] ?? [String: Any]()
        guard let params = params as? [String: Any] else { throw ControlError.bad("params must be an object") }
        // JSONSerialization reads 1 and 1.0 alike; ids are small integers.
        var request = ControlRequest(id: (object["id"] as? NSNumber)?.intValue ?? 0, method: method, params: params)
        request.agent = (object["agent"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(100)) }
        return request
    }

    package init(id: Int, method: String, params: [String: Any]) {
        self.id = id; self.method = method; self.params = params
    }

    package func string(_ key: String) -> String? { params[key] as? String }
    package func bool(_ key: String) -> Bool { (params[key] as? Bool) ?? ((params[key] as? String) == "true") }
    /// A number within `range`, or nil when absent or not a number. NaN counts as absent
    /// and infinities clamp, so no value an agent sends can trap a conversion to `Int`.
    package func number(_ key: String, in range: ClosedRange<Double>) -> Double? {
        guard let n = (params[key] as? NSNumber)?.doubleValue ?? (params[key] as? String).flatMap(Double.init),
              !n.isNaN else { return nil }
        return Swift.min(Swift.max(n, range.lowerBound), range.upperBound)
    }
    package func integer(_ key: String, in range: ClosedRange<Int>) -> Int? {
        // Double(Int.max) rounds up to 2^63, which no Int holds: stay within doubles' exact integers.
        number(key, in: Double(range.lowerBound)...Swift.min(Double(range.upperBound), 9e15)).map { Int($0) }
    }
    package func require(_ key: String) throws -> String {
        guard let value = string(key), !value.isEmpty else { throw ControlError.bad("missing parameter \(key)") }
        return value
    }
}

package enum ControlReply {
    /// One line, newline included. A result that is not valid JSON becomes its description.
    /// `tab` names the tab a `--tab SITE` picked; `note` says an agent's own tab is another one now.
    package static func line(id: Int, result: Any?, tab: String? = nil, note: String? = nil) -> Data {
        var object: [String: Any] = ["id": id, "result": result ?? NSNull()]
        if let tab { object["tab"] = tab }
        if let note { object["note"] = note }
        return encode(object)
    }

    package static func line(id: Int, error: ControlError, note: String? = nil) -> Data {
        var object: [String: Any] = ["code": error.code, "message": error.message]
        if let snapshot = error.snapshot { object["snapshot"] = snapshot }
        var reply: [String: Any] = ["id": id, "error": object]
        if let note { reply["note"] = note }
        return encode(reply)
    }

    private static func encode(_ object: [String: Any]) -> Data {
        // A page title cut mid-emoji holds a lone UTF-16 surrogate, which JSONSerialization
        // refuses: write it as U+FFFD rather than lose the whole answer.
        let object = JSONSerialization.isValidJSONObject(object) ? object : wellFormed(object) as? [String: Any] ?? object
        let safe = JSONSerialization.isValidJSONObject(object) ? object
            : ["id": object["id"] ?? 0, "result": String(describing: object["result"] ?? "")]
        var data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    private static func wellFormed(_ value: Any) -> Any {
        switch value {
        case let text as String: return String(decoding: Array(text.utf8), as: UTF8.self)
        case let object as [String: Any]: return object.mapValues { wellFormed($0) }
        case let list as [Any]: return list.map { wellFormed($0) }
        default: return value
        }
    }
}

/// How a page command names an element: `@e3` (a ref from the last snapshot), `text=…`,
/// `role=button[name="…"]`, `xpath=…`, or anything else as CSS.
package enum ControlSelector: Equatable {
    case ref(Int)
    case css(String)
    case text(String)
    case role(String, name: String?)
    case xpath(String)

    package static func parse(_ raw: String) throws -> ControlSelector {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { throw ControlError.bad("empty selector") }
        // As a snapshot prints it, or without its @: `[ref=e3]`, `ref=e3`, `e3`.
        if let bare = s.wholeMatch(of: /\[?ref=e([0-9]+)\]?|e([0-9]+)/), let n = (bare.1 ?? bare.2).flatMap({ Int($0) }), n > 0 { return .ref(n) }
        if let odd = [":has-text(", ":text(", ":text-is(", ":contains(", ">> ", "nth=", "getBy"].first(where: s.contains) {
            throw ControlError.bad("\(odd) isn't CSS; use text=…, role=button[name=\"…\"], or a ref (@e3) from `vane browse snapshot -i`")
        }
        if s.hasPrefix("@") {
            let body = s.dropFirst()
            guard body.first == "e", let n = Int(body.dropFirst()), n > 0 else {
                throw ControlError.bad("bad ref \(s): refs look like @e3")
            }
            return .ref(n)
        }
        if s.hasPrefix("text=") { return .text(unquote(String(s.dropFirst(5)))) }
        if s.hasPrefix("xpath=") { return .xpath(String(s.dropFirst(6))) }
        if s.hasPrefix("role=") {
            let body = s.dropFirst(5)
            guard let open = body.firstIndex(of: "[") else { return .role(String(body), name: nil) }
            let role = String(body[..<open])
            let attr = body[body.index(after: open)...]
            guard attr.hasPrefix("name="), attr.hasSuffix("]"), !role.isEmpty else {
                throw ControlError.bad("bad role selector \(s): use role=button[name=\"Save\"]")
            }
            return .role(role, name: unquote(String(attr.dropFirst(5).dropLast())))
        }
        return .css(s)
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, let first = s.first, first == s.last, first == "\"" || first == "'" else { return s }
        return String(s.dropFirst().dropLast())
    }
}

/// Snapshot refs for one tab. The page's own script numbers elements (`key`) per document;
/// this hands out the short `eN` names agents type. A ref keeps its number across snapshots
/// of the same document and is gone once the document is: a stale ref is an error that
/// tells the agent to snapshot again, never a click on whatever now sits at that number.
/// A new document's refs carry on counting, so no old ref ever names one of its elements,
/// even after an action has printed the new page's snapshot.
package struct ControlRefs {
    package private(set) var document: String?
    private var byKey: [Int: Int] = [:]
    private var byRef: [Int: Int] = [:]
    private var next = 1

    package init() {}

    /// Names `keys` in `document`, reusing numbers already given out for it.
    package mutating func assign(document: String, keys: [Int]) -> [Int] {
        if document != self.document { byKey = [:]; byRef = [:]; self.document = document }
        return keys.map { key in
            if let ref = byKey[key] { return ref }
            let ref = next
            next += 1
            byKey[key] = ref
            byRef[ref] = key
            return ref
        }
    }

    /// The page key behind `ref`, in the document it was given out for.
    package func resolve(_ ref: Int) throws -> (document: String, key: Int) {
        guard let document, let key = byRef[ref] else {
            throw ControlError("stale_ref", "@e\(ref) is not from the current snapshot; run `vane browse snapshot` again")
        }
        return (document, key)
    }
}

/// What an action changed among a tab's interactive elements: `+` added, `~` changed,
/// `-` … `(gone)` removed, compared by the page's element key, which is stable within a document.
/// `line` is the snapshot's line without its indent, so a password field's value, which
/// the snapshot never reads, never shows here either.
package enum ControlChanges {
    package struct Row: Equatable {
        package let key: Int
        package let line: String
        /// What is compared: the line without what depends on other elements ("in" which part it is).
        package let bare: String
        package init(key: Int, line: String, bare: String? = nil) { self.key = key; self.line = line; self.bare = bare ?? line }
    }

    package enum Kind: String { case added, changed, removed }

    package struct Change: Equatable {
        package let kind: Kind
        package let row: Row

        /// `+ - button "Save" [ref=e9]`, `~ textbox "Email" value="a" [ref=e5]`, `- link "Old" [ref=e3] (gone)`.
        package var text: String {
            let bare = row.line.hasPrefix("- ") ? String(row.line.dropFirst(2)) : row.line
            switch kind {
            case .added: return "+ " + row.line
            case .changed: return "~ " + bare
            case .removed: return "- " + bare + " (gone)"   // a dash alone reads as one more list item
            }
        }
    }

    /// In page order: what is there now, then what went. `partial`: a page too big to list whole,
    /// where a row missing from one look or the other says nothing.
    package static func diff(before: [Row], after: [Row], partial: Bool = false) -> [Change] {
        let old = Dictionary(before.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Set(after.map(\.key))
        var changes: [Change] = []
        for row in after {
            if let was = old[row.key] {
                if was.bare != row.bare { changes.append(Change(kind: .changed, row: row)) }
            } else if !partial {
                changes.append(Change(kind: .added, row: row))
            }
        }
        if partial { return changes }
        changes += before.filter { !now.contains($0.key) }.map { Change(kind: .removed, row: $0) }
        return changes
    }

    /// More changes than a viewport snapshot holds (a SPA's route change lists every element
    /// twice) print as the page instead, as does a new url in the same document.
    package static func printsPage(_ changes: [Change], urlChanged: Bool) -> Bool {
        urlChanged || changes.count > ControlSnapshot.viewportLimit
    }

    /// `changes:` and one line each, or `ok (no changes)`. `news`: what else is there now, a line each.
    package static func text(_ changes: [Change], news: [String] = [], partial: Bool = false) -> String {
        changes.isEmpty && news.isEmpty ? partial ? "ok (this page is too big to compare whole; what was compared didn't change)" : "ok (no changes)"
            : (["changes:"] + changes.map(\.text) + news.map { "+ " + $0 }).joined(separator: "\n")
    }
}

/// Keeps interactive snapshots short, since agents pay for every line they read.
package enum ControlSnapshot {
    /// A big page prints only what is on screen; a smaller one prints everything.
    package static let viewportLimit = 40

    /// A link as snapshot lines show it: the path on the page's own origin, else host and
    /// path, cut at 60 characters. `--urls` prints them whole.
    package static func shortURL(_ link: String, page: URL?) -> String {
        guard let url = URL(string: link), let host = url.host() else { return cut(link) }
        var path = url.path(percentEncoded: true)
        if path.isEmpty { path = "/" }
        if let query = url.query(percentEncoded: true) { path += "?" + query }
        if let fragment = url.fragment(percentEncoded: true) { path += "#" + fragment }
        let same = page?.scheme == url.scheme && page?.host() == host && page?.port == url.port
        return cut(same ? path : host + (url.port.map { ":\($0)" } ?? "") + (path == "/" ? "" : path))
    }

    private static func cut(_ text: String) -> String { text.count > 60 ? text.prefix(59) + "…" : text }

    /// A link as a snapshot line may print it, or nil for one it leaves out. A link's url
    /// is page-written and printed unquoted, so nothing in it may look like more of the
    /// line: spaces, quotes and brackets are percent-encoded, so no `[ref=eN]` can be
    /// forged. javascript: links print no url at all, and data: links only their scheme.
    package static func safeURL(_ link: String) -> String? {
        let scheme = link.prefix { $0 != ":" }.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if scheme == "javascript" { return nil }
        if scheme == "data" { return "data:…" }
        var out = ""
        for scalar in link.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || "[]\"<>`".unicodeScalars.contains(scalar) {
                out += String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.isEmpty ? nil : out
    }

    /// Which rows to print, given where each sits (-1 above the viewport, 0 in it, 1 below):
    /// all of them up to `viewportLimit`, else only those on screen, with counts of the rest.
    package static func trim(_ at: [Int]) -> (keep: [Int], above: Int, below: Int) {
        guard at.count > viewportLimit else { return (Array(at.indices), 0, 0) }
        return (at.indices.filter { at[$0] == 0 }, at.filter { $0 < 0 }.count, at.filter { $0 > 0 }.count)
    }
}

/// `--tab github.com`: a tab by site, for agents that know the site, not the id.
/// A command that acts takes only a tab whose host is the site or one of its subdomains
/// (`www.` aside), and refuses when more than one tab has it: a click must never land in a
/// look-alike tab. A read also takes text anywhere in the host, then in the title, and
/// picks the active tab, then the one used most recently; the reply names the tab it read.
package enum ControlTabMatch {
    package struct Candidate {
        package let label: String
        package let host: String
        package let title: String
        package let active: Bool
        package let lastActive: Date
        package init(label: String, host: String, title: String, active: Bool, lastActive: Date) {
            self.label = label; self.host = host; self.title = title; self.active = active; self.lastActive = lastActive
        }
    }

    /// The index of the match (`exact` for commands that act), or an error naming a few tabs to pick from.
    package static func pick(_ query: String, from tabs: [Candidate], exact: Bool = false) throws -> Int {
        func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        func describe(_ list: some Collection<Candidate>) -> String {
            list.prefix(5).map { "\($0.label) \($0.host.isEmpty ? $0.title : $0.host)" }.joined(separator: ", ")
                + (list.count > 5 ? ", …" : "")
        }
        let want = query.lowercased()
        if exact {
            let site = bare(want)
            // `com` would match every .com tab: an acting command names a site, not a suffix.
            guard site.contains(".") || site == "localhost" else {
                throw ControlError("no_tab", "--tab \(query) is too loose for a command that acts; "
                    + "name the site (github.com) or pass the tab's id")
            }
            let matches = tabs.indices.filter { let host = bare(tabs[$0].host.lowercased()); return host == site || host.hasSuffix("." + site) }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 {
                throw ControlError("ambiguous_tab", "--tab \(query) matches \(matches.count) tabs (\(describe(matches.map { tabs[$0] }))); "
                    + "pass the tab's id")
            }
            throw ControlError("no_tab", "no tab's site is \(query); commands that act take a site's host, e.g. github.com, or a tab id"
                + (tabs.isEmpty ? "" : "; tabs: " + describe(tabs)) + "; `vane tabs` lists them")
        }
        var matches = tabs.indices.filter { tabs[$0].host.lowercased().contains(want) }
        if matches.isEmpty { matches = tabs.indices.filter { TextMatch.fold(tabs[$0].title).contains(TextMatch.fold(query)) } }
        guard let best = matches.max(by: { a, b in
            tabs[a].active != tabs[b].active ? !tabs[a].active : tabs[a].lastActive < tabs[b].lastActive
        }) else {
            throw ControlError("no_tab", "no tab \(query): no tab's site or title has it"
                + (tabs.isEmpty ? "" : "; tabs: " + describe(tabs)) + "; `vane tabs` lists them")
        }
        return best
    }
}

/// Files passed with a request as open descriptors over the socket (`SCM_RIGHTS`), so the
/// sandboxed app reads what the agent's shell can, at any size, without a path. The client
/// builds the same control message in `CLI.rights`.
package enum ControlFiles {
    /// The most files one request may carry.
    package static let limit = 16
    /// Room for far more than `limit`: XNU installs every descriptor a message carries
    /// before it checks whether the buffer holds them, so a buffer cut short (`MSG_CTRUNC`)
    /// leaves descriptors open that nothing can name. A sender's control data is capped at
    /// 2 KB (`MCLBYTES`), so 4 KB always holds all of it.
    package static let controlSize = 4096
    static let header = (MemoryLayout<cmsghdr>.size + 3) & ~3

    /// One `recvmsg` into `data`: the byte count (as `recvmsg` returns it), every descriptor
    /// that arrived, and whether the kernel had to cut the control data. On a cut message
    /// the caller closes what came and drops the connection.
    package static func receive(_ fd: Int32, into data: UnsafeMutableRawBufferPointer) -> (count: Int, fds: [Int32], truncated: Bool) {
        var control = [UInt8](repeating: 0, count: controlSize)
        return control.withUnsafeMutableBytes { control in
            var vector = iovec(iov_base: data.baseAddress, iov_len: data.count)
            return withUnsafeMutablePointer(to: &vector) { vector in
                var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                                     msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                let count = recvmsg(fd, &message, 0)
                guard count >= 0 else { return (count, [], false) }
                return (count, descriptors(in: UnsafeRawBufferPointer(control), length: Int(message.msg_controllen)),
                        message.msg_flags & MSG_CTRUNC != 0)
            }
        }
    }

    /// The descriptors in a received control buffer of `length` bytes, including those of a
    /// message the kernel cut short, so every one that arrived can be closed. Pure, so tests reach it.
    package static func descriptors(in control: UnsafeRawBufferPointer, length: Int) -> [Int32] {
        var out: [Int32] = [], offset = 0
        let end = min(length, control.count)
        while offset + MemoryLayout<cmsghdr>.size <= end {
            let header = control.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
            let size = Int(header.cmsg_len)
            guard size >= Self.header else { break }
            if header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS {
                for at in stride(from: offset + Self.header, to: min(offset + size, end) - 3, by: 4) {
                    out.append(control.loadUnaligned(fromByteOffset: at, as: Int32.self))
                }
            }
            offset += (size + 3) & ~3
        }
        return out
    }
}
