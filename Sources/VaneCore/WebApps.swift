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

    /// A fresh random id for every install, a re-add of the same site included: each gets its
    /// own sandbox container, which belongs to the signature that build was given. Vane
    /// records the site and profile each id was made for.
    public static func newBundleID() -> String {
        bundlePrefix + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// The id apps added before per-install ids used; re-adding the same site replaces that copy.
    public static func legacyBundleID(scope: URL, profile: String) -> String {
        let digest = SHA256.hash(data: Data((scope.absoluteString + "|" + profile).utf8))
        return bundlePrefix + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// A name that is safe as `~/Applications/<name>.app`.
    public static func fileName(_ name: String) -> String {
        // By scalar, as the disk reads it.
        let kept = FileName.withoutBidiControls(name).unicodeScalars
            .filter { !["/", ":", "\0"].contains($0) && !CharacterSet.newlines.contains($0) }
            .drop { FileName.hides($0) || CharacterSet.whitespaces.contains($0) }
        let cleaned = String(String(String.UnicodeScalarView(kept)).prefix(60)).trimmingCharacters(in: .whitespaces)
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

    /// A link to where this site signs in (accounts.google.com, login.example.com). It stays in
    /// the app, which has a login of its own; the site's other hosts open in the browser.
    /// `link`: the app's own link, whose server sent the page on to `url`. Then so does any site
    /// that is asked to sign the user in (OAuth, SAML) or to send them back here.
    public static func signsIn(_ url: URL, scope: URL, redirectedFrom link: URL? = nil) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        let site = [registrableDomain(scope.host?.lowercased() ?? "")]
        if let link, inScope(link, scope: scope) || signsIn(link, scope: scope), !names(link, host, site: site) {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if asksToSignIn(url) || query.contains(where: {
                cookieMatches($0.value.flatMap { URL(string: $0) }?.host ?? "", domains: site)
            }) { return true }
        }
        // A company's tile for another site (Slack in Gmail's app list) signs in there, not here.
        guard ["accounts", "login", "signin", "auth", "sso", "appleid", "idmsa"].contains(host.prefix { $0 != "." }),
              !url.path.hasSuffix("/initsso") else { return false }
        return cookieMatches(host, domains: cookieDomains(scopeHost: scope.host ?? ""))
    }

    /// An address that asks its site to sign someone in for another one (OAuth, SAML).
    public static func asksToSignIn(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { ["client_id", "SAMLRequest"].contains($0.name) } == true
    }

    /// Whether a link itself says where it goes on to (`/redirect?q=https://…`), which whoever
    /// wrote it chose, not the app's `site`.
    private static func names(_ link: URL, _ host: String, site: [String]) -> Bool {
        var text = link.absoluteString
        for _ in 0..<2 { text = text.removingPercentEncoding ?? text }
        text = text.lowercased()
        let own = site + [link.host?.lowercased() ?? ""]
        var rest = ""
        for part in text.components(separatedBy: "//").dropFirst() {
            let named = part.prefix { !"/\\?#&:".contains($0) }
            guard cookieMatches(String(named), domains: own) else { return true }
            rest += part.dropFirst(named.count)
        }
        return rest.contains(host)
    }

    /// The app's own `link` once a server sent it on to `url`: nil on its way to where the site
    /// signs in, unless it began there. Once it is at another site, that address instead, so
    /// nothing counts as a sign-in.
    public static func ownLink(_ link: URL, sentTo url: URL, scope: URL) -> URL? {
        if signsIn(url, scope: scope, redirectedFrom: link) { return signsIn(link, scope: scope) && signsIn(url, scope: scope) ? link : nil }
        return cookieMatches(url.host ?? "", domains: [registrableDomain(scope.host?.lowercased() ?? "")]) ? link : url
    }

    /// A link the app follows itself: into its scope, or to where the site signs in. On a page
    /// already outside the scope (the site moved, or signs in at a company's own login page)
    /// also one to the rest of that page's site, where the browser would not be signed in.
    public static func staysInApp(_ url: URL, scope: URL, page: URL?) -> Bool {
        if inScope(url, scope: scope) || signsIn(url, scope: scope) { return true }
        guard let page, !inScope(page, scope: scope) else { return false }
        return inScope(url, scope: origin(of: page))
    }

    public static func cookieMatches(_ cookieDomain: String, domains: [String]) -> Bool {
        var d = cookieDomain.lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        return domains.contains { d == $0 || d.hasSuffix("." + $0) }
    }

    /// The installed app whose scope matches, longest scope first. Each app has the login of
    /// the profile it was made from, so a tab's link only goes to one made from its own
    /// (`profile`): another profile's would open the page signed in as somebody else. nil for
    /// a link from another app, which belongs to no profile.
    public static func route(_ url: URL, apps: [(scope: URL, id: String, profile: String?)], profile: String? = nil) -> String? {
        apps.filter { app in inScope(url, scope: app.scope) && (profile == nil || app.profile == profile) }
            .max { rawPath($0.scope).count < rawPath($1.scope).count }?.id
    }

    /// What the title bar names for a page outside the app's scope, so the user can tell
    /// whose page it is (Chrome and Arc show the origin there too); nil inside the scope.
    public static func originLabel(_ url: URL?, scope: URL) -> String? {
        guard let url, !inScope(url, scope: scope) else { return nil }
        return hostLabel(url)
    }

    /// The page's host, or its scheme when it has none (`data:`, `about:`).
    /// A long host loses its front, so the domain at its end always shows.
    public static func hostLabel(_ url: URL?) -> String {
        if let host = url?.host, !host.isEmpty { return shortened(host) }
        return (url?.scheme?.lowercased()).map { $0 + ":" } ?? ""
    }

    static func shortened(_ host: String) -> String {
        host.count > 40 ? "…" + host.lowercased().suffix(40) : host.lowercased()
    }

    /// Who an alert(), confirm() or prompt() is from: the asking frame's own site, and the
    /// page it is embedded in when it isn't the page itself.
    public static func dialogTitle(host: String, mainFrame: Bool, page: URL?) -> String {
        let site = shortened(host)
        guard mainFrame else {
            let top = hostLabel(page)
            return "An embedded page" + (top.isEmpty ? "" : " on “\(top)”") + (site.isEmpty ? "" : " (from “\(site)”)") + " says"
        }
        return site.isEmpty ? "A page with an opaque origin says" : "\(site) says"
    }

    /// The dialog's text: long enough to read, but short enough that a page can't push the
    /// buttons off screen. Counted in Unicode scalars.
    public static func dialogText(_ message: String) -> String {
        let lines = message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let text = lines.prefix(24).joined(separator: "\n").unicodeScalars
        guard lines.count > 24 || text.count > 1024 else { return message }
        return String(text.prefix(1024)) + "…"
    }

    /// The text a page puts in prompt()'s field, as long as Chrome allows.
    public static func fieldText(_ text: String?) -> String { String((text ?? "").unicodeScalars.prefix(2000)) }

    /// Shown when a page takes the whole screen. It names the page, not who asked: WebKit does
    /// not say which frame did.
    public static func fullscreenNotice(_ page: URL?) -> String {
        let host = hostLabel(page)
        return "Full screen" + (host.isEmpty ? "" : " · Browsing \(host)") + " · Press Esc to exit"
    }

    /// The same for a page that took the pointer.
    public static func pointerNotice(_ page: URL?) -> String {
        let host = hostLabel(page)
        return "\(host.isEmpty ? "This page" : host) hid your pointer · Press Esc to show it"
    }

    // MARK: Search

    /// The words an app hands Vane to search for, with the engine chosen there. An `https` url
    /// since a sandboxed app may only open what the other declares; `.invalid` is never a site.
    static let searchHost = "search.vane.invalid"

    public static func searchRequest(_ text: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = searchHost; parts.path = "/"
        parts.queryItems = [URLQueryItem(name: "q", value: text)]
        return parts.url
    }

    public static func searchText(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == searchHost else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
    }

    // MARK: Dock badge

    public static let badgeMessage = "vaneBadge"

    /// `navigator.setAppBadge` and `clearAppBadge`. Vane's own tabs have no icon to put a number
    /// on, so there both are missing, which sites check for. WebKit has them switched off, and
    /// switched on it stops passing the number along once the page has opened a sign-in
    /// window. Page world, document start, main frame.
    /// ponytail: not in workers, where no script of ours runs.
    public static let badgeScript = #"""
        (() => {
          const handler = globalThis.webkit?.messageHandlers?.\#(badgeMessage);
          if (!globalThis.isSecureContext || !handler) return;
          const send = handler.postMessage.bind(handler), mine = navigator;
          const own = (value, name) => {
            if (value !== mine) throw new TypeError(`Failed to execute '${name}' on 'Navigator': Illegal invocation`);
          };
          const api = {
            async setAppBadge(contents = undefined) {
              own(this, 'setAppBadge');
              if (contents === undefined) return void send(null);
              const number = Math.trunc(+contents);
              if (!(number >= 0 && number <= Number.MAX_SAFE_INTEGER)) throw new TypeError("Failed to execute 'setAppBadge' on 'Navigator': Value is outside the 'unsigned long long' value range.");
              send(number);
            },
            async clearAppBadge() {
              own(this, 'clearAppBadge');
              send(0);
            },
          };
          Object.defineProperties(Navigator.prototype, Object.getOwnPropertyDescriptors(api));
        })();
        """#

    /// What the Dock icon shows for what the script sent, as Chrome's apps do: the number, up
    /// to 99, or a dot for none given. 0 clears it (nil), as does anything else.
    public static func badgeLabel(_ sent: Any) -> String? {
        if sent is NSNull { return "•" }
        guard let number = (sent as? NSNumber)?.doubleValue, number >= 1 else { return nil }
        return number > 99 ? "99+" : String(Int(number))
    }

    // ponytail: a two-level heuristic with the common second-level suffixes and hosting
    // domains, not the full public suffix list; good enough to pick which cookies to copy.
    static func registrableDomain(_ host: String) -> String {
        let labels = host.split(separator: ".").map(String.init)
        // Hosting domains: each subdomain is its own site. Azure's have a number and often a region too.
        if host.hasSuffix(".azurestaticapps.net") { return host }
        if let shared = sharedHosts.first(where: { host.hasSuffix("." + $0) }) {
            return labels.suffix(shared.split(separator: ".").count + 1).joined(separator: ".")
        }
        guard labels.count > 2, !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return host } // an IP address is whole
        let second = labels[labels.count - 2], tld = labels[labels.count - 1]
        let take = tld.count == 2 && ["co", "com", "org", "net", "ac", "gov", "edu", "or", "ne", "go"].contains(second) ? 3 : 2
        return labels.suffix(take).joined(separator: ".")
    }

    static let sharedHosts = ["github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev",
                              "workers.dev", "herokuapp.com", "web.app", "firebaseapp.com",
                              "appspot.com", "azurewebsites.net", "onrender.com", "fly.dev",
                              "glitch.me", "blogspot.com", "cloudfront.net", "myshopify.com",
                              "surge.sh"]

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

    /// The hand-off's cookies this app takes: only its own site's and that site's sign-in
    /// sites', the ones Vane copies (see `cookieDomains`).
    public static func decodeCookies(_ json: String, scope: URL) -> [HTTPCookie] {
        guard let host = scope.host, !host.isEmpty else { return [] }
        let domains = cookieDomains(scopeHost: host)
        return decodeCookies(json).filter { cookieMatches($0.domain, domains: domains) }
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
