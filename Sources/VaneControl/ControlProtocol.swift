import Foundation

/// The wire format of `VaneControl.sock`: one JSON object per line each way.
/// A request is `{"id":N,"method":"tabs.list","params":{…}}`; a reply carries the same id
/// and either `result` or `error: {code, message}`. Everything here is pure, so the unit
/// tests reach it without a socket or a browser. See docs/CLI.md.
package struct ControlError: Error, Equatable {
    package let code: String
    package let message: String
    package init(_ code: String, _ message: String) { self.code = code; self.message = message }

    package static func bad(_ message: String) -> ControlError { ControlError("bad_request", message) }
    package static func refused(_ message: String) -> ControlError { ControlError("refused", message) }
}

package struct ControlRequest {
    package let id: Int
    package let method: String
    package let params: [String: Any]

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
        return ControlRequest(id: (object["id"] as? NSNumber)?.intValue ?? 0, method: method, params: params)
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
        number(key, in: Double(range.lowerBound)...Double(range.upperBound)).map { Int($0) }
    }
    package func require(_ key: String) throws -> String {
        guard let value = string(key), !value.isEmpty else { throw ControlError.bad("missing parameter \(key)") }
        return value
    }
}

package enum ControlReply {
    /// One line, newline included. A result that is not valid JSON becomes its description.
    package static func line(id: Int, result: Any?) -> Data {
        encode(["id": id, "result": result ?? NSNull()])
    }

    package static func line(id: Int, error: ControlError) -> Data {
        encode(["id": id, "error": ["code": error.code, "message": error.message]])
    }

    private static func encode(_ object: [String: Any]) -> Data {
        let safe = JSONSerialization.isValidJSONObject(object) ? object
            : ["id": object["id"] ?? 0, "result": String(describing: object["result"] ?? "")]
        var data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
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

    /// The ref already given out for `key` in the current document.
    package func ref(for key: Int) -> Int? { byKey[key] }

    /// The page key behind `ref`, in the document it was given out for.
    package func resolve(_ ref: Int) throws -> (document: String, key: Int) {
        guard let document, let key = byRef[ref] else {
            throw ControlError("stale_ref", "@e\(ref) is not from the current snapshot; run `vane browse snapshot` again")
        }
        return (document, key)
    }
}

/// What an action changed among a tab's interactive elements: `+` added, `~` changed,
/// `-` removed, compared by the page's element key, which is stable within a document.
/// `line` is the snapshot's line without its indent, so a password field's value, which
/// the snapshot never reads, never shows here either.
package enum ControlChanges {
    package struct Row: Equatable {
        package let key: Int
        package let line: String
        package init(key: Int, line: String) { self.key = key; self.line = line }
    }

    package enum Kind: String { case added, changed, removed }

    package struct Change: Equatable {
        package let kind: Kind
        package let row: Row

        /// `+ - button "Save" [ref=e9]`, `~ textbox "Email" value="a" [ref=e5]`, `- link "Old" [ref=e3]`.
        package var text: String {
            let bare = row.line.hasPrefix("- ") ? String(row.line.dropFirst(2)) : row.line
            switch kind {
            case .added: return "+ " + row.line
            case .changed: return "~ " + bare
            case .removed: return "- " + bare
            }
        }
    }

    /// In page order: what is there now, then what went.
    package static func diff(before: [Row], after: [Row]) -> [Change] {
        let old = Dictionary(before.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Set(after.map(\.key))
        var changes: [Change] = []
        for row in after {
            if let was = old[row.key] {
                if was.line != row.line { changes.append(Change(kind: .changed, row: row)) }
            } else {
                changes.append(Change(kind: .added, row: row))
            }
        }
        changes += before.filter { !now.contains($0.key) }.map { Change(kind: .removed, row: $0) }
        return changes
    }

    /// `changes:` and one line each, or `ok (no changes)`.
    package static func text(_ changes: [Change]) -> String {
        changes.isEmpty ? "ok (no changes)" : (["changes:"] + changes.map(\.text)).joined(separator: "\n")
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

    /// Which rows to print, given where each sits (-1 above the viewport, 0 in it, 1 below):
    /// all of them up to `viewportLimit`, else only those on screen, with counts of the rest.
    package static func trim(_ at: [Int]) -> (keep: [Int], above: Int, below: Int) {
        guard at.count > viewportLimit else { return (Array(at.indices), 0, 0) }
        return (at.indices.filter { at[$0] == 0 }, at.filter { $0 < 0 }.count, at.filter { $0 > 0 }.count)
    }
}
