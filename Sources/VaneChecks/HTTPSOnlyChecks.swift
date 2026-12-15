import vane
import VaneCore
import AppKit
import WebKit

@MainActor extension HTTPSOnly {
    // MARK: - check

    /// Offline. Runs against a throwaway defaults suite that is deleted afterwards, so the
    /// user's real preference and exceptions are neither read nor written, and nothing here
    /// opens a socket, a window or an alert.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.httpsonly.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults
        let realIncognitoExceptions = incognitoExceptions
        incognitoExceptions = []
        defaults = scratch
        let realAttempts = attempts
        let realShowing = showing
        let realCommits = commits
        forgetLoopState()
        defer {
            defaults = real
            incognitoExceptions = realIncognitoExceptions
            attempts = realAttempts
            showing = realShowing
            commits = realCommits
            UserDefaults.dropScratchSuite(suite)
        }

        let p = ProfileManager.defaultID
        let other = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        func u(_ s: String) -> URL { URL(string: s)! }
        func up(_ s: String) -> String { upgrade(u(s), profileID: p)?.absoluteString ?? "<nil>" }

        var out: [(String, Bool)] = [
            ("an ordinary http url upgrades", up("http://example.com/a?b=1#c")
                == "https://example.com/a?b=1#c"),
            ("a bare http host upgrades", up("http://example.com") == "https://example.com"),
            ("an explicit :80 is dropped, not carried to https",
             up("http://example.com:80/x") == "https://example.com/x"),
            ("a non-default port is kept", up("http://example.com:8080/x")
                == "https://example.com:8080/x"),
            ("userinfo and the query survive the rewrite",
             up("http://a:b@example.com/p?q=1%20a") == "https://a:b@example.com/p?q=1%20a"),
            ("an already-https url is left alone", up("https://example.com") == "<nil>"),
            ("localhost is left alone", up("http://localhost:3000/x") == "<nil>"),
            ("a .localhost subdomain is left alone", up("http://api.localhost/x") == "<nil>"),
            ("127.0.0.1 is left alone", up("http://127.0.0.1:8080") == "<nil>"),
            ("the rest of 127/8 is left alone", up("http://127.13.0.9") == "<nil>"),
            ("10/8 is left alone", up("http://10.0.0.5") == "<nil>"),
            ("172.16/12 is left alone", up("http://172.16.4.1") == "<nil>"),
            ("the far end of 172.16/12 is left alone", up("http://172.31.255.254") == "<nil>"),
            ("172.15 and 172.32 are NOT private and do upgrade",
             up("http://172.15.0.1") == "https://172.15.0.1"
             && up("http://172.32.0.1") == "https://172.32.0.1"),
            ("192.168/16 is left alone", up("http://192.168.1.1") == "<nil>"),
            ("169.254/16 link-local is left alone", up("http://169.254.1.1") == "<nil>"),
            ("the ipv6 loopback is left alone", up("http://[::1]:8080/x") == "<nil>"),
            ("ipv6 unique-local is left alone", up("http://[fd00::1]/x") == "<nil>"),
            ("a .local mDNS name is left alone", up("http://printer.local/setup") == "<nil>"),
            ("a name merely ending in 'local' still upgrades",
             up("http://mylocal.com") == "https://mylocal.com"),
            ("a public ip literal does upgrade", up("http://93.184.216.34/") == "https://93.184.216.34/"),
            ("a non-http scheme is left alone", up("about:blank") == "<nil>"),
            ("file: is left alone", up("file:///tmp/x.html") == "<nil>"),
            ("mailto: is left alone", up("mailto:ada@example.com") == "<nil>"),
            ("data: is left alone", up("data:text/html,hi") == "<nil>"),
            ("an http url with no host is left alone", up("http:///nohost") == "<nil>"),
            ("the scheme test is case-insensitive", up("HTTP://Example.com") == "https://Example.com"),
        ]

