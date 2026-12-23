import CryptoKit
import Foundation

/// Site web apps ("Add to Dock"): the rules Vane, the web-app host and the installer all
/// share. Pure, so they are compiled into all three and proved by unit tests.
/// See docs/superpowers/specs/2026-12-15-site-web-apps-design.md.
public enum WebAppRules {
    public static let bundlePrefix = "io.github.notnaki.vane.webapp."
    /// Info.plist keys of an installed web app.
    public static let startKey = "VaneWebAppStartURL"
    public static let scopeKey = "VaneWebAppScope"
    public static let versionKey = "VaneWebAppVersion"
    /// The one-shot cookie hand-off: a file in Vane's own (App Data–protected) temporary
    /// folder, opened in the new app so macOS lends it read access. Never in the environment
    /// or argv, which any same-user process can read for the app's whole life.
    public static let cookiesExtension = "vanewebappcookies"

    /// The manifest's scope (resolved against the manifest's own url, as the Web App
    /// Manifest spec does) when it is on the start url's origin and contains the start url;
    /// else the start url's origin.
    public static func scope(start: URL, manifestScope: String?, manifestURL: URL? = nil) -> URL {
        let origin = origin(of: start)
        if let manifestScope, let resolved = URL(string: manifestScope, relativeTo: manifestURL ?? start)?.absoluteURL,
           Self.origin(of: resolved) == origin, inScope(start, scope: resolved) {
            return resolved
        }
        return origin
    }

    /// Same scheme, host and port, and the path is inside the scope's path at a `/`
    /// boundary (`/app/` holds `/app/x` but not `/apple`). The host is compared whole, so
    /// `youtube.com.evil.com` never matches `youtube.com`; `..` is resolved first.
    public static func inScope(_ url: URL, scope: URL) -> Bool {
        guard let s = url.scheme?.lowercased(), s == scope.scheme?.lowercased(),
              let h = url.host?.lowercased(), h == scope.host?.lowercased(),
              effectivePort(url) == effectivePort(scope) else { return false }
        let path = rawPath(url), prefix = rawPath(scope)
        if prefix.hasSuffix("/") { return path.hasPrefix(prefix) }
        return path == prefix || path.hasPrefix(prefix + "/")
    }

    /// The percent-encoded path with its trailing slash kept (URL.path drops it) and dot
    /// segments removed.
    static func rawPath(_ url: URL) -> String {
        let path = URLComponents(url: url.standardized, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }

    /// Same site from the same profile → same app, so a reinstall keeps its data.
    public static func bundleID(scope: URL, profile: String) -> String {
        let digest = SHA256.hash(data: Data((scope.absoluteString + "|" + profile).utf8))
        return bundlePrefix + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// A name that is safe as `~/Applications/<name>.app`.
    public static func fileName(_ name: String) -> String {
        var cleaned = name.filter { !"/:\0".contains($0) && !$0.isNewline }
            .trimmingCharacters(in: .whitespaces)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = String(cleaned.prefix(60)).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Web App" : cleaned
    }

    /// Sites that sign in through another site, keyed by registrable domain. Copying only
    /// the site's own cookies would leave YouTube signed out on its next refresh.
    /// ponytail: a fixed list; detect sign-in hops from navigation if a site needs it.
    static let signInSites: [String: [String]] = {
        let google = ["google.com"], microsoft = ["microsoftonline.com", "live.com", "microsoft.com"]
        let apple = ["apple.com", "icloud.com"]
        return ["youtube.com": google, "gmail.com": google, "google.com": google,
                "office.com": microsoft, "live.com": microsoft, "outlook.com": microsoft,
                "microsoft.com": microsoft, "icloud.com": apple, "apple.com": apple]
    }()

    /// The registrable domain plus its sign-in sites.
    public static func cookieDomains(scopeHost: String) -> [String] {
        let site = registrableDomain(scopeHost.lowercased())
        var out = [site]
        for d in signInSites[site] ?? [] where !out.contains(d) { out.append(d) }
        return out
    }

    /// A link to where this site signs in (accounts.google.com, login.example.com). It stays
    /// in the app, which has a login of its own; the site's other hosts open in the browser.
    public static func signsIn(_ url: URL, scope: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              ["accounts", "login", "signin", "auth", "sso", "appleid", "idmsa"].contains(host.prefix { $0 != "." })
        else { return false }
        return cookieMatches(host, domains: cookieDomains(scopeHost: scope.host ?? ""))
    }

    public static func cookieMatches(_ cookieDomain: String, domains: [String]) -> Bool {
        var d = cookieDomain.lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        return domains.contains { d == $0 || d.hasSuffix("." + $0) }
    }

    /// The installed app whose scope matches, longest scope first; between equal scopes
    /// (the same site added from two profiles) the one made from `profile`.
    public static func route(_ url: URL, apps: [(scope: URL, id: String)], profile: String? = nil) -> String? {
        let mine: ((scope: URL, id: String)) -> Bool = { app in
            profile.map { app.id == bundleID(scope: app.scope, profile: $0) } ?? false
        }
        return apps.filter { inScope(url, scope: $0.scope) }
            .max { a, b in
                let la = rawPath(a.scope).count, lb = rawPath(b.scope).count
                return la != lb ? la < lb : (mine(b) && !mine(a))
            }?.id
    }

    // ponytail: a two-level heuristic with the common second-level suffixes, not the full
    // public suffix list; good enough to pick which cookies to copy.
    static func registrableDomain(_ host: String) -> String {
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2, !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return host } // an IP address is whole
        let second = labels[labels.count - 2], tld = labels[labels.count - 1]
        let take = tld.count == 2 && ["co", "com", "org", "net", "ac", "gov", "edu"].contains(second) ? 3 : 2
        return labels.suffix(take).joined(separator: ".")
    }

    static func origin(of url: URL) -> URL {
        var c = URLComponents()
        c.scheme = url.scheme?.lowercased(); c.host = url.host?.lowercased(); c.port = url.port
        c.path = "/"
        return c.url ?? url
    }

    static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil)
    }

    /// Whether a response is a file to save rather than a page: the server says so, or WebKit
    /// cannot show it. The same rule as Vane's own tabs.
    public static func downloads(_ response: URLResponse, canShow: Bool) -> Bool {
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        return !canShow || disposition.lowercased().hasPrefix("attachment")
    }

    // MARK: Cookie hand-off

    /// Cookies as JSON for the hand-off file: each a dictionary of HTTPCookie property keys,
    /// with dates as epoch seconds.
    public static func encodeCookies(_ cookies: [HTTPCookie]) -> String? {
        let list: [[String: String]] = cookies.map { cookie in
            var out: [String: String] = [:]
            for (key, value) in cookie.properties ?? [:] {
                if let date = value as? Date { out[key.rawValue] = String(date.timeIntervalSince1970) }
                else { out[key.rawValue] = "\(value)" }
            }
            return out
        }
        guard let data = try? JSONSerialization.data(withJSONObject: list) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func decodeCookies(_ json: String) -> [HTTPCookie] {
        guard let list = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: String]] else { return [] }
        return list.compactMap { dict in
            var props: [HTTPCookiePropertyKey: Any] = [:]
            for (key, value) in dict {
                let k = HTTPCookiePropertyKey(key)
                if k == .expires, let t = Double(value) { props[k] = Date(timeIntervalSince1970: t) }
                else { props[k] = value }
            }
            return HTTPCookie(properties: props)
        }
    }
}
