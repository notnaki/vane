import AppKit
import CryptoKit
import Network
import WebKit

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
    }

    static func loaded(owner: String, profileID: UUID) {
        active[profileID, default: []].insert(owner)
        for name in load(profileID).entries.keys { recompute(name, profileID) }
        contentChanged(owner, profileID)
    }

    static func unloaded(owner: String, profileID: UUID) {
        guard active[profileID]?.remove(owner) != nil else { return }
        for name in load(profileID).entries.keys { recompute(name, profileID) }
        contentChanged(owner, profileID)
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
            let value = try setting.validate(raw)
            var (entries, user) = load(profileID)
            entries[name] = (entries[name] ?? []).filter { $0.first as? String != owner } + [[owner, value]]
            save(profileID, entries, user)
            recompute(name, profileID)
        case "clear":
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

    /// Chrome's `ProxyConfig`, checked, as Vane keeps it. PAC scripts and auto-detection need a
    /// resolver WebKit's proxy list cannot take; per-scheme servers need routing it lacks.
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
        case "pac_script", "auto_detect":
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

    /// `bypassList` as domains. Chrome's `<local>`, address ranges and ports have no equivalent.
    // ponytail: macOS may match a listed domain's subdomains too, where Chrome needs `*.`.
    nonisolated static func bypass(_ rules: [String: Any]) throws -> [String] {
        guard let raw = rules["bypassList"] else { return [] }
        guard let list = raw as? [String] else { throw ExtensionHost.Failure("Invalid bypassList.") }
        return try list.map { entry in
            var domain = entry.lowercased()
            if domain.hasPrefix("*.") { domain.removeFirst(2) } else if domain.hasPrefix(".") { domain.removeFirst() }
            guard !domain.isEmpty, domain.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else {
                throw ExtensionHost.Failure("Vane cannot use the proxy bypass rule \"\(entry)\".")
            }
            return domain
        }
    }

    nonisolated static func systemProxyEnabled() -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        return ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            .contains { (settings[$0] as? Int ?? 0) != 0 }
    }

    nonisolated static func configurations(_ value: [String: Any]) -> [ProxyConfiguration] {
        guard value["mode"] as? String == "fixed_servers", let rules = value["rules"] as? [String: Any],
              let server = try? server(rules), let port = NWEndpoint.Port(rawValue: UInt16(server.port)) else { return [] }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(server.host), port: port)
        var configuration = switch server.scheme {
        case "socks5": ProxyConfiguration(socksv5Proxy: endpoint)
        case "https": ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
        default: ProxyConfiguration(httpCONNECTProxy: endpoint)
        }
        configuration.excludedDomains = (try? bypass(rules)) ?? []
        return [configuration]
    }

    /// The profile's store, which its tabs and its extensions share.
    // Private windows belong to no profile (`Profile.incognito`), so they keep macOS's proxies;
    // diagnostics and docs say so. Chrome's incognito scopes are refused anyway.
    private static func applyProxy(_ profileID: UUID, _ value: Any) {
        let value = value as? [String: Any] ?? ["mode": "system"]
        proxies[profileID] = value["mode"] as? String == "system" ? nil : value
        ProfileManager.dataStore(for: profileID).proxyConfigurations = configurations(value)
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
          const setting = name => Object.freeze({
            get: (details, callback) => answer(ask('settings.get', {name, details: plain(details)}), callback),
            set: (details, callback) => answer(ask('settings.set', {name, details: plain(details)}).then(() => {}), callback),
            clear: (details, callback) => answer(ask('settings.clear', {name, details: plain(details)}).then(() => {}), callback),
            onChange: watched('settings.watch', () => ({name}), (listener, value) => listener(value))
          });
          // Only the settings Vane has; the rest of Chrome's stay absent.
          if (declared.has('privacy')) define(api, 'privacy', {network: {}, websites: {}, services: {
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
    /// fire and every `step`, or after 25 s, so a call never hangs.
    func watch(after: String?, every step: Duration = .seconds(25), _ value: () -> Any) async -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(25)
        while true {
            let current = value(), stamp = Self.stamp(current)
            let left = deadline - .now
            if stamp != after || left <= .zero { return ["stamp": stamp, "value": current] }
            await next(within: min(step, left))
        }
    }
}
