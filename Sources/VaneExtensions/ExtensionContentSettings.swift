import Foundation
import vane

/// `chrome.contentSettings` for system WebKit, which has none, over Vane's site permissions
/// (Permissions.swift): camera, microphone, location, notifications and pop-ups. An extension's
/// rule wins over the user's own answer for the sites it matches, as in Chrome, and goes when
/// the extension clears it, stops or is removed (`ExtensionChromeSettings.isActive`). The
/// settings Vane has no per-site switch for answer `get` with what Vane always does and refuse
/// `set`. Private windows keep the user's own answers. Vendor resources remain unchanged.
// ponytail: a new rule applies to the next request; capture or a location watch already
// granted keeps running until the page asks again.
@MainActor enum ExtensionContentSettings {
    nonisolated static let permission = "contentSettings"
    /// What Vane does on every site, for the settings it cannot change per site.
    nonisolated static let fixed: [String: String] = [
        "javascript": "allow", "images": "allow", "cookies": "allow", "sound": "allow", "fullscreen": "allow",
        "mouselock": "allow", "clipboard": "ask", "automaticDownloads": "allow", "plugins": "block",
        "unsandboxedPlugins": "block", "autoVerify": "block"
    ]
    nonisolated static func values(_ kind: SitePermissions.Kind) -> [String] {
        kind == .popups ? ["allow", "block"] : ["allow", "block", "ask"]
    }

    struct Rule: Codable, Equatable {
        let owner: String, type: String, pattern: String, setting: String
    }

    /// A content-settings pattern: `<all_urls>`, or `scheme://host[:port]/*` with `*` or
    /// `*.` wildcards. Paths other than `/*` are refused: Vane decides by site.
    struct Pattern: Equatable {
        let scheme: String?, host: String?, subdomains: Bool, port: Int?

        init?(_ text: String) {
            if text == "<all_urls>" { scheme = nil; host = nil; subdomains = false; port = nil; return }
            guard let split = text.range(of: "://") else { return nil }
            let scheme = text[..<split.lowerBound].lowercased()
            guard ["*", "http", "https"].contains(scheme) else { return nil }
            var rest = text[split.upperBound...]
            let path = rest.firstIndex(of: "/").map { rest[$0...] } ?? ""
            guard ["", "/", "/*"].contains(path) else { return nil }
            rest = rest[..<(rest.firstIndex(of: "/") ?? rest.endIndex)]
            var host = String(rest).lowercased(), port: Int?
            if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") {
                let text = host[host.index(after: colon)...]
                host = String(host[..<colon])
                if text != "*" {
                    guard let number = Int(text), (0...65535).contains(number) else { return nil }
                    port = number
                }
            } else if scheme != "*" {
                port = scheme == "https" ? 443 : 80
            }
            guard !host.isEmpty else { return nil }
            self.scheme = scheme == "*" ? nil : scheme
            self.port = port
            if host == "*" { self.host = nil; subdomains = false; return }
            subdomains = host.hasPrefix("*.")
            if subdomains { host.removeFirst(2) }
            if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            guard !host.isEmpty, !host.contains("*") else { return nil }
            self.host = host
        }

        func matches(_ scope: SitePermissions.Scope) -> Bool {
            (scheme == nil || scheme == scope.scheme) && (port == nil || port == scope.port)
                && (host == nil || scope.host == host || subdomains && scope.host.hasSuffix("." + host!))
        }

