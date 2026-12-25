import AppKit
import CryptoKit
import JavaScriptCore
import os
import Network
import WebKit
import vane

/// Chrome's `ChromeSetting` objects for system WebKit, which has none: `privacy`, `proxy.settings`
/// and `fontSettings`' minimum size, over settings Vane really has. A setting an extension sets
/// wins over the user's until that extension clears it or stops (disabled or removed); the
/// user's own value then comes back. The latest set among running extensions wins.
/// Settings Vane lacks stay absent from their objects, so feature detection still works.
/// Vendor resources remain unchanged.
@MainActor enum ExtensionChromeSettings {
    struct Setting {
        let permission: String
        /// The value Vane runs with now.
        let read: @MainActor (UUID) -> Any
        let write: @MainActor (UUID, Any) -> Void
        /// The extension's value as Vane keeps it; throws Chrome's kind of error for anything else.
        let validate: (Any) throws -> Any
    }

    static var defaults: UserDefaults = .vane
    /// Swapped by tests for settings that touch nothing real.
    static var settings: [String: Setting] = [
        "privacy.network.networkPredictionEnabled": Setting(permission: "privacy",
            read: { !Predictive.predictionBlocked.contains($0) },
            write: { profile, value in
                if value as? Bool == false { Predictive.predictionBlocked.insert(profile) }
                else { Predictive.predictionBlocked.remove(profile) }
            }, validate: boolean),
        "privacy.services.searchSuggestEnabled": Setting(permission: "privacy",
            // ponytail: one switch for every profile, as in Settings; profiles' extensions share it.
            read: { _ in SearchSuggestions.enabled }, write: { _, value in SearchSuggestions.enabled = value as? Bool ?? false },
            validate: boolean),
        "privacy.services.passwordSavingEnabled": Setting(permission: "privacy",
            read: { Passwords.offersSaving(profileID: $0) }, write: { Passwords.setOffersSaving($1 as? Bool ?? true, profileID: $0) },
            validate: boolean),
        "proxy.settings": Setting(permission: "proxy",
            read: { proxies[$0] ?? ["mode": "system"] }, write: applyProxy, validate: proxy),
        "fontSettings.minimumFontSize": Setting(permission: "fontSettings",
            read: { minimumFontSize($0) }, write: applyMinimumFontSize, validate: { value in
                guard let size = value as? Int, (0...72).contains(size) else { throw ExtensionHost.Failure("Invalid pixelSize.") }
                return size
            })
    ]

    /// Settings with one value for every profile.
    static let sharedSettings: Set<String> = ["privacy.services.searchSuggestEnabled"]

    /// Extensions running now, by profile: only their settings count.
    private static var active: [UUID: Set<String>] = [:]
    /// Those of `active` still on their way: starting with Vane, updating or restarting. What
    /// they set holds meanwhile, as in Chrome.
    private static var returning: [UUID: Set<String>] = [:]
    static let changed = ExtensionSignal()

    nonisolated static func boolean(_ value: Any) throws -> Any {
        guard let flag = value as? Bool, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else {
            throw ExtensionHost.Failure("The value must be a boolean.")
        }
        return flag
    }

    // MARK: Store: setting → [[owner, value]], latest last; and the user's values while overridden.

    private static func key(_ profileID: UUID) -> String { ProfileManager.defaultsKey("extensionSettings", profileID) }

