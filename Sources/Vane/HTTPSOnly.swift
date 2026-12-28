import AppKit
import CryptoKit
import WebKit
import VaneCore

/// HTTPS-only browsing. Every plain-http main-frame navigation is retried over https, and
/// when https genuinely is not on offer the tab stops on an interstitial instead of quietly
/// loading the page in the clear.
///
/// This is the other half of a promise Vane already makes: `Tab.secureHost` refuses to fill
/// or save a password on anything but https. A browser that will not autofill over http but
/// will happily render the login form over http is telling the user two different things. So
/// the default here is ON — off is a real preference, on is the one that agrees with the
/// rest of the app.
///
/// ponytail: no probing, no HSTS preload list, no "try https, silently fall back" like
/// Chrome's HTTPS-First. We upgrade and let WebKit fail; failing is the point, because a
/// silent fallback is exactly the downgrade this is meant to stop. Ceiling: the user pays
/// one connection timeout on a genuinely http-only host — see `check()`'s notes and the
/// timings in the harness.
@MainActor package enum HTTPSOnly {

    /// Swapped out under `check()` so assertions never touch the user's real preferences.
    package static var defaults: UserDefaults = .vane

    // MARK: - The preference

    /// ponytail: one global switch, not per profile like `Blocker.enabled(for:)`. "Some profiles
    /// browse in the clear" is not a thing anyone wants; the *exceptions* are what needs to
    /// be per profile, and they are. Upgrade path if that is ever wrong: the same
    /// `ProfileManager.defaultsKey` trick used below.
    package static var enabled: Bool {
        get { defaults.object(forKey: "httpsOnly") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "httpsOnly") }
    }

    // MARK: - Exceptions

    /// One key per profile holding a list of hosts, rather than one key per (profile, host)
    /// the way `CertificateTrust` does it. Per-profile isolation is then structural — there
    /// is no prefix sweep that could reach into another profile's keys — and deleting a
    /// profile is one `removeObject`.
    package nonisolated static let exceptionsKey = "httpsOnlyExceptions"
    package static var incognitoExceptions: [String] = []

    package static func key(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey(exceptionsKey, profileID)
    }

    /// Stored as host → "expiry|HMAC", sealed like certificate exceptions with a key only this
    /// app's keychain holds, and lasting as long (a week). Anything else writing Vane's
    /// preferences cannot add one, and an old unsealed list is simply not read
    ///.
    private static func seal(_ host: String, profileID: UUID, until expiry: Int) -> String {
        "\(expiry)|" + Data(HMAC<SHA256>.authenticationCode(for: Data("\(key(profileID))|\(host)|\(expiry)".utf8),
                                                           using: LocalSecret.key("https-only-exceptions"))).base64EncodedString()
    }

    private static func stored(_ profileID: UUID) -> [String: String] {
        let now = CertificateTrust.now().timeIntervalSince1970
        return ((defaults.dictionary(forKey: key(profileID)) as? [String: String]) ?? [:]).filter { host, value in
            guard let bar = value.firstIndex(of: "|"), let expiry = Int(value[..<bar]), Double(expiry) > now else { return false }
            return seal(host, profileID: profileID, until: expiry) == value
        }
    }

    package static func exceptions(profileID: UUID = ProfileManager.activeProfileID) -> [String] {
        profileID == Profile.incognito.id ? incognitoExceptions : stored(profileID).keys.sorted()
    }

    package static func isExcepted(host: String, profileID: UUID = ProfileManager.activeProfileID) -> Bool {
        exceptions(profileID: profileID).contains(canonical(host))
    }

    /// Only ever called from the branch where the user clicked through the interstitial *and*
    /// then through the alert. Never inferred from a failure, a redirect, or a retry — the
    /// whole point of `CertificateTrust`'s discipline is that nothing but a person saying yes
    /// can write one of these.
    package static func allow(host: String, profileID: UUID = ProfileManager.activeProfileID) {
        let h = canonical(host)
        guard !h.isEmpty else { return }
        defer { SiteChanges.shared.bump() }     // an open Privacy pane lists these
        if profileID == Profile.incognito.id {
            if !incognitoExceptions.contains(h) { incognitoExceptions.append(h) }
            return
        }
        var all = stored(profileID)
        all[h] = seal(h, profileID: profileID,
                      until: Int(CertificateTrust.now().timeIntervalSince1970 + CertificateTrust.lifetime))
        defaults.set(all, forKey: key(profileID))
    }

    /// Exact host, never a suffix match: an exception for `example.com` must not cover
    /// `evil.example.com`, and forgetting one must not take the other down with it.
    package static func forget(host: String, profileID: UUID = ProfileManager.activeProfileID) {
        let h = canonical(host)
        defer { SiteChanges.shared.bump() }
        if profileID == Profile.incognito.id { incognitoExceptions.removeAll { $0 == h }; return }
        var all = stored(profileID)
        all[h] = nil
        defaults.set(all, forKey: key(profileID))
    }

    /// nil profile means every profile — what the "forget everything" menu item wants.
    package static func forgetAll(profileID: UUID? = nil) {
        defer { SiteChanges.shared.bump() }
        guard let profileID else {
            incognitoExceptions = []
            for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(exceptionsKey) {
                defaults.removeObject(forKey: k)
            }
            return
        }
        if profileID == Profile.incognito.id { incognitoExceptions = []; return }
        defaults.removeObject(forKey: key(profileID))
    }

    nonisolated static func canonical(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasSuffix(".") { h.removeLast() }                          // "localhost." is localhost
        return h
    }

    // MARK: - The upgrade

    /// http → https, or nil when there is nothing to do: a scheme that is not http, a host
    /// with no certificate to have (loopback, LAN, mDNS), or a host the user has excepted.
    ///
    /// Pure in the sense that matters — no network, no alerts, no navigation — though it does
    /// read the stored exceptions. `enabled` is deliberately *not* consulted here; whether
    /// the feature is on is `decide`'s question, and keeping it out makes this assertable
    /// either way round.
    package static func upgrade(_ url: URL, profileID: UUID = ProfileManager.activeProfileID) -> URL? {
        guard url.scheme?.lowercased() == "http" else { return nil }
        guard let host = url.host, !host.isEmpty else { return nil }
        guard !isLocal(host) else { return nil }
        guard !isExcepted(host: host, profileID: profileID) else { return nil }
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        c.scheme = "https"
        // An explicit :80 survives the scheme change and points https at the cleartext port,
        // which never answers. Dropping it is the only reading of "upgrade this" that works.
        if c.port == 80 { c.port = nil }
        return c.url
    }

    /// Hosts where https is not a reasonable thing to ask for. `Search.scheme(for:)` asks
    /// this same test — the address bar sends `localhost`, `printer.local` and
    /// `192.168.1.1` to http on purpose, and it would be absurd for it to choose http and
    /// this to immediately overrule it.
    /// A public page can't point Vane's own fetches (icons, offline images) at a LAN or
    /// loopback host; a page that is itself local can.
    package nonisolated static func reachesLocal(_ target: URL?, from pageHost: String?) -> Bool {
        isLocal(target?.host() ?? "") && !isLocal(pageHost ?? "")
    }

    package nonisolated static func isLocal(_ host: String) -> Bool {
        let h = canonical(host)
        if h == "localhost" || h.hasSuffix(".localhost") { return true }
        if h == "local" || h.hasSuffix(".local") { return true }         // mDNS / Bonjour
        // A name with no dot (`nas`, `raspberrypi`) is one the network gave out; no public
        // certificate can hold it. By its first letter, since `0x8080808` is an address.
        if h.first?.isLetter == true, !h.contains("."), !h.contains(":") { return true }
        if let v4 = ipv4(h) {
            switch (v4[0], v4[1]) {
            case (127, _), (0, _): return true                           // 127.0.0.0/8, and 0.0.0.0 reaches this Mac
            case (10, _): return true                                    // 10.0.0.0/8
            case (172, 16...31): return true                             // 172.16.0.0/12
            case (192, 168): return true                                 // 192.168.0.0/16
            case (169, 254): return true                                 // link-local, no cert ever
            default: return false
            }
        }
        if h.hasPrefix("::ffff:"), ipv4(String(h.dropFirst(7))) != nil { return isLocal(String(h.dropFirst(7))) }
        var v6 = in6_addr()
        if h.contains(":"), inet_pton(AF_INET6, String(h.prefix { $0 != "%" }), &v6) == 1 {    // ipv6 literal, any spelling; zone id (%en0) dropped
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {   // IPv4-mapped
                return isLocal(b[12...].map(String.init).joined(separator: "."))
            }
            if b[0..<15].allSatisfy({ $0 == 0 }), b[15] <= 1 { return true }       // :: and ::1
            if b[0] == 0xfe, b[1] & 0xc0 == 0x80 { return true }                    // fe80::/10 link-local
            if b[0] & 0xfe == 0xfc { return true }                                  // fc00::/7 unique-local
        }
        return false
    }

    /// Any form the resolver accepts ("127.1", "0x7f.0.0.1", "2130706433"), as it is what
    /// URLSession and WebKit connect to.
    nonisolated private static func ipv4(_ host: String) -> [Int]? {
        var addr = in_addr()
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == "x") }),
              inet_aton(host, &addr) == 1 else { return nil }
        let n = UInt32(bigEndian: addr.s_addr)
        return [Int(n >> 24), Int(n >> 16 & 0xff), Int(n >> 8 & 0xff), Int(n & 0xff)]
    }

    // MARK: - The redirect loop

    /// The thing that actually goes wrong. A site that answers https with a 301 back to http
    /// turns naive "upgrade every http navigation" into an infinite bounce: we upgrade, it
    /// downgrades, we upgrade. So every upgrade is written down, and an http navigation to a
    /// host we *just* sent to https is not an upgrade candidate — it is proof that https on
    /// that host does not work, and it goes to the interstitial.
    /// When each host was last sent to https. Two different questions are asked of it, with
    /// two different windows — see `loopWindow` and `attemptHorizon`.
    ///
    /// Shared only within a browsing session: each profile and incognito have independent
    /// histories, so a probe host cannot observe another session's upgrade attempts.
    package static var attempts: [UUID: [String: Date]] = [:]

    /// Short on purpose. A redirect back to http comes back inside one round trip; a user who
    /// types the same http address again a minute later deserves a fresh attempt rather than
    /// being told forever that the site is broken.
    package static let loopWindow: TimeInterval = 10

    /// How long an upgrade stays attributable to us. Longer than `loopWindow` because the
    /// other question — "did this https failure come from something we did?" — cannot be
    /// answered until the connection gives up, and giving up takes `upgradeTimeout`.
    package static let attemptHorizon: TimeInterval = 60

    /// Measured, and the reason this exists: `http://93.184.215.14/` upgrades to https, and
    /// port 443 is silently dropped rather than refused, so URLSession's 60-second default
    /// runs all the way out. Sixty seconds of nothing is a hang, not an error. Fifteen is
    /// long enough for a slow handshake on a bad connection and short enough to still feel
    /// like a browser. ponytail: one constant, no adaptive anything.
    package static let upgradeTimeout: TimeInterval = 15

    /// What the caller should load for an upgrade. The only reason this is not just
    /// `URLRequest(url:)` at the call site is the timeout.
    package static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = upgradeTimeout
        return r
    }

    /// The page's own request, sent again at the https url: method, body and headers kept,
    /// so a form posted to an http address is posted over https rather than turned into a
    /// GET of the same url. nil when the body did not survive to here — WebKit hands a file
    /// upload over as a stream, or not at all — because sending it again would post
    /// different data from what the user submitted.
    ///
    /// Also nil for a body sent from another site, or from a frame with no host at all.
    /// Vane re-issues the request as its own load, which has no initiating page, so WebKit
    /// may attach SameSite=Lax/Strict cookies a cross-site post would never have carried —
    /// a CSRF defence undone by the upgrade. `sourceHost` is the posting frame's origin host.
    package static func request(upgrading original: URLRequest, to url: URL, from sourceHost: String?) -> URLRequest? {
        var r = original
        r.url = url
        if original.mainDocumentURL == original.url { r.mainDocumentURL = url }
        r.timeoutInterval = upgradeTimeout
        switch (original.httpMethod ?? "GET").uppercased() {
        case "GET", "HEAD": return r
        default:
            guard sameSite(sourceHost, url) else { return nil }
            return original.httpBodyStream == nil && original.httpBody != nil ? r : nil
        }
    }

    /// Whether a frame on `sourceHost` posting to `target` is same-site, so may be re-sent
    /// with the cookies it would have carried. Scheme and port ignored, as WebKit's SameSite
    /// test does. Both approximations of the registrable domain must agree, so either one's
    /// blind spot (`a.co.uk`/`b.co.uk` for `Peek`, address literals for `TidyTabs`) reads
    /// as cross-site — a false "cross-site" only costs a refused resend.
    package nonisolated static func sameSite(_ sourceHost: String?, _ target: URL) -> Bool {
        guard let host = sourceHost?.lowercased(), !host.isEmpty,
              let targetHost = target.host()?.lowercased(), !targetHost.isEmpty else { return false }
        if host == targetHost { return true }
        var source = URLComponents()
        source.scheme = "https"
        source.host = host
        guard let sourceURL = source.url, Peek.sameSite(sourceURL, target) else { return false }
        return TidyTabs.registrableDomain(host) == TidyTabs.registrableDomain(targetHost)
    }

    /// A form that cannot be sent again over https: nothing is sent, the attempt is
    /// forgotten (a later visit is an ordinary upgrade, not a bounce), and the error page
    /// that says so is allowed to load at the http url it names.
    package static func refuseUnsendable(_ url: URL, profileID: UUID = ProfileManager.activeProfileID) -> NSError {
        if let host = url.host { attempts[profileID]?[canonical(host)] = nil }
        showing[profileID] = url.absoluteString
        return NSError(domain: NSURLErrorDomain, code: NSURLErrorAppTransportSecurityRequiresSecureConnection,
                       userInfo: [NSURLErrorFailingURLErrorKey: url,
                                  NSLocalizedDescriptionKey: "This form was going to be sent without encryption. HTTPS-Only mode stopped it, and Vane could not send it again securely. Nothing was sent."])
    }

    /// Explicit downloads bypass navigation policy. Upgrade before WebKit sends either
    /// the initial request or a fresh retry, with the same local and profile exceptions.
    /// An HTTP download this profile's HTTPS-Only policy would upgrade, so must not fetch as-is.
    package static func blocksDownload(_ url: URL, profileID: UUID) -> Bool {
        enabled && upgrade(url, profileID: profileID) != nil
    }

    package static func downloadRequest(_ url: URL, profileID: UUID) -> URLRequest {
        guard enabled, let secure = upgrade(url, profileID: profileID) else { return URLRequest(url: url) }
        return request(secure)
    }

    /// The second loop, and the one that is easy to miss. `loadSimulatedRequest` — how the
    /// interstitial (and `ErrorPage`) gets rendered at the failing url — is a real navigation
    /// and comes straight back through `decidePolicyFor`. Without this latch, `.block` renders
    /// a page whose own load is blocked, which renders a page whose own load is blocked.
    /// Measured, not theorised: the harness caught it by never finding the link on the page.
    package static var showing: [UUID: String] = [:]

    package static func forgetLoopState(profileID: UUID? = nil) {
        guard let profileID else { attempts = [:]; showing = [:]; commits = [:]; return }
        attempts[profileID] = nil
        commits[profileID] = nil
        showing[profileID] = nil
    }

    private static func recentlyUpgraded(_ host: String, profileID: UUID, now: Date) -> Bool {
        guard let at = attempts[profileID]?[canonical(host)] else { return false }
        // An attempt dated ahead of the clock (it was set back) is not a bounce happening now.
        return at <= now && now.timeIntervalSince(at) < loopWindow
    }

    private static func noteUpgrade(_ host: String, profileID: UUID, now: Date) {
        attempts[profileID] = (attempts[profileID] ?? [:]).filter { now.timeIntervalSince($0.value) < attemptHorizon }
        attempts[profileID, default: [:]][canonical(host)] = now
    }

    /// The address to load for what was typed, and whether https is Vane's choice there, not the
    /// user's: for a name with no scheme. If https fails for that one load (`downgradeOffer`), a
    /// site that is only on http is offered there instead of ending in "refused the connection".
    /// One the user already said yes to opens there; one that asked for https only never does.
    package static func typed(_ input: String, target: URL, profileID: UUID) -> (url: URL, upgraded: Bool) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard target.scheme == "https", !text.lowercased().hasPrefix("https:"),
              Search.isExplicitNavigation(text), Search.address(text) == target,
              let host = target.host, !CertificateTrust.isHSTS(host, profileID: profileID) else { return (target, false) }
        if isExcepted(host: host, profileID: profileID),
           var c = URLComponents(url: target, resolvingAgainstBaseURL: false) {
            c.scheme = "http"
            return (c.url ?? target, false)
        }
        return (target, true)
    }

    /// The upgrade worked: an https document for the host committed, after any redirects.
    /// Forget the attempt, so the next http visit to that host is a fresh upgrade rather
    /// than mistaken for a bounce. A real loop never commits — it redirects before that.
    /// A page that commits and then bounces itself back to http by script does commit, so a
    /// host that commits this often inside the loop window keeps its attempt and gets blocked.
    /// `upgraded`: the hosts sent to https on the way. One that only redirects (`example.com` to
    /// `www`, a site to its sign-in) answered as well, and never commits a page of its own.
    package static func noteCommitted(_ url: URL?, upgraded: Set<String> = [],
                                      profileID: UUID = ProfileManager.activeProfileID, now: Date = .now) {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host else { return }
        for key in upgraded.union([canonical(host)]) { noteCommitted(host: key, profileID: profileID, now: now) }
    }

    private static func noteCommitted(host key: String, profileID: UUID, now: Date) {
        let recent = (commits[profileID]?[key] ?? []).filter { $0 <= now && now.timeIntervalSince($0) < loopWindow } + [now]
        commits[profileID, default: [:]][key] = recent
        // Every https host ever committed would otherwise stay here for the whole session.
        if commits[profileID]?.count ?? 0 > 256 {
            commits[profileID] = commits[profileID]?.filter { now.timeIntervalSince($0.value.last ?? .distantPast) < loopWindow }
        }
        if recent.count < 3 { attempts[profileID]?[key] = nil }
    }
    package static var commits: [UUID: [String: [Date]]] = [:]

    /// The other half of "stop and ask". A redirect back to http is only one way https can
    /// be unavailable; the commoner one is that nothing answers on 443 at all. When an
    /// upgrade *we* made fails at the connection, the honest page to show is the same
    /// interstitial — otherwise the user gets "the secure connection failed" and no way to
    /// reach the exception, which is a dead end rather than a choice.
    ///
    /// Returns the original http url to show the interstitial for, or nil to let `ErrorPage`
    /// handle it as usual. `typed`: the load that failed is the one `typed` upgraded.
    package static func downgradeOffer(after error: Error, url: URL, typed: Bool = false,
                               profileID: UUID = ProfileManager.activeProfileID,
                               now: Date = .now) -> URL? {
        let e = error as NSError
        // Deliberately narrow. A bad *certificate* is `CertificateTrust`'s question and it
        // has a better answer than plaintext; a DNS failure means http will not work either;
        // an http status is not a connection failure at all.
        guard e.domain == NSURLErrorDomain,
              [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
               NSURLErrorSecureConnectionFailed, NSURLErrorNetworkConnectionLost].contains(e.code)
        else { return nil }
        guard url.scheme?.lowercased() == "https", let host = url.host,
              !isExcepted(host: host, profileID: profileID) else { return nil }
        if typed {
            // A site that has shown a page on https since Vane started is down, not only on http.
            guard commits[profileID]?[canonical(host)] == nil else { return nil }
            // One that never answered would keep you waiting as long again on http.
            guard enabled || e.code != NSURLErrorTimedOut else { return nil }
        } else {
            guard let at = attempts[profileID]?[canonical(host)], now.timeIntervalSince(at) < attemptHorizon else { return nil }
        }
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        c.scheme = "http"
        guard let http = c.url else { return nil }
        if enabled || !typed { showing[profileID] = http.absoluteString }     // the interstitial's own load must get through
        return http
    }

    // MARK: - The decision

    package enum Decision: Equatable {
        /// Let WebKit get on with it.
        case allow
        /// Cancel and load this instead.
        case upgrade(URL)
        /// Cancel and show `interstitial(for:)` at this url. https is not available here.
        case block(URL)
    }

    /// The whole policy, with the WebKit types factored out so it can be asserted offline.
    /// `now` is injected for the same reason.
    /// `portal`: this tab is following the captive-portal check to the network's login page.
    /// `fresh`: this tab has not sent the host to https itself, so it cannot be a bounce.
    /// `clicked`: a link the user clicked asks again; only a page that keeps committing and
    /// coming back is a loop then.
    package static func decide(url: URL?, isMainFrame: Bool,
                       profileID: UUID = ProfileManager.activeProfileID,
                       portal: Bool = false, fresh: Bool = false, clicked: Bool = false,
                       now: Date = .now) -> Decision {
        guard let url else { return .allow }
        // One shot, spent immediately: the interstitial we just asked for is allowed to load
        // at the url it is about, and nothing else is.
        if showing[profileID] == url.absoluteString { showing[profileID] = nil; return .allow }
        // A Wi-Fi login page is http by nature. Only the tab following the check gets it, so a
        // network that fakes a portal can't turn HTTPS-Only off for everything else.
        guard enabled, isMainFrame, !portal else { return .allow }
        guard let up = upgrade(url, profileID: profileID) else { return .allow }
        guard let host = url.host else { return .allow }
        // We already sent this host to https and here it is back on http. Stop.
        let looping = (commits[profileID]?[canonical(host)] ?? [])
            .filter { now.timeIntervalSince($0) < loopWindow }.count >= 3
        if !fresh, !clicked || looping, recentlyUpgraded(host, profileID: profileID, now: now) {
            showing[profileID] = url.absoluteString
            return .block(url)
        }
        noteUpgrade(host, profileID: profileID, now: now)
        return .upgrade(up)
    }

    /// ponytail: main frame only. Cancelling a subresource or an iframe would break the page
    /// with nowhere to put the explanation, and WebKit already blocks mixed content on an
    /// https page — which, once this is on, is every page.
    static func decide(_ action: WKNavigationAction,
                       profileID: UUID = ProfileManager.activeProfileID,
                       portal: Bool = false, fresh: Bool = false, now: Date = .now) -> Decision {
        decide(url: action.request.url,
               isMainFrame: action.targetFrame?.isMainFrame ?? false,
               profileID: profileID, portal: portal, fresh: fresh,
               // Vane loads the upgrade itself, so a redirect of it never reads as a click.
               clicked: action.navigationType == .linkActivated, now: now)
    }

    // MARK: - The way back out

    /// The interstitial has no script bridge — it is loaded with `loadSimulatedRequest` into
    /// an ordinary web view. So "continue" is a navigation to a scheme nothing else claims,
    /// which comes straight back through `decide`.
    ///
    package nonisolated static let insecureScheme = "x-vane-insecure"

    /// A fresh capability for this rendering, retained only by its tab.
    package static func sentinel(for url: URL) -> URL? {
        guard let body = url.absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: insecureScheme + ":" + UUID().uuidString + ":" + body)
    }

    package static func continuationTarget(_ url: URL, expected: (target: URL, sentinel: URL)?,
                                   sourceURL: URL?, isMainFrame: Bool) -> URL? {
        guard let expected, isMainFrame, url == expected.sentinel,
              sourceURL == expected.target else { return nil }
        return expected.target
    }

    /// The second gate: an alert before an exception is written. The alert and the
    /// interstitial's markup live in VaneTools (`HTTPSOnlyPrompts`), reached through
    /// `ToolsHooks`; only a user click or a failed https attempt gets here, never a frame.
    @discardableResult
    static func confirmAndRemember(_ url: URL,
                                   profileID: UUID = ProfileManager.activeProfileID) -> Bool {
        ToolsHooks.httpsOnlyConfirm(url, profileID)
    }

    /// `web`: the view it is about to load in. The page on screen there now ends up behind the
    /// interstitial, unless it is this same address, so `canGoBack` alone would say no too often.
    package static func interstitial(for url: URL, sentinel: URL, in web: WKWebView? = nil) -> String {
        let leaves = web?.backForwardList.currentItem.map { $0.url != url } ?? false
        return ToolsHooks.httpsOnlyInterstitial(url, sentinel, web.map { $0.canGoBack || leaves } ?? true)
    }
}