        // Exceptions: round trip, exactness, and the per-profile wall.
        allow(host: "private.example", profileID: Profile.incognito.id)
        out.append(("an incognito HTTP exception remains usable during the session",
                    isExcepted(host: "private.example", profileID: Profile.incognito.id)))
        out.append(("an incognito HTTP exception never writes a visited host to preferences",
                    scratch.object(forKey: key(Profile.incognito.id)) == nil))
        forgetAll(profileID: Profile.incognito.id)
        out.append(("an unvisited host has no exception", isExcepted(host: "old.example", profileID: p) == false))
        allow(host: "old.example", profileID: p)
        out.append(("an exception reads back", isExcepted(host: "old.example", profileID: p)))
        out.append(("host matching is case-insensitive", isExcepted(host: "OLD.example", profileID: p)))
        out.append(("an excepted host stops upgrading", up("http://old.example/x") == "<nil>"))
        out.append(("an exception does not cover a subdomain",
                    isExcepted(host: "evil.old.example", profileID: p) == false
                    && up("http://evil.old.example") == "https://evil.old.example"))
        out.append(("an exception does not cover a host that merely ends the same way",
                    isExcepted(host: "notold.example", profileID: p) == false))
        out.append(("adding the same exception twice stores it once",
                    { allow(host: "old.example", profileID: p); return exceptions(profileID: p).count == 1 }()))
        out.append(("an exception in one profile does NOT apply in another",
                    isExcepted(host: "old.example", profileID: other) == false))
        out.append(("the other profile still upgrades that host",
                    upgrade(u("http://old.example"), profileID: other)?.absoluteString
                        == "https://old.example"))
        allow(host: "other.example", profileID: other)
        forget(host: "old.example", profileID: p)
        out.append(("forget(host:) drops that exception", isExcepted(host: "old.example", profileID: p) == false))
        out.append(("forget(host:) leaves the other profile alone",
                    isExcepted(host: "other.example", profileID: other)))
        allow(host: "a.example", profileID: p)
        allow(host: "b.example", profileID: p)
        forgetAll(profileID: p)
        out.append(("forgetAll(profileID:) empties that profile", exceptions(profileID: p).isEmpty))
        out.append(("forgetAll(profileID:) leaves other profiles alone",
                    isExcepted(host: "other.example", profileID: other)))
        forgetAll()
        out.append(("forgetAll() empties every profile",
                    exceptions(profileID: p).isEmpty && exceptions(profileID: other).isEmpty))

        // The preference.
        out.append(("https-only defaults to on, agreeing with password autofill", enabled))
        enabled = false
        out.append(("turning it off persists", enabled == false))
        out.append(("with it off, nothing is upgraded",
                    decide(url: u("http://example.com"), isMainFrame: true, profileID: p) == .allow))
        out.append(("upgrade() still answers with it off, because the switch is decide()'s job",
                    up("http://example.com") == "https://example.com"))
        enabled = true

        // decide(): the frame rule and the plain cases.
        forgetLoopState()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        out.append(("a main-frame http navigation is upgraded",
                    decide(url: u("http://example.com/"), isMainFrame: true, profileID: p, now: t0)
                        == .upgrade(u("https://example.com/"))))
        forgetLoopState()
        out.append(("a subframe is left alone",
                    decide(url: u("http://ads.example/"), isMainFrame: false, profileID: p, now: t0) == .allow))
        out.append(("an https navigation is allowed",
                    decide(url: u("https://example.com/"), isMainFrame: true, profileID: p, now: t0) == .allow))
        out.append(("localhost is allowed, not upgraded and not blocked",
                    decide(url: u("http://localhost:3000/"), isMainFrame: true, profileID: p, now: t0) == .allow))
        out.append(("a nil url is allowed rather than crashing",
                    decide(url: nil, isMainFrame: true, profileID: p, now: t0) == .allow))