    private static func load(_ profileID: UUID) -> (entries: [String: [[Any]]], user: [String: Any]) {
        let object = (defaults.data(forKey: key(profileID))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (object?["entries"] as? [String: [[Any]]] ?? [:], object?["user"] as? [String: Any] ?? [:])
    }

    private static func save(_ profileID: UUID, _ entries: [String: [[Any]]], _ user: [String: Any]) {
        if entries.isEmpty && user.isEmpty { defaults.removeObject(forKey: key(profileID)); return }
        defaults.set(try? JSONSerialization.data(withJSONObject: ["entries": entries, "user": user], options: [.fragmentsAllowed]),
                     forKey: key(profileID))
    }

    /// The running extension whose value Vane uses, if any.
    private static func winner(_ name: String, _ profileID: UUID) -> [Any]? {
        load(profileID).entries[name]?.last { ($0.first as? String).map { active[profileID]?.contains($0) == true } == true }
    }

    /// Applies the winner's value, or gives the user's back.
    private static func recompute(_ name: String, _ profileID: UUID) {
        guard let setting = settings[name] else { return }
        var (entries, user) = load(profileID)
        // A switch every profile shares, held by another profile's running extension.
        // ponytail: with three or more profiles holding it, any holder's value stands, not the
        // latest; a timestamp across profiles if that ever matters.
        let elsewhere = sharedSettings.contains(name)
            ? active.keys.first { $0 != profileID && winner(name, $0) != nil } : nil
        if let winner = winner(name, profileID), winner.count == 2 {
            let current = setting.read(profileID)
            // The user's own value, not the other profile's extension's.
            if user[name] == nil { user[name] = elsewhere.flatMap { load($0).user[name] } ?? current }
            if !(current as AnyObject).isEqual(winner[1]) { setting.write(profileID, winner[1]) }
        } else if let elsewhere {
            // That extension's value stands, and the holder keeps the user's own value to give
            // back; ours could only go stale.
            user[name] = nil
            if let theirs = winner(name, elsewhere), theirs.count == 2,
               !(setting.read(profileID) as AnyObject).isEqual(theirs[1]) { setting.write(profileID, theirs[1]) }
        } else if let saved = user.removeValue(forKey: name) {
            setting.write(profileID, saved)
        }
        entries = entries.filter { !$0.value.isEmpty }
        save(profileID, entries, user)
        changed.fire()
        challenged.fire()
    }

    static func loaded(owner: String, profileID: UUID, manifest: [String: Any]? = nil) {
        returning[profileID]?.remove(owner)
        if let manifest {
            // It may ask for the proxy's sign-in requests, a moment after it starts.
            if ExtensionDownloadsAPI.declared(manifest, "webRequestAuthProvider") { proxyStarts["\(profileID)/\(owner)"] = .now }
            else {
                proxyStarts["\(profileID)/\(owner)"] = nil
                askTheUser(owner, profileID)
            }
        }
        active[profileID, default: []].insert(owner)
        for name in load(profileID).entries.keys { recompute(name, profileID) }
        contentChanged(owner, profileID)
    }

    /// Vane is about to start it, and pages of the profile may come first.
    static func starting(owner: String, profileID: UUID) {
        guard active[profileID, default: []].insert(owner).inserted else { return }
        returning[profileID, default: []].insert(owner)
        for name in load(profileID).entries.keys { recompute(name, profileID) }
    }

    /// Whatever no longer is on its way, and did not come back, gives the user's values back.
    static func settle(profileID: UUID, starting: Set<String>) {
        for owner in returning[profileID, default: []].subtracting(starting) { unloaded(owner: owner, profileID: profileID) }
        for context in ExtensionHost.running(for: profileID)?.loaded.map(\.context) ?? [] where !starting.contains(context.uniqueIdentifier) {
            giveUp(owner: context.uniqueIdentifier, profileID: profileID, manifest: context.webExtension.manifest)
        }
    }

    /// An update that gave up a permission gave up what it set with it. Not before it is
    /// accepted: the version it replaces may come back.
    static func giveUp(owner: String, profileID: UUID, manifest: [String: Any]) {
        var (entries, user) = load(profileID)
        for (name, setting) in settings where !ExtensionDownloadsAPI.declared(manifest, setting.permission)
            && entries[name]?.contains(where: { $0.first as? String == owner }) == true {
            entries[name]?.removeAll { $0.first as? String == owner }
            save(profileID, entries, user)
            recompute(name, profileID)
            (entries, user) = load(profileID)
        }
    }

    static func unloaded(owner: String, profileID: UUID, returning comesBack: Bool = false) {
        // Calls of the one that ended take no more sign-ins; those it had go to the next one.
        proxyRuns["\(profileID)/\(owner)", default: 0] += 1
        proxyListeners["\(profileID)/\(owner)"] = nil
        if comesBack, isActive(owner, profileID) {
            returning[profileID, default: []].insert(owner)
            return challenged.fire()
        }
        returning[profileID]?.remove(owner)
        askTheUser(owner, profileID)
        guard active[profileID]?.remove(owner) != nil else { return }
        for name in load(profileID).entries.keys { recompute(name, profileID) }
        contentChanged(owner, profileID)
    }

    /// A proxy sign-in waiting on an extension that won't answer goes to the user now, not after 30 s.
    private static func askTheUser(_ owner: String, _ profileID: UUID) {
        for (id, pending) in proxyChallenges where pending.owner == owner && pending.profileID == profileID {
            proxyChallenges[id] = nil
            pending.reply.resume(returning: .none)
        }
    }

    /// Pages and Site Controls hear of it only when the extension has content rules.
    private static func contentChanged(_ owner: String, _ profileID: UUID) {
        if ExtensionContentSettings.rules(profileID).contains(where: { $0.owner == owner }) { ExtensionContentSettings.changed(profileID) }
    }

    /// Before any extension runs: a value one applied last session gives way to the user's, so
    /// an extension that no longer loads does not keep it. One the user has changed since stays.
    /// Each extension that loads applies its own again.
    static func restore(profileID: UUID) {
        guard active[profileID]?.isEmpty != false else { return }
        var (entries, user) = load(profileID)
        for (name, saved) in user {
            guard let setting = settings[name] else { continue }
            // A switch every profile shares stays with another profile's running extension.
            if sharedSettings.contains(name), active.keys.contains(where: { $0 != profileID && winner(name, $0) != nil }) { continue }
            let current = setting.read(profileID) as AnyObject
            if (entries[name] ?? []).contains(where: { $0.count == 2 && current.isEqual($0[1]) }),
               restorable(setting, saved) { setting.write(profileID, saved) }
            user[name] = nil
        }
        entries = entries.filter { !$0.value.isEmpty }
        save(profileID, entries, user)
    }

    /// Only a value Vane could hold is put back. A proxy lasts one launch, so before any
    /// extension runs the user's own is macOS's; any other was an extension's, and that
    /// extension sets it again when it loads.
    private static func restorable(_ setting: Setting, _ saved: Any) -> Bool {
        guard (try? setting.validate(saved)) != nil else { return false }
        return setting.permission != "proxy" || (saved as? [String: Any])?["mode"] as? String == "system"
    }

    /// An uninstalled extension's settings go for good.
    static func removed(owner: String, profileID: UUID) {
        unloaded(owner: owner, profileID: profileID)
        var (entries, user) = load(profileID)
        entries = entries.mapValues { $0.filter { $0.first as? String != owner } }.filter { !$0.value.isEmpty }
        save(profileID, entries, user)
        ExtensionContentSettings.removed(owner: owner, profileID: profileID)
    }

    /// `set` and `clear` calls so far, and the last one carried out for each setting and extension.
    private static var calls = 0
    private static var answered: [[String]: Int] = [:]

    static func isActive(_ owner: String, _ profileID: UUID) -> Bool { active[profileID]?.contains(owner) == true }

    // MARK: Chrome's calls

    private static func check(_ name: String, _ manifest: [String: Any]) throws -> Setting {
        guard let setting = settings[name] else { throw ExtensionHost.Failure("Vane does not have the \(name) setting.") }
        guard ExtensionDownloadsAPI.declared(manifest, setting.permission) else {
            throw ExtensionHost.Failure("This extension has not requested the \(setting.permission) permission.")
        }
        return setting
    }

    /// Vane runs no extension in private windows, so incognito settings are out of reach, as in
    /// Chrome for an extension without incognito access.
    private static func scope(_ details: [String: Any]?) throws {
        if details?["incognito"] as? Bool == true || ["incognito_persistent", "incognito_session_only"].contains(details?["scope"] as? String) {
            throw ExtensionHost.Failure("You do not have permission to access incognito preferences.")
        }
        if let scope = details?["scope"], !["regular", "regular_only"].contains(scope as? String) {
            throw ExtensionHost.Failure("Invalid scope.")
        }
    }

    static func get(_ name: String, owner: String, profileID: UUID) -> [String: Any] {
        let winner = winner(name, profileID)?.first as? String
        let level = winner == nil ? "controllable_by_this_extension"
            : winner == owner ? "controlled_by_this_extension" : "controlled_by_other_extensions"
        return ["value": settings[name]?.read(profileID) ?? NSNull(), "levelOfControl": level]
    }

    /// `settings.get|set|clear|watch` with `{name, details}`.
    static func answer(_ operation: String, _ arguments: [String: Any], manifest: [String: Any],
                       owner: String, profileID: UUID) async throws -> Any {
        if operation == "fonts" {
            guard ExtensionDownloadsAPI.declared(manifest, "fontSettings") else {
                throw ExtensionHost.Failure("This extension has not requested the fontSettings permission.")
            }
            return fontList()
        }
        let name = arguments["name"] as? String ?? ""
        let setting = try check(name, manifest)
        let details = arguments["details"] as? [String: Any]
        try scope(details)
        switch operation {
        case "get":
            return get(name, owner: owner, profileID: profileID)
        case "set":
            guard let raw = details?["value"] else { throw ExtensionHost.Failure("The value is required.") }
            let running = isActive(owner, profileID), key = [name, owner, profileID.uuidString]
            calls += 1
            let call = calls
            // Off the main thread: a long PAC script takes up to a second. `validate` then has its
            // answer, except for one that ran out of time, which would run again there.
            if name == "proxy.settings", let script = pacData(raw) { try await Task.detached { _ = try pacRoute(script) }.value }
            let value = try setting.validate(raw)
            guard !running || isActive(owner, profileID) else { throw ExtensionHost.Failure("The extension was turned off.") }
            // A later call that finished first stands.
            guard call > answered[key] ?? 0 else { return NSNull() }
            answered[key] = call
            var (entries, user) = load(profileID)
            entries[name] = (entries[name] ?? []).filter { $0.first as? String != owner } + [[owner, value]]
            save(profileID, entries, user)
            recompute(name, profileID)
        case "clear":
            calls += 1
            answered[[name, owner, profileID.uuidString]] = calls
            var (entries, user) = load(profileID)
            entries[name] = entries[name]?.filter { $0.first as? String != owner }
            save(profileID, entries, user)
            recompute(name, profileID)
        case "watch":
            return await changed.watch(after: arguments["after"] as? String) { get(name, owner: owner, profileID: profileID) }
        default:
            throw ExtensionHost.Failure("Vane does not answer settings.\(operation).")
        }
        return NSNull()
    }

    // MARK: proxy.settings over the profile's data stores

    private static var proxies: [UUID: [String: Any]] = [:]

    /// Chrome's `ProxyConfig`, checked, as Vane keeps it. Auto-detection and most PAC scripts need
    /// a resolver WebKit's proxy list cannot take; per-scheme servers need routing it lacks.
    nonisolated static func proxy(_ value: Any) throws -> Any {
        guard let config = value as? [String: Any], let mode = config["mode"] as? String else {
            throw ExtensionHost.Failure("Invalid proxy configuration.")
        }
        switch mode {
        case "system":
            return ["mode": "system"]
        case "direct":
            // ponytail: checked when set; macOS proxies turned on later apply to Vane again.
            if systemProxyEnabled() {
                throw ExtensionHost.Failure("Vane cannot bypass the proxy set in macOS System Settings.")
            }
            return ["mode": "direct"]
        case "pac_script":
            guard let data = pacData(value) else {
                throw ExtensionHost.Failure("Vane can run a PAC script given as data, not by URL.")
            }
            _ = try pacRoute(data)
            return ["mode": "pac_script", "pacScript": ["data": data]]
        case "auto_detect":
            throw ExtensionHost.Failure("Vane does not support the \(mode) proxy mode.")
        case "fixed_servers":
            guard let rules = config["rules"] as? [String: Any] else { throw ExtensionHost.Failure("Proxy rules are missing.") }
            _ = try server(rules)
            _ = try bypass(rules)
            return ["mode": "fixed_servers", "rules": rules]
        default:
            throw ExtensionHost.Failure("Invalid proxy mode \"\(mode)\".")
        }
    }

    /// The one server every web request goes through: `singleProxy`, or the server http and
    /// https each get (their own, else `fallbackProxy`), when it is the same one.
    nonisolated static func server(_ rules: [String: Any]) throws -> (scheme: String, host: String, port: Int) {
        func parse(_ key: String) throws -> (scheme: String, host: String, port: Int)? {
            guard let raw = rules[key] else { return nil }
            guard let entry = raw as? [String: Any], let host = entry["host"] as? String, !host.isEmpty,
                  host.allSatisfy({ $0.isLetter || $0.isNumber || "-.:[]_".contains($0) }) else {
                throw ExtensionHost.Failure("Invalid proxy server in \(key).")
            }
            let scheme = entry["scheme"] as? String ?? "http"
            guard ["http", "https", "socks5"].contains(scheme) else {
                throw ExtensionHost.Failure("Vane does not support \(scheme) proxies.")
            }
            let port = entry["port"] == nil ? ["http": 80, "https": 443, "socks5": 1080][scheme]! : entry["port"] as? Int ?? 0
            guard (1...65535).contains(port) else { throw ExtensionHost.Failure("Invalid proxy port.") }
            return (scheme, host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port)
        }
        let single = try parse("singleProxy"), http = try parse("proxyForHttp"), https = try parse("proxyForHttps")
        _ = try parse("proxyForFtp")
        let fallback = try parse("fallbackProxy")
        if let single { return single }
        // Chrome sends a scheme with no server of its own, and no fallback, direct.
        guard let first = http ?? fallback, let second = https ?? fallback else {
            throw ExtensionHost.Failure("Vane can send all sites through a proxy, not only http or https ones.")
        }
        guard first == second else {
            throw ExtensionHost.Failure("Vane can use one proxy server for all sites, not one per scheme.")
        }
        return first
    }

    /// `bypassList` as domains and addresses, ports dropped. Chrome's `<local>` and address
    /// ranges have no equivalent, so those hosts still go through the proxy: VPN extensions list
    /// them as a matter of course, and a page that can't reach the network is safer than a leak.
    // ponytail: macOS may match a listed domain's subdomains too, where Chrome needs `*.`.
    nonisolated static func bypass(_ rules: [String: Any]) throws -> [String] {
        guard let raw = rules["bypassList"] else { return [] }
        guard let list = raw as? [String] else { throw ExtensionHost.Failure("Invalid bypassList.") }
        return try list.compactMap { entry in
            var domain = entry.lowercased()
            if domain == "<local>" || domain.wholeMatch(of: /[0-9a-f:.\[\]]+\/\d{1,3}/) != nil { return nil }
            if domain.hasPrefix("[") { guard domain.hasSuffix("]") else { return nil }; domain = String(domain.dropFirst().dropLast()) }
            // A port can't be expressed; the host on every port would skip the proxy.
            else if domain.wholeMatch(of: /[^:]+:\d{1,5}/) != nil { return nil }
            if domain.hasPrefix("*.") { domain.removeFirst(2) } else if domain.hasPrefix(".") { domain.removeFirst() }
            guard !domain.isEmpty, domain.allSatisfy({ $0.isLetter || $0.isNumber || "-.:".contains($0) }) else {
                throw ExtensionHost.Failure("Vane cannot use the proxy bypass rule \"\(entry)\".")
            }
            return domain
        }
    }

    /// The PAC script in a `pac_script` configuration that gives one as data.
    nonisolated private static func pacData(_ value: Any) -> String? {
        guard let config = value as? [String: Any], config["mode"] as? String == "pac_script",
              let pac = config["pacScript"] as? [String: Any], pac["url"] == nil else { return nil }
        return pac["data"] as? String
    }

    typealias ProxyRoute = (server: (scheme: String, host: String, port: Int), excluded: [String], matched: [String])

    /// A PAC script whose only answers are DIRECT and one proxy server, as VPN extensions such as
    /// Proton's write for split tunnelling, as one server with the domains it skips or, when
    /// unknown sites go direct, the only ones it takes. The script runs in a bare JavaScriptCore
    /// context (no network, no DNS) and is asked about each domain it names and an unknown one.
    // ponytail: rules beyond named domains (address ranges, plain host names) can't be expressed;
    // those hosts get the unknown site's answer.
    nonisolated static func pacRoute(_ data: String, within limit: DispatchTimeInterval = .seconds(1)) throws -> ProxyRoute {
        // Once per script, taken or refused: applying it, or a sign-in, never runs it again (nor fails open).
        if let known = pacRoutes.withLock({ $0[data] }) { return try known.get() }
        let route: Result<ProxyRoute, ExtensionHost.Failure>
        do { route = .success(try readPAC(data, within: limit)) }
        // A busy Mac says nothing about the script: the next try may be in time.
        catch is PACTimeout { throw ExtensionHost.Failure("Vane ran out of time reading the PAC script. Try again.") }
        catch { route = .failure(error as? ExtensionHost.Failure ?? pacRefused) }
        // ponytail: a few scripts per launch at most; clear wholesale past 16.
        pacRoutes.withLock { if $0.count >= 16 { $0 = [:] }; $0[data] = route }
        return try route.get()
    }
    private struct PACTimeout: Error {}
    private nonisolated static let pacRefused = ExtensionHost.Failure("Vane can only use a PAC script that sends each site direct or through one proxy server.")
    private nonisolated static let pacRoutes = OSAllocatedUnfairLock<[String: Result<ProxyRoute, ExtensionHost.Failure>]>(initialState: [:])

    nonisolated private static func readPAC(_ data: String, within limit: DispatchTimeInterval) throws -> ProxyRoute {
        let refused = pacRefused
        let literals = Set(data.matches(of: /["']([^"'\\\n]{1,253})["']/).map { String($0.1) })
        var domains: [(name: String, probe: String)] = []
        for literal in literals.sorted() {
            let lower = literal.lowercased(), name = lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower.hasPrefix(".") ? String(lower.dropFirst()) : lower
            guard name.wholeMatch(of: /[a-z0-9-]+(\.[a-z0-9-]+)+/) != nil, name.contains(where: \.isLetter) else { continue }
            domains.append((name, name == lower ? name : "vane-pac-probe." + name))
        }
        let unknown = "vane-pac-probe.invalid"
        guard let answers = try runPAC(data, hosts: [unknown] + domains.map(\.probe), within: limit) else { throw refused }
        func route(_ answer: String) throws -> (scheme: String, host: String, port: Int)? {
            let parts = answer.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 1, parts[0].uppercased() == "DIRECT" { return nil }
            guard parts.count == 2, let scheme = ["PROXY": "http", "HTTPS": "https", "SOCKS5": "socks5"][parts[0].uppercased()],
                  let colon = parts[1].lastIndex(of: ":"), let port = Int(parts[1][parts[1].index(after: colon)...]) else { throw refused }
            return try server(["singleProxy": ["scheme": scheme, "host": String(parts[1][..<colon]), "port": port]])
        }
        // Answers the probes never reached count too, so no second server hides in a branch.
        let written = literals.filter { $0.uppercased().wholeMatch(of: /\s*(DIRECT\s*|(PROXY|HTTPS?|SOCKS[45]?|QUIC)\s+\S.*)/) != nil }
        let routes = try (answers + written).map(route)
        guard let server = routes.compactMap({ $0 }).first,
              routes.allSatisfy({ $0 == nil || $0! == server }) else { throw refused }
        let direct = try answers.dropFirst().map { try route($0) == nil }
        let excluded = zip(domains, direct).filter(\.1).map(\.0.name).sorted()
        guard try route(answers[0]) == nil else { return (server, excluded, []) }
        let matched = zip(domains, direct).filter { !$0.1 }.map(\.0.name).sorted()
        // An empty match list would send every site through the proxy.
        guard !matched.isEmpty else { throw refused }
        return (server, excluded, matched)
    }

    /// `FindProxyForURL` for each host, or nil when the script fails.
    // ponytail: a script that never returns keeps its thread until Vane quits.
    nonisolated private static func runPAC(_ data: String, hosts: [String], within limit: DispatchTimeInterval) throws -> [String]? {
        final class Box: @unchecked Sendable { var answers: [String]? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Thread {
            defer { done.signal() }
            guard let context = JSContext(virtualMachine: JSVirtualMachine()) else { return }
            context.evaluateScript(pacHelpers + data)
            guard context.exception == nil, let find = context.objectForKeyedSubscript("FindProxyForURL") else { return }
            var answers: [String] = []
            for host in hosts {
                guard let answer = find.call(withArguments: ["https://\(host)/", host]), context.exception == nil, answer.isString
                else { return }
                answers.append(answer.toString())
            }
            box.answers = answers
        }.start()
        guard done.wait(timeout: .now() + limit) == .success else { throw PACTimeout() }
        return box.answers
    }

    /// Chrome's PAC helpers, answered without DNS: only address literals resolve.
    private nonisolated static let pacHelpers = #"""
        function isPlainHostName(h) { return h.indexOf('.') < 0; }
        function dnsDomainIs(h, d) { return h.length >= d.length && h.slice(-d.length) === d; }
        function localHostOrDomainIs(h, d) { return h === d || h.indexOf('.') < 0 && d.indexOf(h + '.') === 0; }
        function dnsResolve(h) { return /^\d+(\.\d+){3}$/.test(h) ? h : null; }
        function isResolvable(h) { return dnsResolve(h) !== null; }
        function myIpAddress() { return '127.0.0.1'; }
        function dnsDomainLevels(h) { return h.split('.').length - 1; }
        function shExpMatch(s, p) {
          return new RegExp('^' + p.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.') + '$').test(s);
        }
        function isInNet(h, pattern, mask) {
          const ip = dnsResolve(h), n = a => a.split('.').reduce((x, y) => x * 256 + Number(y), 0);
          return ip !== null && ((n(ip) & n(mask)) >>> 0) === ((n(pattern) & n(mask)) >>> 0);
        }

        """#

    /// The server, skipped domains and (when unknown sites go direct) the only proxied ones.
    nonisolated static func route(_ value: [String: Any]) -> ProxyRoute? {
        switch value["mode"] as? String {
        case "fixed_servers":
            guard let rules = value["rules"] as? [String: Any], let server = try? server(rules) else { return nil }
            return (server, (try? bypass(rules)) ?? [], [])
        case "pac_script":
            return pacData(value).flatMap { try? pacRoute($0) }
        default:
            return nil
        }
    }

    nonisolated static func systemProxyEnabled() -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        return ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            .contains { (settings[$0] as? Int ?? 0) != 0 }
    }

    nonisolated static func configurations(_ value: [String: Any]) -> [ProxyConfiguration] {
        guard let (server, excluded, matched) = route(value), let port = NWEndpoint.Port(rawValue: UInt16(server.port)) else { return [] }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(server.host), port: port)
        var configuration = switch server.scheme {
        case "socks5": ProxyConfiguration(socksv5Proxy: endpoint)
        case "https": ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
        default: ProxyConfiguration(httpCONNECTProxy: endpoint)
        }
        configuration.excludedDomains = excluded
        configuration.matchDomains = matched
        return [configuration]
    }

    /// The profile's store, which its tabs and its extensions share.
    // Private windows belong to no profile (`Profile.incognito`), so they keep macOS's proxies;
    // diagnostics and docs say so. Chrome's incognito scopes are refused anyway.
    private static func applyProxy(_ profileID: UUID, _ value: Any) {
        let value = value as? [String: Any] ?? ["mode": "system"]
        proxies[profileID] = value["mode"] as? String == "system" ? nil : value
        var applied = configurations(value)
        if applied.isEmpty, let script = pacData(value) {
            applied = [unreachable]
            readLate(script, profileID)
        }
        ProfileManager.dataStore(for: profileID).proxyConfigurations = applied
        ProfileProxies.apply(applied, to: profileID)
        proxyLogins[profileID] = nil
    }
    /// Stands in for a proxy until its PAC script has been read.
    private static let unreachable = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
    /// Reads the script with no time limit, then applies the proxy.
    private static func readLate(_ script: String, _ profileID: UUID) {
        Thread {
            guard (try? pacRoute(script, within: .never)) != nil else { return }
            Task { @MainActor in
                guard let now = proxies[profileID], pacData(now) == script else { return }
                applyProxy(profileID, now)
            }
        }.start()
    }
    /// The sign-in last given for the extension's proxy, by it or by the user, for Vane's own
    /// fetches: they can't ask.
    /// Until a page has asked once they fail rather than go direct.
    private static var proxyLogins: [UUID: [String]] = [:]
    private static func signIn(_ profileID: UUID, user: String, password: String) {
        guard let value = proxies[profileID], proxyLogins[profileID] != [user, password] else { return }
        // Made anew: the data store holds the others, whose pages are challenged as before.
        let made = configurations(value)
        guard !made.isEmpty else { return } // a script out of time: none would mean going direct
        proxyLogins[profileID] = [user, password]
        ProfileProxies.apply(made.map {
            var proxy = $0
            proxy.applyCredential(username: user, password: password)
            return proxy
        }, to: profileID)
    }

    /// `ExtensionHooks.proxySignedIn`: the user's own answer, when the extension gave none.
    static func proxySignedIn(_ space: URLProtectionSpace, profileID: UUID, user: String, password: String) {
        guard isExtensionProxy(space, profileID) else { return }
        signIn(profileID, user: user, password: password)
    }
    private static func isExtensionProxy(_ space: URLProtectionSpace, _ profileID: UUID) -> Bool {
        space.isProxy() && proxies[profileID].flatMap(route)?.server.host.caseInsensitiveCompare(space.host) == .orderedSame
    }

    // MARK: proxy sign-in, answered by the extension that set the proxy

    private struct ProxyChallenge {
        let owner: String, profileID: UUID, details: [String: Any]
        /// The listeners that were given it. A stopped worker's last call may be among them, so
        /// the one that runs next is given it too; the first answer counts.
        var sent: Set<String> = []
        let reply: CheckedContinuation<ProxyAnswer, Never>
    }
    /// A listener's `BlockingResponse`: credentials, a cancel, or nothing (the user is asked).
    private enum ProxyAnswer: Sendable {
        case credential(user: String, password: String), cancel, none

        init(_ response: [String: Any]?) {
            if let credentials = response?["authCredentials"] as? [String: Any],
               let user = credentials["username"] as? String, let password = credentials["password"] as? String {
                self = .credential(user: user, password: password)
            } else { self = response?["cancel"] as? Bool == true ? .cancel : .none }
        }
    }
    private static var proxyChallenges: [String: ProxyChallenge] = [:]
    /// When each extension last asked for challenges (`profileID/owner`): only a listening one is asked.
    private static var proxyListeners: [String: ContinuousClock.Instant] = [:]
    /// How often each has ended, so a call left from before takes none.
    private static var proxyRuns: [String: Int] = [:]
    /// When each extension that may answer them last started.
    private static var proxyStarts: [String: ContinuousClock.Instant] = [:]
    /// It is starting, or has just started and its script has not run yet.
    private static func mayYetListen(_ owner: String, _ profileID: UUID) -> Bool {
        returning[profileID]?.contains(owner) == true
            || proxyStarts["\(profileID)/\(owner)"].map { ContinuousClock.now - $0 < .seconds(10) } ?? false
    }
    private static let challenged = ExtensionSignal()

    private static func running(_ owner: String, _ profileID: UUID) -> WKWebExtensionContext? {
        ExtensionHost.running(for: profileID)?.loaded.first { $0.context.uniqueIdentifier == owner }?.context
    }

    /// The page's address as the extension may see it: whole only on a site it has access to.
    static func address(_ url: URL?, for owner: String, _ profileID: UUID) -> String {
        guard let url else { return "" }
        if running(owner, profileID)?.hasAccess(to: url) == true { return url.absoluteString }
        var site = URLComponents()
        (site.scheme, site.host, site.port, site.path) = (url.scheme, url.host, url.port, "/")
        return site.string ?? ""
    }

    /// A challenge from the proxy an extension set, answered by its blocking
    /// `webRequest.onAuthRequired` listener as in Chrome. Nil when no listener has an answer,
    /// so the user is asked. Other proxies' challenges never reach an extension.
    static func proxySignIn(_ challenge: URLAuthenticationChallenge, profileID: UUID, url: URL?) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        let space = challenge.protectionSpace
        func holder() -> String? { isExtensionProxy(space, profileID) ? winner("proxy.settings", profileID)?.first as? String : nil }
        func listens(_ owner: String) -> Bool {
            proxyListeners["\(profileID)/\(owner)"].map { ContinuousClock.now - $0 < .seconds(40) } ?? false
        }
        // WebKit stops an idle worker, whatever call Vane holds open for it. One that listened starts
        // again now, and has the time of a new one to listen again.
        if let owner = holder(), proxyListeners["\(profileID)/\(owner)"] != nil {
            running(owner, profileID)?.loadBackgroundContent { _ in }
            if !listens(owner) { proxyStarts["\(profileID)/\(owner)"] = .now }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while let owner = holder(), !listens(owner), mayYetListen(owner, profileID), ContinuousClock.now < deadline {
            await challenged.next(within: .milliseconds(250))
        }
        guard let owner = holder() else { return nil }
        guard listens(owner) else { proxyListeners["\(profileID)/\(owner)"] = nil; return nil }
        // A new request id each time, so an extension can't tell a retry and would offer a
        // rejected credential for ever. The second rejection fails the request.
        guard challenge.previousFailureCount < 2 else { return (.cancelAuthenticationChallenge, nil) }
        let id = UUID().uuidString, asked = proxies[profileID] ?? [:]
        let details: [String: Any] = [
            "requestId": id, "url": address(url, for: owner, profileID), "method": "GET", "frameId": 0, "parentFrameId": -1, "tabId": -1,
            "type": "main_frame", "timeStamp": Date().timeIntervalSince1970 * 1000, "isProxy": true, "statusCode": 407,
            "statusLine": "HTTP/1.1 407 Proxy Authentication Required", "realm": space.realm ?? "",
            "scheme": space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest ? "digest" : "basic",
            "challenger": ["host": space.host, "port": space.port]]
        let answer = await withCheckedContinuation { reply in
            proxyChallenges[id] = ProxyChallenge(owner: owner, profileID: profileID, details: details, reply: reply)
            challenged.fire()
            Task {
                // Its worker may stop with the sign-in in hand, and then starts again for it.
                for _ in 0..<10 {
                    try? await Task.sleep(for: .seconds(3))
                    guard proxyChallenges[id] != nil else { return }
                    running(owner, profileID)?.loadBackgroundContent { _ in }
                }
                proxyChallenges.removeValue(forKey: id)?.reply.resume(returning: .cancel)
            }
        }
        switch answer {
        case let .credential(user, password):
            // The answer can come after the proxy changed: it is only for the one that asked.
            if let now = proxies[profileID], NSDictionary(dictionary: now).isEqual(to: asked) {
                signIn(profileID, user: user, password: password)
            }
            return (.useCredential, URLCredential(user: user, password: password, persistence: .none))
        case .cancel: return (.cancelAuthenticationChallenge, nil)
        case .none: return nil
        }
    }

    /// `proxyAuth.next`: the challenges waiting for this extension, held up to 25 s (none while it
    /// doesn't hold the profile's proxy). `proxyAuth.answer`: a listener's `BlockingResponse`.
    static func proxyAuth(_ operation: String, _ arguments: [String: Any], owner: String, profileID: UUID) async -> Any {
        if operation == "answer" {
            guard let id = arguments["id"] as? String, let pending = proxyChallenges[id],
                  pending.owner == owner, pending.profileID == profileID else { return NSNull() }
            proxyChallenges[id] = nil
            pending.reply.resume(returning: ProxyAnswer(arguments["response"] as? [String: Any]))
            return NSNull()
        }
        let key = "\(profileID)/\(owner)", deadline = ContinuousClock.now + .seconds(25)
        let run = proxyRuns[key], listener = arguments["listener"] as? String ?? ""
        while run == proxyRuns[key] {
            let holds = winner("proxy.settings", profileID)?.first as? String == owner
            proxyListeners[key] = holds ? .now : nil
            let ids = !holds ? [] : proxyChallenges.filter { !$0.value.sent.contains(listener) && $0.value.owner == owner && $0.value.profileID == profileID }.map(\.key)
            if !ids.isEmpty || ContinuousClock.now >= deadline {
                for id in ids { proxyChallenges[id]?.sent.insert(listener) }
                return ["challenges": ids.compactMap { proxyChallenges[$0]?.details }]
            }
            await challenged.next(within: deadline - .now)
        }
        return ["challenges": [Any]()]
    }

    // MARK: fontSettings' minimum size, a WebKit preference

    private static func fontKey(_ profileID: UUID) -> String { ProfileManager.defaultsKey("extensionMinimumFontSize", profileID) }

    /// Read by `Tab.configuration` for each new web view.
    static func minimumFontSize(_ profileID: UUID) -> Int { defaults.integer(forKey: fontKey(profileID)) }

    private static func applyMinimumFontSize(_ profileID: UUID, _ value: Any) {
        let size = value as? Int ?? 0
        if size == 0 { defaults.removeObject(forKey: fontKey(profileID)) } else { defaults.set(size, forKey: fontKey(profileID)) }
        for tab in TabStore.all.filter({ $0.profileID == profileID }).flatMap(\.everyTab) {
            tab.existingWeb?.configuration.preferences.minimumFontSize = CGFloat(size)
        }
    }

    /// `fontSettings.getFontList`: the font families macOS has, by name.
    static func fontList() -> [[String: String]] {
        NSFontManager.shared.availableFontFamilies.map { family in
            ["fontId": family, "displayName": NSFontManager.shared.localizedName(forFamily: family, face: nil)]
        }
    }

    // Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `reply`, `define` and `declared`.
    nonisolated static let script = #"""
        {
          \#(watched)
          const plain = value => value === undefined ? undefined : JSON.parse(JSON.stringify(value));
          // Proxy sign-in (`ExtensionChromeSettings.proxySignIn`). WebKit's webRequest never blocks,
          // so Vane calls blocking onAuthRequired listeners itself, for the proxy this extension set.
          const signIn = {poll() {}};
          const auth = api.webRequest?.onAuthRequired;
          if (declared.has('proxy') && declared.has('webRequestAuthProvider') && typeof auth?.addListener === 'function') {
            owners.push(auth);
            const blocking = new Map(), add = auth.addListener.bind(auth), remove = auth.removeListener.bind(auth), has = auth.hasListener.bind(auth);
            const id = Math.random().toString(36).slice(2);
            let polling = false;
            const respond = details => {
              let left = blocking.size, done = false;
              // The first listener with credentials or a cancel decides; all silent, the user is asked.
              const settle = response => {
                if (done || !(response?.authCredentials || response?.cancel || --left <= 0)) return;
                done = true;
                ask('proxyAuth.answer', {id: details.requestId, response: plain(response ?? {})}).catch(error => console.error(error));
              };
              for (const [listener, later] of [...blocking]) {
                try { later ? listener(details, settle) : settle(listener(details)); } catch (error) { console.error(error); settle({}); }
              }
            };
            signIn.poll = async () => {
              if (polling || !blocking.size) return;
              polling = true;
              try {
                while (blocking.size) {
                  try {
                    const {challenges = []} = await ask('proxyAuth.next', {listener: id});
                    for (const details of challenges) respond(details);
                  } catch (error) {
                    console.error(error);
                    await new Promise(resolve => setTimeout(resolve, 2000));
                  }
                }
              } finally { polling = false; }
            };
            Object.defineProperty(auth, 'addListener', {configurable: true, value: (listener, filter, extra) => {
              const options = Array.isArray(extra) ? extra : [];
              if (!options.includes('blocking') && !options.includes('asyncBlocking')) return add(listener, filter, extra);
              if (typeof listener !== 'function') throw new TypeError('Listener must be a function');
              blocking.set(listener, options.includes('asyncBlocking'));
              signIn.poll();
            }});
            Object.defineProperty(auth, 'removeListener', {configurable: true, value: listener => { blocking.delete(listener); remove(listener); }});
            Object.defineProperty(auth, 'hasListener', {configurable: true, value: listener => blocking.has(listener) || has(listener)});
          }
          const setting = name => Object.freeze({
            get: (details, callback) => answer(ask('settings.get', {name, details: plain(details)}), callback),
            set: (details, callback) => answer(ask('settings.set', {name, details: plain(details)}).then(() => { signIn.poll(); }), callback),
            clear: (details, callback) => answer(ask('settings.clear', {name, details: plain(details)}).then(() => {}), callback),
            onChange: watched('settings.watch', () => ({name}), (listener, value) => listener(value))
          });
          // Only the settings Vane has; the rest of Chrome's stay absent.
          if (declared.has('privacy')) define(api, 'privacy', {network: {
            networkPredictionEnabled: setting('privacy.network.networkPredictionEnabled')
          }, websites: {}, services: {
            passwordSavingEnabled: setting('privacy.services.passwordSavingEnabled'),
            searchSuggestEnabled: setting('privacy.services.searchSuggestEnabled')
          }});
          // ponytail: onProxyError never fires; WebKit reports a failed proxy as an ordinary load error.
          if (declared.has('proxy')) define(api, 'proxy', {settings: setting('proxy.settings'), onProxyError: event()});
          if (declared.has('fontSettings')) {
            const name = 'fontSettings.minimumFontSize';
            const size = value => ({pixelSize: value.value, levelOfControl: value.levelOfControl});
            define(api, 'fontSettings', {
              getFontList: callback => answer(ask('settings.fonts'), callback),
              getMinimumFontSize: (details, callback) => {
                if (typeof details === 'function') [details, callback] = [{}, details];
                return answer(ask('settings.get', {name}).then(size), callback);
              },
              setMinimumFontSize: (details, callback) =>
                answer(ask('settings.set', {name, details: {value: details?.pixelSize}}).then(() => {}), callback),
              clearMinimumFontSize: (details, callback) => {
                if (typeof details === 'function') [details, callback] = [{}, details];
                return answer(ask('settings.clear', {name}).then(() => {}), callback);
              },
              onMinimumFontSizeChanged: watched('settings.watch', () => ({name}), (listener, value) => listener(size(value)))
            });
          }
        }
        """#

    /// An event fed by a call the host holds open (`ExtensionSignal.watch`) until the value it
    /// answers changes. Its first answer is the baseline. The context stays awake while it listens.
    nonisolated static let watched = #"""
        const watched = (op, args, fire) => {
          const listeners = new Set();
          let polling = false;
          const poll = async () => {
            if (polling) return;
            polling = true;
            let stamp;
            while (listeners.size) {
              try {
                const reply = await ask(op, {...args(), ...(stamp === undefined ? {} : {after: stamp})});
                // The host also answers, unchanged, when its wait runs out.
                const changed = stamp !== undefined && reply.stamp !== stamp;
                stamp = reply.stamp;
                if (changed) for (const listener of [...listeners]) try { fire(listener, reply.value); } catch (error) { console.error(error); }
              } catch (error) {
                console.error(error);
                await new Promise(resolve => setTimeout(resolve, 2000));
              }
            }
            polling = false;
          };
          return Object.freeze({
            addListener(listener) { if (typeof listener !== 'function') throw new TypeError('Listener must be a function'); listeners.add(listener); poll(); },
            removeListener(listener) { listeners.delete(listener); },
            hasListener: listener => listeners.has(listener),
            hasListeners: () => listeners.size > 0
          });
        };
        """#
}

/// Wakes the host calls waiting on it.
@MainActor final class ExtensionSignal {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func fire() {
        let all = waiters.values
        waiters.removeAll()
        for waiter in all { waiter.resume() }
    }

    func next(within limit: Duration) async {
        let id = UUID()
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            waiters[id] = waiter
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.waiters.removeValue(forKey: id)?.resume()
            }
        }
    }

    /// A value's fingerprint. Not `Data.hashValue`: it reads only the first 80 bytes.
    nonisolated static func stamp(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    /// `{stamp, value}` once `value()` no longer matches the caller's `after`, re-read at each
    /// fire and every `step` (asked anew each time), or after 25 s, so a call never hangs.
    func watch(after: String?, every step: @autoclosure () -> Duration = .seconds(25), _ value: () -> Any) async -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(25)
        while true {
            let current = value(), stamp = Self.stamp(current)
            let left = deadline - .now
            if stamp != after || left <= .zero { return ["stamp": stamp, "value": current] }
            await next(within: min(step(), left))
        }
    }
}
