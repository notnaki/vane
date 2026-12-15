import AppKit
import SwiftUI
import WebKit
import vane

extension ExtensionHost {
    package func userScriptsAnswer(_ operation: String, _ arguments: [String: Any], for context: WKWebExtensionContext, tab shim: ExtTab?) async throws -> Any {
        guard let path = path(of: context), ExtensionUserScriptsAPI.declared(context.webExtension.manifest),
              ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID) else {
            throw Failure("The user has not allowed this extension's user scripts.")
        }
        var (scripts, worlds) = userScripts.saved(path)
        let given = arguments["scripts"] as? [[String: Any]] ?? []
        func id(_ script: [String: Any]) -> String { script["id"] as? String ?? "" }
        /// Chrome's checks on a script about to be stored.
        func validate(_ script: [String: Any]) throws {
            let name = id(script)
            guard !name.isEmpty else { throw Failure("Script's ID must not be empty.") }
            guard !name.hasPrefix("_") else { throw Failure("Script's ID '\(name)' must not start with '_'.") }
            guard !(script["matches"] as? [String] ?? []).isEmpty else { throw Failure("Script with ID '\(name)' must specify 'matches'.") }
            for key in ["matches", "excludeMatches"] {
                for pattern in script[key] as? [String] ?? [] where ExtensionUserScriptsAPI.patternRegex(pattern) == nil {
                    throw Failure("Script with ID '\(name)' has invalid value for \(key): \(pattern).")
                }
            }
            guard !(script["js"] as? [[String: Any]] ?? []).isEmpty else { throw Failure("Script with ID '\(name)' must specify at least one js source.") }
            if let world = script["world"] as? String, !["MAIN", "USER_SCRIPT"].contains(world) { throw Failure("Invalid world: \(world).") }
            if let at = script["runAt"] as? String, !["document_start", "document_end", "document_idle"].contains(at) { throw Failure("Invalid runAt: \(at).") }
        }
        // What getScripts shows: a file source by its name, not the code read for it.
        func shown(_ script: [String: Any]) -> [String: Any] {
            var copy = script
            copy["js"] = (script["js"] as? [[String: Any]] ?? []).map { $0["file"] != nil ? ["file": $0["file"]!] : $0 }
            return copy
        }
        let filter = (arguments["ids"] as? [String]).map(Set.init)
        switch operation {
        case "register":
            var seen = Set(scripts.map(id))
            for script in given {
                try validate(script)
                guard seen.insert(id(script)).inserted else { throw Failure("Duplicate script ID '\(id(script))'") }
            }
            try userScripts.save(path, scripts: scripts + given, worlds: worlds)
        case "update":
            for script in given {
                guard let at = scripts.firstIndex(where: { id($0) == id(script) }) else {
                    throw Failure("Script with ID '\(id(script))' does not exist or is not fully registered")
                }
                let merged = scripts[at].merging(script) { $1 }
                try validate(merged)
                scripts[at] = merged
            }
            try userScripts.save(path, scripts: scripts, worlds: worlds)
        case "get":
            return scripts.filter { filter?.contains(id($0)) ?? true }.map(shown)
        case "unregister":
            if let filter, let missing = filter.first(where: { name in !scripts.contains { id($0) == name } }) {
                throw Failure("Nonexistent script ID '\(missing)'")
            }
            try userScripts.save(path, scripts: scripts.filter { !(filter?.contains(id($0)) ?? true) }, worlds: worlds)
        case "configureWorld":
            guard arguments["messaging"] as? Bool != true else {
                throw Failure("Vane cannot carry messages between a user script world and its extension.")
            }
            let worldID = arguments["worldId"] as? String
            if let worldID, worldID.hasPrefix("_") { throw Failure("World IDs beginning with '_' are reserved.") }
            var world: [String: Any] = ["messaging": false]
            if let worldID { world["worldId"] = worldID }
            if let csp = arguments["csp"] as? String { world["csp"] = csp }
            worlds = worlds.filter { $0["worldId"] as? String != worldID } + [world]
            try userScripts.save(path, scripts: scripts, worlds: worlds)
        case "worlds":
            return worlds
        case "resetWorld":
            let worldID = arguments["worldId"] as? String
            try userScripts.save(path, scripts: scripts, worlds: worlds.filter { $0["worldId"] as? String != worldID })
        case "execute":
            guard arguments["allFrames"] as? Bool != true, (arguments["frameIds"] as? [Int] ?? [0]) == [0],
                  arguments["documentIds"] == nil else {
                throw Failure("Vane runs user scripts on demand in a tab's top frame only.")
            }
            guard let tab = shim?.tab, shim?.store?.profileID == profileID, let web = tab.existingWeb, let url = web.url else {
                throw Failure("No tab with that id.")
            }
            guard context.hasAccess(to: url) else {
                throw Failure("Cannot access contents of url \"\(url.absoluteString)\". Extension manifest must request permission to access this host.")
            }
            let world = ExtensionUserScripts.world(runtimeID: context.uniqueIdentifier, script: arguments)
            // The page may navigate between the check above and the script running: each source
            // runs only in a document of the origin that was checked. A source that does not
            // parse could close the guard's block, so it never runs.
            // The origin is worked out here: in the MAIN world the page owns `URL`, but not
            // `location`, which is unforgeable.
            let origin = String(decoding: try JSONSerialization.data(withJSONObject: ExtensionUserScriptsAPI.origin(of: url), options: .fragmentsAllowed), as: UTF8.self)
            var result: [String: Any] = ["frameId": 0]
            for source in arguments["js"] as? [[String: Any]] ?? [] {
                do {
                    let code = source["code"] as? String ?? ""
                    guard ExtensionUserScriptsAPI.parses(code) else { throw Failure("The script has a syntax error.") }
                    let guarded = "if (location.origin !== \(origin)) throw new Error('The tab navigated away.');\nelse {\n\(code)\n}"
                    let value = try await web.evaluateJavaScript(guarded, in: nil, contentWorld: world)
                    result["result"] = value.flatMap { JSONSerialization.isValidJSONObject([$0]) ? $0 : nil } ?? NSNull()
                } catch {
                    result["error"] = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                    break
                }
            }
            return [result]
        default:
            throw Failure("Vane does not answer userScripts.\(operation).")
        }
        return NSNull()
    }
}

/// Chrome 138's "Allow User Scripts" switch, on the details of an extension that asks for them.
package struct ExtensionUserScriptsOption: View {
    @ObservedObject var host: ExtensionHost
    let entry: ExtensionHost.Entry
    package init(host: ExtensionHost, entry: ExtensionHost.Entry) { self.host = host; self.entry = entry }

    package var body: some View {
        if host.acceptedManifest(of: entry.path).map(ExtensionUserScriptsAPI.declared) == true {
            VStack(alignment: .leading, spacing: 9) {
                Text("User Scripts").font(.headline)
                Toggle("Allow User Scripts", isOn: Binding(
                    get: { ExtensionUserScriptsAPI.isAllowed(path: entry.path, profileID: host.profileID) },
                    set: { host.setUserScriptsAllowed($0, for: entry.path) }))
                    .toggleStyle(.switch).controlSize(.small).fixedSize()
                    .disabled(entry.busy)
                Text("It can run code it was not reviewed with on sites it can access. Turning this on or off restarts it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