        // The loop hazard. A site that answers https with a redirect back to http.
        forgetLoopState()
        let first = decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p, now: t0)
        let bounce = decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p,
                            now: t0.addingTimeInterval(0.4))
        out.append(("the first http hit at a host is upgraded",
                    first == .upgrade(u("https://loop.example/"))))
        out.append(("https bouncing straight back to http is BLOCKED, not upgraded again",
                    bounce == .block(u("http://loop.example/"))))
        out.append(("the bounce is detected across paths too, not just the identical url",
                    decide(url: u("http://loop.example/landing"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(0.6)) == .block(u("http://loop.example/landing"))))
        out.append(("a different host in the same moment is unaffected",
                    decide(url: u("http://fine.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(0.5)) == .upgrade(u("https://fine.example/"))))
        out.append(("after the window closes the host gets a fresh attempt",
                    decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(loopWindow + 1))
                        == .upgrade(u("https://loop.example/"))))

        // A successful upgrade is not a loop: once https commits, a second http visit
        // inside the loop window is upgraded again rather than blocked.
        forgetLoopState()
        _ = decide(url: u("http://ok.example/"), isMainFrame: true, profileID: p, now: t0)
        noteCommitted(u("https://ok.example/"), profileID: p)
        out.append(("a committed upgrade lets the next http visit upgrade again, not block",
                    decide(url: u("http://ok.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(2)) == .upgrade(u("https://ok.example/"))))
        _ = decide(url: u("http://ok2.example/"), isMainFrame: true, profileID: p, now: t0)
        noteCommitted(u("http://ok2.example/"), profileID: p)
        out.append(("only an https commit clears the attempt",
                    decide(url: u("http://ok2.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(1)) == .block(u("http://ok2.example/"))))
        // A page that commits and then scripts itself back to http is still caught.
        forgetLoopState()
        var bounced = false
        for i in 0..<4 {
            let at = t0.addingTimeInterval(Double(i) * 0.5)
            if decide(url: u("http://bounce.example/"), isMainFrame: true, profileID: p, now: at) != .upgrade(u("https://bounce.example/")) { bounced = true; break }
            noteCommitted(u("https://bounce.example/"), profileID: p, now: at)
        }
        out.append(("an https page that scripts itself back to http is blocked, not reloaded forever", bounced))

        // The second loop: rendering the interstitial is itself a navigation to that same
        // http url, and it must not be blocked in turn.
        forgetLoopState()
        _ = decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p, now: t0)
        let stop = decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p,
                          now: t0.addingTimeInterval(0.2))
        out.append(("blocking arms the interstitial's own load", stop == .block(u("http://loop.example/"))))
        out.append(("the interstitial's simulated request is let through, not blocked again",
                    decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(0.21)) == .allow))
        out.append(("the pass is one shot — the next real navigation blocks again",
                    decide(url: u("http://loop.example/"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(0.22)) == .block(u("http://loop.example/"))))
        out.append(("the pass is for that exact url only",
                    decide(url: u("http://loop.example/elsewhere"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(0.23)) == .block(u("http://loop.example/elsewhere"))))

        // The case that would false-positive a naive detector: the upgraded url legitimately
        // redirects somewhere else first, and only that third host comes back as http.
        forgetLoopState()
        let a = decide(url: u("http://a.example/"), isMainFrame: true, profileID: p, now: t0)
        // https://a.example → https://b.example: never seen as http, so nothing to decide.
        let viaHTTPS = decide(url: u("https://b.example/"), isMainFrame: true, profileID: p,
                              now: t0.addingTimeInterval(0.2))
        // …which then sends us to http://b.example. b was never upgraded, so upgrade it once.
        let b = decide(url: u("http://b.example/"), isMainFrame: true, profileID: p,
                       now: t0.addingTimeInterval(0.3))
        let bBounce = decide(url: u("http://b.example/"), isMainFrame: true, profileID: p,
                             now: t0.addingTimeInterval(0.4))
        out.append(("a hop through another https host is not mistaken for a loop",
                    a == .upgrade(u("https://a.example/")) && viaHTTPS == .allow
                    && b == .upgrade(u("https://b.example/"))))
        out.append(("only the host that actually came back on http is blocked",
                    bBounce == .block(u("http://b.example/"))))
        out.append(("blocking one host in a chain leaves the earlier hop unblocked",
                    { attempts[p]?["a.example"] = nil
                      return decide(url: u("http://a.example/"), isMainFrame: true, profileID: p,
                                    now: t0.addingTimeInterval(0.5))
                          == .upgrade(u("https://a.example/")) }()))
        // An excepted host must never reach the loop detector at all — it is .allow forever.
        forgetLoopState()
        allow(host: "kept.example", profileID: p)
        out.append(("an excepted host is allowed twice running, never blocked",
                    decide(url: u("http://kept.example/"), isMainFrame: true, profileID: p, now: t0) == .allow
                    && decide(url: u("http://kept.example/"), isMainFrame: true, profileID: p,
                              now: t0.addingTimeInterval(0.1)) == .allow))
        forgetAll()

        // An https attempt that fails at the connection, rather than redirecting back down.
        func fail(_ code: Int, _ domain: String = NSURLErrorDomain) -> NSError {
            NSError(domain: domain, code: code, userInfo: [:])
        }
        forgetLoopState()
        _ = decide(url: u("http://dead.example/x"), isMainFrame: true, profileID: p, now: t0)
        let offered = downgradeOffer(after: fail(NSURLErrorTimedOut), url: u("https://dead.example/x"),
                                     profileID: p, now: t0.addingTimeInterval(upgradeTimeout))
        out.append(("a timeout on a host we upgraded offers the original http url back",
                    offered == u("http://dead.example/x")))
        out.append(("the offer outlives the loop window — it cannot land before the timeout does",
                    upgradeTimeout > loopWindow && attemptHorizon > upgradeTimeout))
        out.append(("the offer arms the interstitial's own load",
                    decide(url: u("http://dead.example/x"), isMainFrame: true, profileID: p,
                           now: t0.addingTimeInterval(upgradeTimeout)) == .allow))
        out.append(("a refused connection also offers it",
                    downgradeOffer(after: fail(NSURLErrorCannotConnectToHost),
                                   url: u("https://dead.example/x"), profileID: p,
                                   now: t0.addingTimeInterval(1)) != nil))
        out.append(("a failed tls handshake also offers it",
                    downgradeOffer(after: fail(NSURLErrorSecureConnectionFailed),
                                   url: u("https://dead.example/x"), profileID: p,
                                   now: t0.addingTimeInterval(1)) != nil))
        out.append(("a bad CERTIFICATE does not — that is CertificateTrust's question, and it "
                    + "has a better answer than plaintext",
                    downgradeOffer(after: fail(NSURLErrorServerCertificateUntrusted),
                                   url: u("https://dead.example/x"), profileID: p,
                                   now: t0.addingTimeInterval(1)) == nil))
        out.append(("a dns failure does not — http would not resolve either",
                    downgradeOffer(after: fail(NSURLErrorCannotFindHost),
                                   url: u("https://dead.example/x"), profileID: p,
                                   now: t0.addingTimeInterval(1)) == nil))
        out.append(("an https failure on a host we never upgraded offers nothing",
                    downgradeOffer(after: fail(NSURLErrorTimedOut), url: u("https://other.example/"),
                                   profileID: p, now: t0.addingTimeInterval(1)) == nil))
        out.append(("an http failure offers nothing — there is nothing to fall back to",
                    downgradeOffer(after: fail(NSURLErrorTimedOut), url: u("http://dead.example/x"),
                                   profileID: p, now: t0.addingTimeInterval(1)) == nil))
        out.append(("the offer expires with the attempt",
                    downgradeOffer(after: fail(NSURLErrorTimedOut), url: u("https://dead.example/x"),
                                   profileID: p, now: t0.addingTimeInterval(attemptHorizon + 1)) == nil))
        allow(host: "dead.example", profileID: p)
        out.append(("an excepted host is never offered a downgrade it already has",
                    downgradeOffer(after: fail(NSURLErrorTimedOut), url: u("https://dead.example/x"),
                                   profileID: p, now: t0.addingTimeInterval(1)) == nil))
        forgetAll()
        out.append(("an upgraded request carries a shorter leash than the 60s default",
                    request(u("https://x.example")).timeoutInterval == upgradeTimeout))

        // The way back out.
        let target = u("http://plain.example/a?b=1&c=2")
        let s = sentinel(for: target)!
        let expected = (target: target, sentinel: s)
        out.append(("the current main-frame interstitial can continue",
                    continuationTarget(s, expected: expected, sourceURL: target, isMainFrame: true) == target))
        out.append(("an unrelated document or subframe cannot continue",
                    continuationTarget(s, expected: expected, sourceURL: u("https://other.example"), isMainFrame: true) == nil
                    && continuationTarget(s, expected: expected, sourceURL: target, isMainFrame: false) == nil))
        out.append(("sentinels are per rendering and require a pending interstitial",
                    continuationTarget(sentinel(for: target)!, expected: expected, sourceURL: target, isMainFrame: true) == nil
                    && continuationTarget(s, expected: nil, sourceURL: target, isMainFrame: true) == nil))
        out.append(("the sentinel reaches the internal navigation handler", !ExternalApps.isExternal(s.scheme)))

        // The interstitial. Two layers between a hostile address and the markup: Foundation
        // percent-encodes what is not legal in a url (angle brackets, quotes), and `escape`
        // catches what is legal and still meaningful in HTML — `&` above all, which would
        // otherwise break the continue link as well as being wrong.
        let hostile = URL(string: "http://evil.example/\"><script>alert(1)</script>?a=1&b=2",
                          encodingInvalidCharacters: true)!
        let hostileSentinel = sentinel(for: hostile)!
        let page = interstitial(for: hostile, sentinel: hostileSentinel)
        out.append(("the interstitial names the host", page.contains("evil.example")))
        out.append(("the interstitial says https is not supported",
                    page.contains("doesn’t support a secure connection")))
        out.append(("the interstitial adapts to dark mode", page.contains("prefers-color-scheme: dark")))
        out.append(("Go Back is the button", page.contains(">Go Back</button>")))
        out.append(("continuing is offered, worded as the risk it is",
                    page.contains("Continue to the insecure site")))
        out.append(("continuing is NOT the default action — it is a link under the button",
                    page.range(of: ">Go Back</button>")!.lowerBound
                        < page.range(of: "Continue to the insecure site")!.lowerBound))
        out.append(("a hostile url lands in the page as text, never as a tag",
                    !page.contains("<script>alert(1)</script>") && !page.contains("<script")
                    && page.contains("%3Cscript%3E")))
        out.append(("the ampersands in the url are escaped rather than left raw",
                    page.contains("a=1&amp;b=2") && !page.contains("a=1&b=2")))
        out.append(("the quote that would have closed the href never appears raw",
                    !page.contains("\">") || !page.contains("evil.example/\"")))
        out.append(("the continue link carries a sentinel for exactly this url",
                    page.contains(hostileSentinel.absoluteString)))
        out.append(("nothing hostile survives into the link attribute",
                    !page.contains("href=\"\(insecureScheme):http://")))
        out.append(("the interstitial has no script block of its own", !page.contains("<script")))

        // The upgrade re-issues the page's own request, not a bare GET of its url.
        let secure = URL(string: "https://form.example/submit")!
        var post = URLRequest(url: URL(string: "http://form.example/submit")!)
        post.httpMethod = "POST"
        post.httpBody = Data("q=1".utf8)
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let resent = request(upgrading: post, to: secure, from: "www.form.example")
        out.append(("an upgraded form post stays a POST, at the https url",
                    resent?.httpMethod == "POST" && resent?.url == secure))
        out.append(("…with the same body and headers",
                    resent?.httpBody == post.httpBody
                        && resent?.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded"))
        out.append(("…and the upgrade's shorter timeout", resent?.timeoutInterval == upgradeTimeout))
        var lost = post
        lost.httpBody = nil
        out.append(("a post whose body did not survive is not re-sent as something else",
                    request(upgrading: lost, to: secure, from: "form.example") == nil))
        var streamed = post
        streamed.httpBodyStream = InputStream(data: Data("q=1".utf8))
        out.append(("…nor one whose body is a one-shot stream", request(upgrading: streamed, to: secure, from: "form.example") == nil))
        out.append(("a plain link stays a GET, from any site",
                    request(upgrading: URLRequest(url: post.url!), to: secure, from: "evil.example")?.httpMethod == "GET"))
        out.append(("a cross-site form post is not re-sent with same-site cookies",
                    request(upgrading: post, to: secure, from: "evil.example") == nil))
        out.append(("…nor one from a frame with no host (opaque or unknown source)",
                    request(upgrading: post, to: secure, from: nil) == nil
                        && request(upgrading: post, to: secure, from: "") == nil))
        out.append(("same site: the host itself, and a sibling subdomain",
                    sameSite("form.example", secure) && sameSite("login.form.example", secure)))
        out.append(("…but not a sibling under a shared registry label",
                    !sameSite("a.co.uk", URL(string: "https://b.co.uk/")!)))
        out.append(("…nor an address literal that shares its last octets",
                    !sameSite("10.168.0.1", URL(string: "https://192.168.0.1/")!)))
        out.append(("…nor a host that merely starts with the same name",
                    !sameSite("form.example", URL(string: "https://form.example.evil/")!)))
        enabled = true
        let refusedProfile = UUID()
        let refused = URL(string: "http://form.example/submit")!
        _ = decide(url: refused, isMainFrame: true, profileID: refusedProfile, now: t0)
        let refusal = refuseUnsendable(refused, profileID: refusedProfile)
        out.append(("a refused form's error page names the http url it was going to",
                    refusal.userInfo[NSURLErrorFailingURLErrorKey] as? URL == refused))
        out.append(("…and is allowed to load there, once",
                    decide(url: refused, isMainFrame: true, profileID: refusedProfile, now: t0) == .allow))
        out.append(("…and the attempt is forgotten, so the next visit upgrades rather than blocks",
                    decide(url: refused, isMainFrame: true, profileID: refusedProfile, now: t0) == .upgrade(secure)))
        forgetLoopState(profileID: refusedProfile)
        return out
    }
}
