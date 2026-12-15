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
    package nonisolated static let permission = "userScripts"
    package nonisolated static let flag = "globalThis[Symbol.for('vane.userScripts')] = true;"
    private nonisolated static let allowedKey = "extensionUserScriptsAllowed"
    package nonisolated static let storeKey = "extensionUserScripts"

    /// Pages share one user content controller, so the flag goes by the page's extension host.
    nonisolated static func pageFlag(hosts: Set<String>) -> String {
        let list = (try? JSONSerialization.data(withJSONObject: hosts.sorted())).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return "if (\(list).includes(location.host)) " + flag
    }

    /// Either list may hold it: Chrome's toggle shows for both.
    package nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        manifest["manifest_version"] as? Int == 3
            && ((manifest["permissions"] as? [String] ?? []) + (manifest["optional_permissions"] as? [String] ?? [])).contains(permission)
    }

    package nonisolated static func isAllowed(path: String, profileID: UUID) -> Bool {
        UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(allowedKey, profileID))?.contains(path) == true
    }

    static func setAllowed(_ allowed: Bool, path: String, profileID: UUID) {
        let key = ProfileManager.defaultsKey(allowedKey, profileID)
        var paths = Set(UserDefaults.vane.stringArray(forKey: key) ?? [])
        if allowed { paths.insert(path) } else { paths.remove(path) }
        UserDefaults.vane.set(paths.sorted(), forKey: key)
    }

    /// A removed extension's switch and scripts go with it.
    package nonisolated static func forget(path: String, profileID: UUID) {
        let key = ProfileManager.defaultsKey(allowedKey, profileID)
        UserDefaults.vane.set((UserDefaults.vane.stringArray(forKey: key) ?? []).filter { $0 != path }, forKey: key)
        let store = ProfileManager.defaultsKey(storeKey, profileID)
        var saved = UserDefaults.vane.dictionary(forKey: store) ?? [:]
        saved[path] = nil
        UserDefaults.vane.set(saved, forKey: store)
    }

    /// A match pattern as a regular expression over a URL without its fragment; nil if invalid.
    package nonisolated static func patternRegex(_ pattern: String) -> String? {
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
    package nonisolated static func origin(of url: URL) -> String {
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
    package nonisolated static func parses(_ code: String) -> Bool {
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
@MainActor package final class ExtensionUserScripts {
    private let profileID: UUID
    private var installed: [WKUserScript] = []
    private var signature = ""

    init(profileID: UUID) { self.profileID = profileID }

    private var storeKey: String { ProfileManager.defaultsKey(ExtensionUserScriptsAPI.storeKey, profileID) }

    /// `{scripts: [...], worlds: [...]}` as saved for an installation.
    package func saved(_ path: String) -> (scripts: [[String: Any]], worlds: [[String: Any]]) {
        guard let data = UserDefaults.vane.dictionary(forKey: storeKey)?[path] as? Data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], []) }
        return (object["scripts"] as? [[String: Any]] ?? [], object["worlds"] as? [[String: Any]] ?? [])
    }

    package func save(_ path: String, scripts: [[String: Any]], worlds: [[String: Any]]) throws {
        var all = UserDefaults.vane.dictionary(forKey: storeKey) ?? [:]
        all[path] = try JSONSerialization.data(withJSONObject: ["scripts": scripts, "worlds": worlds], options: [.sortedKeys])
        UserDefaults.vane.set(all, forKey: storeKey)
        apply()
    }

    package static func world(runtimeID: String, script: [String: Any]) -> WKContentWorld {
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
    package func setUserScriptsAllowed(_ allowed: Bool, for path: String) {
        ExtensionUserScriptsAPI.setAllowed(allowed, path: path, profileID: profileID)
        if let host = loaded.first(where: { $0.path == path })?.context.baseURL.host { markUserScriptPages(host, allowed: allowed) }
        userScripts.apply()
        scheduleWorkerIdentityUpdate()
        objectWillChange.send()
    }
}
