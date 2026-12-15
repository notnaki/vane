import AppKit
import JavaScriptCore
import SwiftUI
import WebKit

/// `chrome.userScripts` for system WebKit, which has none: the extension's registered
/// scripts become `WKUserScript`s on every tab of the profile, in a content world of the
/// extension's own (`USER_SCRIPT`, one per `worldId`) or the page's (`MAIN`). As in Chrome
/// 138, the user turns it on per extension ("Allow User Scripts" on the Extensions page);
/// until then the namespace is not there. A script runs only where its patterns and globs
/// match and the extension has been granted the site.
// ponytail: no messaging from a user script world (`configureWorld({messaging: true})` fails)
// and a world's `csp` is kept but not applied: WebKit has no per-world policy. `execute`
// runs in the top frame only and does not wait for a returned promise.
@MainActor package enum ExtensionUserScriptsAPI {
    nonisolated static let permission = "userScripts"
    package nonisolated static let flag = "globalThis[Symbol.for('vane.userScripts')] = true;"
    private nonisolated static let allowedKey = "extensionUserScriptsAllowed"
    package nonisolated static let storeKey = "extensionUserScripts"

    /// Pages share one user content controller, so the flag goes by the page's extension host.
    nonisolated static func pageFlag(hosts: Set<String>) -> String {
        let list = (try? JSONSerialization.data(withJSONObject: hosts.sorted())).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return "if (\(list).includes(location.host)) " + flag
    }

    /// Either list may hold it: Chrome's toggle shows for both.
    nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        manifest["manifest_version"] as? Int == 3
            && ((manifest["permissions"] as? [String] ?? []) + (manifest["optional_permissions"] as? [String] ?? [])).contains(permission)
    }

    nonisolated static func isAllowed(path: String, profileID: UUID) -> Bool {
        UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(allowedKey, profileID))?.contains(path) == true
    }

    static func setAllowed(_ allowed: Bool, path: String, profileID: UUID) {
        let key = ProfileManager.defaultsKey(allowedKey, profileID)
        var paths = Set(UserDefaults.vane.stringArray(forKey: key) ?? [])
        if allowed { paths.insert(path) } else { paths.remove(path) }
        UserDefaults.vane.set(paths.sorted(), forKey: key)
    }

    /// A removed extension's switch and scripts go with it.
    nonisolated static func forget(path: String, profileID: UUID) {
        let key = ProfileManager.defaultsKey(allowedKey, profileID)
        UserDefaults.vane.set((UserDefaults.vane.stringArray(forKey: key) ?? []).filter { $0 != path }, forKey: key)
        let store = ProfileManager.defaultsKey(storeKey, profileID)
        var saved = UserDefaults.vane.dictionary(forKey: store) ?? [:]
        saved[path] = nil
        UserDefaults.vane.set(saved, forKey: store)
    }

    /// A match pattern as a regular expression over a URL without its fragment; nil if invalid.
    nonisolated static func patternRegex(_ pattern: String) -> String? {
        if pattern == "<all_urls>" { return "^(https?|wss?|ftp|file)://" }
        guard let range = pattern.range(of: "://") else { return nil }
        let scheme = String(pattern[..<range.lowerBound]), rest = pattern[range.upperBound...]
        guard ["*", "http", "https", "ws", "wss", "ftp", "file"].contains(scheme), let slash = rest.firstIndex(of: "/") else { return nil }
        let host = String(rest[..<slash]).lowercased(), path = String(rest[slash...])
        let escape = NSRegularExpression.escapedPattern(for:)
        let hostRegex: String
        if scheme == "file" {
            guard host.isEmpty else { return nil }
            hostRegex = ""
        } else if host == "*" {
            hostRegex = "[^/]+"
        } else {
            guard !host.isEmpty, !host.dropFirst().contains("*"), !host.hasPrefix("*") || host.hasPrefix("*.") else { return nil }
            hostRegex = (host.hasPrefix("*.") ? "([^/:]+\\.)?" + escape(String(host.dropFirst(2))) : escape(host)) + "(:\\d+)?"
        }
        let pathRegex = path.split(separator: "*", omittingEmptySubsequences: false).map { escape(String($0)) }.joined(separator: ".*")
        return "^" + (scheme == "*" ? "https?" : scheme) + "://" + hostRegex + pathRegex + "$"
    }

    /// A glob (`*` any run, `?` one character) over the whole URL.
    nonisolated static func globRegex(_ glob: String) -> String {
        "^" + glob.map { $0 == "*" ? ".*" : $0 == "?" ? "." : NSRegularExpression.escapedPattern(for: String($0)) }.joined() + "$"
    }

    /// `url`'s origin as `location.origin` spells it: scheme, lowercased host and a non-default port.
    /// Anything without a host is the opaque "null", which no page's `location.origin` equals by accident.
    nonisolated static func origin(of url: URL) -> String {
        // WebKit's `location.origin` for any file page. File access is all-or-nothing, as in
        // Chrome, so the check can't tell one file page from another and needn't.
        if url.scheme?.lowercased() == "file" { return "file://" }
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return "null" }
        let defaultPort = ["http": 80, "https": 443, "ws": 80, "wss": 443][scheme]
        let shown = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(shown)" + (url.port.map { $0 == defaultPort ? "" : ":\($0)" } ?? "")
    }

    /// Whether `code` is a whole script on its own. One that is not could close the guard's
    /// block below and run on sites the extension was never granted.
    nonisolated static func parses(_ code: String) -> Bool {
        guard let context = JSContext() else { return false }
        let script = JSStringCreateWithCFString(code as CFString)
        defer { JSStringRelease(script) }
        return JSCheckScriptSyntax(context.jsGlobalContextRef, script, nil, 1, nil)
    }

    /// One registered script's source, run only where Chrome would run it. `allowed`: the
    /// extension's granted sites, as regular expressions; `denied`: the sites the user turned
    /// it off for, which win over a broader grant. A script that does not parse never runs:
    /// in Chrome it would only throw its syntax error.
    // ponytail: parsed again on every `apply`; cache by source if large scripts make that slow.
    nonisolated static func source(_ script: [String: Any], allowed: [String], denied: [String] = []) -> String? {
        guard let guarded = guarded(script, allowed: allowed, denied: denied) else { return nil }
        let (test, code) = guarded
        // A block, not a function: the script's own `var`s and functions stay global to its world.
        return "if (\(test)) {\n\(code)\n}"
    }

    /// `source` for a `MAIN`-world script that runs at document end, when the page's own
    /// scripts have already run in the same realm: they could replace `Array.prototype.some`,
    /// `RegExp.prototype.test` or `String.prototype.split`, or shadow `RegExp` with a global
    /// `let`, and talk the guard into running the script on a site it was never granted. So
    /// `decide` runs at document start, before any page script, with untouched built-ins, and
    /// declares a top-level `const` named `name` holding `value` where the script matches and
    /// `""` elsewhere; `run` compares it with `===`. A top-level `const` lives in the realm's
    /// global lexical scope, not on `window`: no reflection lists it, a page cannot redeclare
    /// it, and a `window` property of the same name is shadowed. `name` and `value` are random
    /// per script and per install (`ExtensionUserScripts.apply`), so the page never sees
    /// either, and one script's pair would say nothing about another's or a later install's.
    /// Where `decide` did not run, `run` throws a `ReferenceError` and the script does not run.
    /// What is not guaranteed: a page that learned a pair some other way could declare that
    /// `const` itself on a page the script does not match, before the next install changes it.
    /// As in Chrome, the match is the URL the document started with.
    nonisolated static func deferred(_ script: [String: Any], allowed: [String], denied: [String] = [],
                                     name: String, value: String) -> (decide: String, run: String)? {
        guard name.first.map({ $0.isLetter || $0 == "_" }) == true,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
              let guarded = guarded(script, allowed: allowed, denied: denied),
              let quoted = try? JSONSerialization.data(withJSONObject: [value]) else { return nil }
        let (test, code) = guarded
        let literal = String(decoding: quoted, as: UTF8.self).dropFirst().dropLast() // `"value"`
        // `run` uses no call or prototype: only an identifier, a string literal and `===`.
        return ("const \(name) = (\(test)) ? \(literal) : \"\";",
                "if (\(name) === \(literal)) {\n\(code)\n}")
    }

    /// A fresh random `name` and `value` for `deferred`.
    nonisolated static func secret() -> (name: String, value: String) {
        ("__vane_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), UUID().uuidString)
    }

    /// The guard expression and the joined code, or nil when nothing should run.
    private nonisolated static func guarded(_ script: [String: Any], allowed: [String], denied: [String]) -> (String, String)? {
        let code = (script["js"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        guard !code.isEmpty, !allowed.isEmpty, code.allSatisfy(parses) else { return nil }
        func json(_ items: [String]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: items)) ?? Data("[]".utf8), as: UTF8.self)
        }
        func list(_ key: String, _ regex: (String) -> String?) -> String { json((script[key] as? [String] ?? []).compactMap(regex)) }
        let rules = [list("matches", patternRegex), list("excludeMatches", patternRegex), list("includeGlobs", globRegex),
                     list("excludeGlobs", globRegex), json(allowed), json(denied)]
        let test = """
            (([matches, excluded, included, excludedGlobs, allowed, denied]) => {
              const url = location.href.split('#')[0], any = list => list.some(pattern => new RegExp(pattern).test(url));
              return any(matches) && !any(excluded) && (!included.length || any(included)) && !any(excludedGlobs) && any(allowed) && !any(denied);
            })([\(rules.joined(separator: ", "))])
            """
        return (test, code.joined(separator: "\n;\n"))
    }

    /// The extension's live granted and denied sites, as regular expressions for `source`.
    /// A site the user turned the extension off for stays denied under a broader grant.
    static func sites(of context: WKWebExtensionContext) -> (allowed: [String], denied: [String]) {
        func live(_ patterns: [WKWebExtension.MatchPattern: Date]) -> [String] {
            patterns.filter { $0.value > .now }.keys.compactMap { patternRegex($0.string) }
        }
        return (live(context.grantedPermissionMatchPatterns), live(context.deniedPermissionMatchPatterns))
    }

    /// Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `declared` and `define`.
    package nonisolated static let script = #"""
        if (globalThis[Symbol.for('vane.userScripts')] === true && declared.has('userScripts')) {
          const call = (op, args = {}, tabId) => ask('userScripts.' + op, args, tabId);
          // A file is read here, from the extension's own package, which the host cannot reach.
          const sources = list => Promise.all([list ?? []].flat().map(async source => {
            if (typeof source?.code === 'string' && source.file === undefined) return {code: source.code};
            if (typeof source?.file === 'string' && source.code === undefined) {
              const response = await fetch(api.runtime.getURL(source.file)).catch(() => null);
              if (!response?.ok) throw new Error("Could not load file: '" + source.file + "'.");
              return {file: source.file, code: await response.text()};
            }
            throw new Error("Exactly one of 'code' or 'file' must be specified.");
          }));
          const prepare = scripts => Promise.all([scripts ?? []].flat().map(async script =>
            script?.js === undefined ? {...script} : {...script, js: await sources(script.js)}));
          const done = promise => promise.then(() => {});
          const ids = filter => Array.isArray(filter?.ids) ? {ids: filter.ids.map(String)} : {};
          define(api, 'userScripts', Object.freeze({
            ExecutionWorld: Object.freeze({MAIN: 'MAIN', USER_SCRIPT: 'USER_SCRIPT'}),
            register: (scripts, callback) => answer(done(prepare(scripts).then(scripts => call('register', {scripts}))), callback),
            update: (scripts, callback) => answer(done(prepare(scripts).then(scripts => call('update', {scripts}))), callback),
            getScripts(filter, callback) {
              if (typeof filter === 'function') [filter, callback] = [undefined, filter];
              return answer(call('get', ids(filter)), callback);
            },
            unregister(filter, callback) {
              if (typeof filter === 'function') [filter, callback] = [undefined, filter];
              return answer(done(call('unregister', ids(filter))), callback);
            },
            execute: (injection, callback) => answer((async () => {
              const target = injection?.target ?? {};
              if (!Number.isInteger(target.tabId)) throw new Error('A target tabId is required.');
              const js = await sources(injection.js);
              return call('execute', {js, world: injection.world ?? 'USER_SCRIPT', worldId: injection.worldId,
                                      allFrames: target.allFrames === true, frameIds: target.frameIds, documentIds: target.documentIds}, target.tabId);
            })(), callback),
            configureWorld: (properties, callback) => answer(done(call('configureWorld', {...properties})), callback),
            getWorldConfigurations: callback => answer(call('worlds'), callback),
            resetWorldConfiguration(worldId, callback) {
              if (typeof worldId === 'function') [worldId, callback] = [undefined, worldId];
              return answer(done(call('resetWorld', worldId === undefined ? {} : {worldId: String(worldId)})), callback);
            }
          }));
        }
        """#
}

/// One profile's registered user scripts and world settings, by installation, and the
/// `WKUserScript`s they make on its tabs.
@MainActor final class ExtensionUserScripts {
    private let profileID: UUID
    private var installed: [WKUserScript] = []
    private var signature = ""

    init(profileID: UUID) { self.profileID = profileID }

    private var storeKey: String { ProfileManager.defaultsKey(ExtensionUserScriptsAPI.storeKey, profileID) }

    /// `{scripts: [...], worlds: [...]}` as saved for an installation.
    func saved(_ path: String) -> (scripts: [[String: Any]], worlds: [[String: Any]]) {
        guard let data = UserDefaults.vane.dictionary(forKey: storeKey)?[path] as? Data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], []) }
        return (object["scripts"] as? [[String: Any]] ?? [], object["worlds"] as? [[String: Any]] ?? [])
    }

    func save(_ path: String, scripts: [[String: Any]], worlds: [[String: Any]]) throws {
        var all = UserDefaults.vane.dictionary(forKey: storeKey) ?? [:]
        all[path] = try JSONSerialization.data(withJSONObject: ["scripts": scripts, "worlds": worlds], options: [.sortedKeys])
        UserDefaults.vane.set(all, forKey: storeKey)
        apply()
    }

    static func world(runtimeID: String, script: [String: Any]) -> WKContentWorld {
        guard script["world"] as? String != "MAIN" else { return .page }
        let id = (script["worldId"] as? String).map { "." + $0 } ?? ""
        return .world(name: "vane.userScripts." + runtimeID + id)
    }

    /// Every controller `install(on:)` saw, whether its page is in a tab, a stashed Space or
    /// a prepared first page, so a revoked script leaves all of them.
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()

    /// The scripts of every running extension the user allowed, on every tab's controller.
    /// New pages get them; a page already loaded keeps what it had, as in Chrome.
    // ponytail: added after the blocker's scriptlets on an existing tab, before them on a new one.
    func apply() {
        let host = ExtensionHost.host(for: profileID)
        // Built only after the signature changes, so `deferred` secrets are fresh per install
        // while an unchanged set of scripts is not reinstalled.
        var makers: [() -> [WKUserScript]] = [], keys: [String] = []
        for (path, context) in host.loaded where ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID)
            && ExtensionUserScriptsAPI.declared(context.webExtension.manifest) && !host.isSafari(context) {
            let sites = ExtensionUserScriptsAPI.sites(of: context)
            for script in saved(path).scripts {
                let start = script["runAt"] as? String == "document_start", all = script["allFrames"] as? Bool == true
                let world = Self.world(runtimeID: context.uniqueIdentifier, script: script)
                guard let source = ExtensionUserScriptsAPI.source(script, allowed: sites.allowed, denied: sites.denied)
                else { continue }
                keys.append("\(start)\(all)\(world.name ?? "")\(source)")
                if script["world"] as? String == "MAIN", !start {
                    makers.append {
                        let secret = ExtensionUserScriptsAPI.secret()
                        guard let pair = ExtensionUserScriptsAPI.deferred(
                            script, allowed: sites.allowed, denied: sites.denied, name: secret.name, value: secret.value)
                        else { return [] }
                        let (decide, run) = pair
                        return [WKUserScript(source: decide, injectionTime: .atDocumentStart, forMainFrameOnly: !all, in: world),
                                WKUserScript(source: run, injectionTime: .atDocumentEnd, forMainFrameOnly: !all, in: world)]
                    }
                    continue
                }
                makers.append {
                    [WKUserScript(source: source, injectionTime: start ? .atDocumentStart : .atDocumentEnd,
                                  forMainFrameOnly: !all, in: world)]
                }
            }
        }
        let next = keys.joined(separator: "\u{0}")
        guard next != signature else { return }
        signature = next
        let scripts = makers.flatMap { $0() }
        let old = Set(installed.map(ObjectIdentifier.init))
        for controller in controllers.allObjects {
            let others = controller.userScripts.filter { !old.contains(ObjectIdentifier($0)) }
            controller.removeAllUserScripts()
            (others + scripts).forEach(controller.addUserScript)
        }
        installed = scripts
    }

    /// A new tab's controller gets the scripts as they stand.
    func install(on controller: WKUserContentController) {
        controllers.add(controller)
        installed.forEach(controller.addUserScript)
    }
}

extension ExtensionHost {
    /// "Allow User Scripts": the extension restarts so its worker and pages see the change.
    func setUserScriptsAllowed(_ allowed: Bool, for path: String) {
        ExtensionUserScriptsAPI.setAllowed(allowed, path: path, profileID: profileID)
        if let host = loaded.first(where: { $0.path == path })?.context.baseURL.host { markUserScriptPages(host, allowed: allowed) }
        userScripts.apply()
        scheduleWorkerIdentityUpdate()
        objectWillChange.send()
    }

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