        /// The more specific pattern wins, as in Chrome: host, then scheme, then port.
        var rank: [Int] { [host == nil ? 0 : subdomains ? 1 : 2, host?.count ?? 0, scheme == nil ? 0 : 1, port == nil ? 0 : 1] }
    }

    static var defaults: UserDefaults { ExtensionChromeSettings.defaults }
    private static var cache: [UUID: [Rule]] = [:]

    private static func key(_ profileID: UUID) -> String { ProfileManager.defaultsKey("extensionContentSettings", profileID) }

    static func rules(_ profileID: UUID) -> [Rule] {
        if let rules = cache[profileID] { return rules }
        let rules = defaults.data(forKey: key(profileID)).flatMap { try? JSONDecoder().decode([Rule].self, from: $0) } ?? []
        cache[profileID] = rules
        return rules
    }

    private static func save(_ profileID: UUID, _ rules: [Rule]) {
        cache[profileID] = rules
        if rules.isEmpty { defaults.removeObject(forKey: key(profileID)) }
        else { defaults.set(try? JSONEncoder().encode(rules), forKey: key(profileID)) }
        changed(profileID)
    }

    /// Site Controls and pages' `Notification.permission` show the new answers.
    static func changed(_ profileID: UUID) {
        SiteChanges.shared.bump()
        WebNotifications.permissionChanged()
    }

    static func removed(owner: String, profileID: UUID) {
        let rules = rules(profileID)
        if rules.contains(where: { $0.owner == owner }) { save(profileID, rules.filter { $0.owner != owner }) }
    }

    /// The running extensions' setting for a site, if any matches.
    static func setting(_ scope: SitePermissions.Scope, _ type: String) -> String? {
        guard scope.privateTabID == nil else { return nil }
        var best: (rank: [Int], setting: String)?
        for rule in rules(scope.profileID) where rule.type == type && ExtensionChromeSettings.isActive(rule.owner, scope.profileID) {
            guard let pattern = Pattern(rule.pattern), pattern.matches(scope) else { continue }
            // Later rules win ties: the latest set.
            if best.map({ !pattern.rank.lexicographicallyPrecedes($0.rank) }) ?? true { best = (pattern.rank, rule.setting) }
        }
        return best?.setting
    }

    /// `SitePermissions.effective`'s answer when an extension decides it: `.some(nil)` is Ask.
    static func forced(scope: SitePermissions.Scope, type: SitePermissions.Kind,
                       effective: (SitePermissions.Kind) -> Bool?) -> Bool?? {
        if type == .cameraAndMicrophone {
            guard setting(scope, "camera") != nil || setting(scope, "microphone") != nil else { return nil }
            let camera = effective(.camera), microphone = effective(.microphone)
            return .some(camera == false || microphone == false ? false : camera == true && microphone == true ? true : nil)
        }
        guard let value = setting(scope, type.rawValue) else { return nil }
        return .some(value == "allow" ? true : value == "block" ? false : nil)
    }

    /// `content.get|set|clear` with `{type, details}`.
    static func answer(_ operation: String, _ arguments: [String: Any], owner: String, profileID: UUID) throws -> Any {
        let type = arguments["type"] as? String ?? ""
        let details = arguments["details"] as? [String: Any] ?? [:]
        // Names Chrome's API doesn't have.
        let kind = SitePermissions.Kind(rawValue: type).flatMap { [.cameraAndMicrophone, .localFonts, .windowManagement, .midi, .midiSysex].contains($0) ? nil : $0 }
        guard kind != nil || fixed[type] != nil else { throw ExtensionHost.Failure("Unknown content type \(type).") }
        if details["incognito"] as? Bool == true || details["scope"] as? String == "incognito_session_only" {
            throw ExtensionHost.Failure("You do not have permission to access incognito preferences.")
        }
        if let scope = details["scope"], scope as? String != "regular" { throw ExtensionHost.Failure("Invalid scope.") }
        switch operation {
        case "get":
            guard let raw = details["primaryUrl"] as? String, let url = URL(string: raw), url.scheme != nil else {
                throw ExtensionHost.Failure("The URL \"\(details["primaryUrl"] ?? "")\" is invalid.")
            }
            guard let kind else { return ["setting": fixed[type]!] }
            // Vane decides only for http and https sites; it never grants anything elsewhere.
            guard let scope = SitePermissions.Scope(url: url, profileID: profileID) else { return ["setting": "block"] }
            let answer = SitePermissions.effective(scope: scope, type: kind)
            return ["setting": answer == true ? "allow" : answer == false || kind == .popups ? "block" : "ask"]
        case "set":
            guard let kind else { throw ExtensionHost.Failure("Vane cannot change the \(type) setting; it always uses \(fixed[type]!).") }
            guard let text = details["primaryPattern"] as? String, Pattern(text) != nil else {
                throw ExtensionHost.Failure("The pattern \"\(details["primaryPattern"] ?? "")\" is invalid.")
            }
            if let secondary = details["secondaryPattern"], secondary as? String != "<all_urls>" {
                throw ExtensionHost.Failure("Vane decides by the page's own site only, so secondaryPattern must be <all_urls>.")
            }
            if details["resourceIdentifier"] != nil { throw ExtensionHost.Failure("Invalid resource identifier.") }
            guard let setting = details["setting"] as? String, values(kind).contains(setting) else {
                throw ExtensionHost.Failure("The setting \"\(details["setting"] ?? "")\" is not valid for \(type).")
            }
            let rule = Rule(owner: owner, type: type, pattern: text, setting: setting)
            save(profileID, rules(profileID).filter { !($0.owner == owner && $0.type == type && $0.pattern == text) } + [rule])
        case "clear":
            guard kind != nil else { return NSNull() }
            save(profileID, rules(profileID).filter { !($0.owner == owner && $0.type == type) })
        default:
            throw ExtensionHost.Failure("Vane does not answer contentSettings.\(operation).")
        }
        return NSNull()
    }

    // Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `reply`, `define` and `declared`.
    nonisolated static let script = #"""
        if (declared.has('contentSettings')) {
          const settings = {};
          for (const type of ['autoVerify', 'automaticDownloads', 'camera', 'clipboard', 'cookies', 'fullscreen', 'images', 'javascript',
                              'location', 'microphone', 'mouselock', 'notifications', 'plugins', 'popups', 'sound', 'unsandboxedPlugins']) {
            const call = (op, details) => ask('settings.content.' + op, {type, details: details === undefined ? {} : JSON.parse(JSON.stringify(details))});
            settings[type] = Object.freeze({
              get: (details, callback) => answer(call('get', details), callback),
              set: (details, callback) => answer(call('set', details).then(() => {}), callback),
              clear: (details, callback) => answer(call('clear', details).then(() => {}), callback),
              // Chrome lists identifiers for plugins only, which no longer exist.
              getResourceIdentifiers: callback => reply(callback, undefined)
            });
          }
          define(api, 'contentSettings', settings);
        }
        """#
}
