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
    package func number(_ key: String) -> Double? {
        (params[key] as? NSNumber)?.doubleValue ?? (params[key] as? String).flatMap(Double.init)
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

/// Who may talk to the socket: only a process running as the same user as Vane.
package enum ControlPeer {
    package static func allowed(uid: uid_t, ours: uid_t = getuid()) -> Bool { uid == ours }

    /// The connecting process's uid, or nil when the kernel won't say.
    package static func uid(of socket: Int32) -> uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(socket, &uid, &gid) == 0 ? uid : nil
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
package struct ControlRefs {
    package private(set) var document: String?
    private var byKey: [Int: Int] = [:]
    private var byRef: [Int: Int] = [:]
    private var next = 1

    package init() {}

    /// Names `keys` in `document`, reusing numbers already given out for it.
    package mutating func assign(document: String, keys: [Int]) -> [Int] {
        if document != self.document { self = ControlRefs(); self.document = document }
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

/// Where the socket lives: in the data directory, beside everything else of that instance.
package enum ControlSocket {
    package static let name = "VaneControl.sock"
}
