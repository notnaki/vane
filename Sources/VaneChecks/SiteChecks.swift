import vane
import VaneTools
import AppKit
import CryptoKit
import Security
import WebKit

extension ExternalApps {
    // MARK: - check

    /// The decision table, the key format and the store, proved without LaunchServices, a
    /// page or a window. Runs against a throwaway defaults suite that is deleted afterwards.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = [
            // What leaves, and what does not. The four in the second group are the ones a
            // prompt on ordinary browsing would come from.
            ("a meeting link is another app's", isExternal("zoommtg")),
            ("so is a Teams link", isExternal("msteams")),
            ("mailto: counts — Mail opens and the page stays put", isExternal("mailto")),
            ("and so does tel:", isExternal("tel")),
            ("a reverse-DNS scheme is still another app's", isExternal("com.example.helper")),
            ("scheme matching is case-insensitive", isExternal("ZoomMtg")),
            ("http is not", !isExternal("http")),
            ("https is not", !isExternal("https")),
            ("about: is not — about:blank is how every popup starts",
             !isExternal("about")),
            ("data: is not — a data url is a page, not an app", !isExternal("data")),
            ("blob: is not", !isExternal("blob")),
            ("javascript: is not, and must never be handed to the system",
             !isExternal("javascript")),
            ("file: is not", !isExternal("file")),
            ("an extension's own page is WebKit's, not another app's",
             !isExternal("webkit-extension")),
            ("…and so is Safari's spelling of it", !isExternal("safari-web-extension")),
            ("…whatever case WebKit hands it over in", !isExternal("WebKit-Extension")),
            ("a url with no scheme at all is not", !isExternal(nil) && !isExternal("")),
            ("the https-only interstitial's continue link is ours, not another app's",
             !isExternal(HTTPSOnly.insecureScheme)),

            // The decision.
            ("an app link nobody has answered for asks",
             decision(remembered: false, host: "example.com", scheme: "zoommtg") == .ask),
            ("…and opens once the site has said always",
             decision(remembered: true, host: "example.com", scheme: "zoommtg") == .open),
            ("a web link is refused rather than handed to the system",
             decision(remembered: false, host: "example.com", scheme: "https") == .refuse),
            ("…even if something had somehow remembered one",
             decision(remembered: true, host: "example.com", scheme: "javascript") == .refuse),
            ("a page with no host still asks",
             decision(remembered: false, host: "", scheme: "zoommtg") == .ask),
            ("…and asks again, because there is nothing to remember it against",
             decision(remembered: true, host: "", scheme: "zoommtg") == .ask),

            // The card's words.
            ("the card names the app", title(app: "Zoom", scheme: "zoommtg") == "Open \u{201C}Zoom\u{201D}?"),
            ("with nothing installed it says so instead of blaming the link",
             title(app: nil, scheme: "zoommtg") == "No app can open zoommtg links"),
            ("…and a blank name is no name",
             title(app: "  ", scheme: "ZOOMMTG") == "No app can open zoommtg links"),
            ("the body names the site that asked",
             body(host: "zoom.us", app: "Zoom")
                == "\u{201C}zoom.us\u{201D} wants to open this application."),
            ("a page with no host does not name an empty one",
             body(host: "", app: "Zoom") == "A page with an opaque origin wants to open this application."),
            ("with nothing installed the line does not promise an app is about to open",
             body(host: "zoom.us", app: nil)
                == "\u{201C}zoom.us\u{201D} linked to an app that isn\u{2019}t installed."),
            ("a blank name is no name in the body either, the way it is in the heading",
             body(host: "zoom.us", app: " ") == body(host: "zoom.us", app: nil)),
        ]

        let suite = "vane.check.apps.\(UUID())"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return out + [("scratch defaults suite is available", false)]
        }
        let real = defaults
        defaults = scratch
        defer { defaults = real; UserDefaults.dropScratchSuite(suite) }
        let profile = UUID()
        let scope = Scope(url: URL(string: "https://zoom.us"), profileID: profile)!
        allow(scope: scope, scheme: "ZoomMtg")
        out += [
            ("Always Allow remembers an exact origin", remembered(scope: scope, scheme: "zoommtg")),
            ("an HTTP origin cannot borrow HTTPS consent", !remembered(
                scope: Scope(url: URL(string: "http://zoom.us"), profileID: profile), scheme: "zoommtg")),
            ("a different port cannot borrow consent", !remembered(
                scope: Scope(url: URL(string: "https://zoom.us:8443"), profileID: profile), scheme: "zoommtg")),
            ("another profile cannot borrow consent", !remembered(
                scope: Scope(url: URL(string: "https://zoom.us"), profileID: UUID()), scheme: "zoommtg")),
            ("opaque origins cannot retain grants", { allow(scope: nil, scheme: "zoommtg"); return schemes(scope: nil).isEmpty }()),
        ]
        forget(scope: scope, scheme: "zoommtg")
        out.append(("revoking consent removes the launch grant", !remembered(scope: scope, scheme: "zoommtg")))
        return out
    }
}

extension CertificateTrust {
    // MARK: - check

    /// Runs against a throwaway defaults suite that is deleted afterwards; the user's real
    /// preferences are never read or written, and nothing here opens a socket or an alert.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.certcheck.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults
        defaults = scratch
        defer {
            defaults = real
            UserDefaults.dropScratchSuite(suite)
        }

        let profile = UUID(), otherProfile = UUID()
        let example = Scope(profileID: profile, host: "example.com", port: 443)!
        let otherPort = Scope(profileID: profile, host: "example.com", port: 8443)!
        let otherProfileScope = Scope(profileID: otherProfile, host: "example.com", port: 443)!
        let other = Scope(profileID: profile, host: "other.example", port: 443)!
        let neighbour = Scope(profileID: profile, host: "other.example.au", port: 443)!
        let subdomain = Scope(profileID: profile, host: "sub.other.example", port: 443)!
        let a = String(repeating: "a1", count: 32)   // stand-in fingerprints, 64 hex chars
        let b = String(repeating: "b2", count: 32)
        var out: [(String, Bool)] = []

        out.append(("an unvisited host is not trusted", !trusted(scope: example, fingerprint: a, fault: .selfSigned)))
        remember(scope: example, fingerprint: a, fault: .selfSigned, memory: nil)
        out.append(("a remembered exception reads back", trusted(scope: example, fingerprint: a, fault: .selfSigned)))
        out.append(("any remembered exception marks its scope for passwords, whatever it pins",
                    hasException(example) && !hasException(otherPort) && !hasException(otherProfileScope)))
        out.append(("host matching is case-insensitive",
                    Scope(profileID: profile, host: "EXAMPLE.com", port: 443) == example))
        // The whole point of pinning the fingerprint: a swapped certificate re-prompts.
        out.append(("the same certificate failing differently re-prompts",
                    !trusted(scope: example, fingerprint: a, fault: .revoked)
                    && !trusted(scope: example, fingerprint: a, fault: .hostname)))
        out.append(("a different certificate for the same host is NOT trusted",
                    !trusted(scope: example, fingerprint: b, fault: .selfSigned)))
        out.append(("an exception does not cross ports", !trusted(scope: otherPort, fingerprint: a, fault: .selfSigned)))
        out.append(("an exception does not cross profiles", !trusted(scope: otherProfileScope, fingerprint: a, fault: .selfSigned)))
        scratch.set(true, forKey: legacyPrefix + "example.com|" + a)
        out.append(("a legacy global exception fails closed", !trusted(scope: otherProfileScope, fingerprint: a, fault: .selfSigned)))
        let otherKey = key(scope: other, fingerprint: a, fault: .selfSigned)
        scratch.set(true, forKey: otherKey)
        out.append(("an unsealed exception written into preferences is ignored", !trusted(scope: other, fingerprint: a, fault: .selfSigned)))
        scratch.set(scratch.string(forKey: key(scope: example, fingerprint: a, fault: .selfSigned)), forKey: otherKey)
        out.append(("a seal copied to another site's key is ignored", !trusted(scope: other, fingerprint: a, fault: .selfSigned)))
        scratch.removeObject(forKey: otherKey)
        let realNow = now
        now = { realNow().addingTimeInterval(lifetime + 1) }
        out.append(("an exception lapses after a week", !trusted(scope: example, fingerprint: a, fault: .selfSigned)))
        now = realNow

        let privateMemory = Memory()
        remember(scope: example, fingerprint: b, fault: .selfSigned, memory: privateMemory)
        out.append(("a private exception stays out of persistent preferences",
                    trusted(scope: example, fingerprint: b, fault: .selfSigned, privateMemory: privateMemory.exceptions)
                    && !trusted(scope: example, fingerprint: b, fault: .selfSigned)))
        out.append(("a private exception does not cross tabs",
                    !trusted(scope: example, fingerprint: b, fault: .selfSigned, privateMemory: [])))

        remember(scope: other, fingerprint: b, fault: .selfSigned, memory: nil)
        remember(scope: Scope(profileID: otherProfile, host: "other.example", port: 443)!,
                 fingerprint: b, fault: .selfSigned, memory: nil)
        remember(scope: neighbour, fingerprint: a, fault: .selfSigned, memory: nil)
        remember(scope: subdomain, fingerprint: a, fault: .selfSigned, memory: nil)
        forget(host: "other.example", profileID: profile)
        out.append(("forget(host:) drops that profile's host exception", !trusted(scope: other, fingerprint: b, fault: .selfSigned)))
        out.append(("forget(host:) leaves another profile's decision alone",
                    trusted(scope: Scope(profileID: otherProfile, host: "other.example", port: 443)!,
                            fingerprint: b, fault: .selfSigned)))
        out.append(("forget(host:) does not eat a host that merely starts the same way",
                    trusted(scope: neighbour, fingerprint: a, fault: .selfSigned)))
        out.append(("forget(host:) does not eat a subdomain",
                    trusted(scope: subdomain, fingerprint: a, fault: .selfSigned)))
        out.append(("forget(host:) leaves unrelated hosts alone", trusted(scope: example, fingerprint: a, fault: .selfSigned)))
        forget(profile: otherProfile)
        out.append(("deleting a profile drops only that profile's certificate decisions",
                    !trusted(scope: Scope(profileID: otherProfile, host: "other.example", port: 443)!,
                             fingerprint: b, fault: .selfSigned)
                    && trusted(scope: example, fingerprint: a, fault: .selfSigned)))
        forgetAll()
        out.append(("a forgotten exception no longer marks its scope", !hasException(example)))
        out.append(("forgetAll drops everything",
                    !trusted(scope: example, fingerprint: a, fault: .selfSigned)
                    && !trusted(scope: subdomain, fingerprint: a, fault: .selfSigned)))

        let generation = UUID()
        out.append(("a newer navigation rejects a stale prompt answer",
                    !stillCurrent(generation: generation, currentGeneration: UUID(),
                                  sameWeb: true, sameWindow: true, visible: true)))
        out.append(("a replacement web view rejects a stale prompt answer",
                    !stillCurrent(generation: generation, currentGeneration: generation,
                                  sameWeb: false, sameWindow: true, visible: true)))
        out.append(("a moved or closed window rejects a stale prompt answer",
                    !stillCurrent(generation: generation, currentGeneration: generation,
                                  sameWeb: true, sameWindow: false, visible: true)))
        out.append(("a hidden requesting tab cannot accept a prompt answer",
                    !stillCurrent(generation: generation, currentGeneration: generation,
                                  sameWeb: true, sameWindow: true, visible: false)))
        out.append(("an unchanged visible request can accept its prompt answer",
                    stillCurrent(generation: generation, currentGeneration: generation,
                                 sameWeb: true, sameWindow: true, visible: true)))
        out.append(("an HTTP login lasts for the session, and is never written to the keychain",
                    loginCredential(user: "alice", password: "secret").persistence == .forSession))

        // Reason mapping: every status we claim to handle, and the generic ones that only
        // become specific once the leaf certificate is read.
        let expiredCert = Hints(expired: true)
        let futureCert = Hints(notYetValid: true)
        let selfSigned = Hints(selfSigned: true)
        out.append(("errSecCertificateExpired reads as expired",
                    fault(status: errSecCertificateExpired) == .expired))
        out.append(("errSecCertificateNotValidYet reads as not yet valid",
                    fault(status: errSecCertificateNotValidYet) == .notYetValid))
        out.append(("errSecHostNameMismatch reads as a hostname mismatch",
                    fault(status: errSecHostNameMismatch) == .hostname))
        out.append(("errSecCertificateRevoked reads as revoked",
                    fault(status: errSecCertificateRevoked) == .revoked))
        out.append(("errSecNotTrusted with a clean leaf reads as an unknown root",
                    fault(status: errSecNotTrusted) == .unknownRoot))
        out.append(("errSecCreateChainFailed reads as an unknown root",
                    fault(status: errSecCreateChainFailed) == .unknownRoot))
        out.append(("errSecNotTrusted on a self-signed leaf says self-signed, not unknown root",
                    fault(status: errSecNotTrusted, hints: selfSigned) == .selfSigned))
        out.append(("errSecNotTrusted on an expired leaf says expired",
                    fault(status: errSecNotTrusted, hints: expiredCert) == .expired))
        out.append(("errSecNotTrusted on a not-yet-valid leaf says not yet valid",
                    fault(status: errSecNotTrusted, hints: futureCert) == .notYetValid))
        // A specific status must not be overruled by a hint that also applies.
        out.append(("a hostname mismatch stays a hostname mismatch even on a self-signed leaf",
                    fault(status: errSecHostNameMismatch, hints: selfSigned) == .hostname))
        out.append(("an unrecognised status with nothing to go on admits it doesn’t know",
                    fault(status: -12345) == .unknown))

        out.append(("every fault gets its own wording",
                    Set(Fault.allCases.map(detail)).count == Fault.allCases.count))
        out.append(("no fault falls back to a generic “something is wrong”",
                    Fault.allCases.allSatisfy { detail($0).count > 40 }))
        out.append(("the expired message says expired", detail(.expired).contains("expired")))
        out.append(("the hostname message says it was issued for a different site",
                    detail(.hostname).contains("different site")))
        out.append(("the self-signed message says it signed itself",
                    detail(.selfSigned).contains("signed itself")))
        out.append(("the unknown-root message names interception",
                    detail(.unknownRoot).contains("intercepting")))
        out.append(("the revoked message says revoked", detail(.revoked).contains("revoked")))

        // Fingerprints of two different certificates must not collide, and the displayed
        // form has to be the same bytes the user can read off another tool.
        let der1 = Data([0x30, 0x01, 0x02]), der2 = Data([0x30, 0x01, 0x03])
        let f1 = SHA256.hash(data: der1).map { String(format: "%02x", $0) }.joined()
        let f2 = SHA256.hash(data: der2).map { String(format: "%02x", $0) }.joined()
        out.append(("a fingerprint is 64 hex characters", f1.count == 64))
        out.append(("different certificates fingerprint differently", f1 != f2))
        out.append(("the shown fingerprint is the same bytes, grouped",
                    spaced(f1).replacingOccurrences(of: " ", with: "") == f1
                    && spaced(f1).split(separator: " ").count == 32))
        // The whole file is dead code unless WebKit can find the delegate method. The Swift
        // async spelling of this requirement is `respondTo:`, not `didReceive:` — the wrong
        // name compiles, satisfies nothing, and WebKit then fails every bad certificate and
        // every HTTP login itself. This is the assertion that would have caught it.
        out.append(("Tab answers WebKit's authentication-challenge selector",
                    Tab.instancesRespond(to: NSSelectorFromString("webView:didReceiveAuthenticationChallenge:completionHandler:"))))
        return out
    }
}

extension SitePermissions {
    // MARK: - check
    package static func check() -> [(String, Bool)] {
        let suite = "vane.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults, oldPrivate = privateAnswers, oldOnce = onceAnswers
        let oldOwners = captureOwners
        defaults = scratch
        privateAnswers = [:]; onceAnswers = [:]; captureOwners = [:]
        defer {
            defaults = real
            privateAnswers = oldPrivate
            onceAnswers = oldOnce
            captureOwners = oldOwners
            UserDefaults.dropScratchSuite(suite)
        }
        let profile = UUID(), otherProfile = UUID(), privateTab = UUID()
        let secure = Scope(url: URL(string: "https://scoped.example/"), profileID: profile)!
        let insecure = Scope(url: URL(string: "http://scoped.example/"), profileID: profile)!
        let alternatePort = Scope(url: URL(string: "https://scoped.example:8443/"), profileID: profile)!
        let other = Scope(url: URL(string: "https://scoped.example/"), profileID: otherProfile)!
        let privateScope = Scope(url: URL(string: "https://scoped.example/"),
                                 profileID: profile, privateTabID: privateTab)!
        var results: [(String, Bool)] = []
        results.append(("an undecided origin is Ask", effective(scope: secure, type: .camera) == nil))
        remember(scope: secure, type: .camera, allow: true)
        results.append(("an Allow round-trips", remembered(scope: secure, type: .camera) == true))
        results.append(("host matching ignores case",
                        remembered(scope: Scope(url: URL(string: "https://SCOPED.example/"),
                                                profileID: profile)!, type: .camera) == true))
        results.append(("a grant stays on its URL scheme",
                        remembered(scope: insecure, type: .camera) == nil))
        results.append(("a grant stays on its URL port",
                        remembered(scope: alternatePort, type: .camera) == nil))
        results.append(("a grant stays in its profile",
                        remembered(scope: other, type: .camera) == nil))
        results.append(("an ordinary grant is not reused in a private tab",
                        remembered(scope: privateScope, type: .camera) == nil))
        remember(scope: privateScope, type: .microphone, allow: true)
        results.append(("a private grant stays in memory and in its tab",
                        remembered(scope: privateScope, type: .microphone) == true
                        && remembered(scope: secure, type: .microphone) == nil
                        && remembered(scope: Scope(url: URL(string: "https://scoped.example/"),
                                                   profileID: profile, privateTabID: UUID())!,
                                      type: .microphone) == nil
                        && !all(profileID: profile).contains { $0.what == "Microphone" }))
        forgetPrivate(tabID: privateTab)
        results.append(("closing a private tab forgets its grants",
                        remembered(scope: privateScope, type: .microphone) == nil))
        results.append(("default and explicit HTTPS ports are the same origin",
                        Scope(url: URL(string: "https://scoped.example:443"), profileID: profile) == secure))
        results.append(("opaque and file origins cannot be remembered",
                        Scope(url: URL(string: "file:///tmp/x"), profileID: profile) == nil))
        scratch.set(true, forKey: "sitePermission.camera.legacy.example")
        let legacy = Scope(url: URL(string: "https://legacy.example"), profileID: profile)!
        results.append(("legacy host-only Allows do not authorize an origin",
                        effective(scope: legacy, type: .camera) == nil))

        reset(scope: secure)
        remember(scope: secure, type: .cameraAndMicrophone, allow: true)
        results.append(("a pair Allow covers either device alone",
                        effective(scope: secure, type: .camera) == true
                        && effective(scope: secure, type: .microphone) == true))
        remember(scope: secure, type: .cameraAndMicrophone, allow: false)
        results.append(("a pair Block refuses either device alone",
                        effective(scope: secure, type: .camera) == false
                        && effective(scope: secure, type: .microphone) == false))
        reset(scope: secure)
        remember(scope: secure, type: .camera, allow: true)
        remember(scope: secure, type: .cameraAndMicrophone, allow: true)
        remember(scope: secure, type: .microphone, allow: false)
        results.append(("a microphone Block beats an explicit pair Allow",
                        effective(scope: secure, type: .cameraAndMicrophone) == false))
        remember(scope: secure, type: .microphone, allow: true)
        remember(scope: secure, type: .camera, allow: false)
        results.append(("a camera Block beats an explicit pair Allow",
                        effective(scope: secure, type: .cameraAndMicrophone) == false))
        reset(scope: secure)
        set(scope: secure, type: .camera, answer: true)
        set(scope: secure, type: .microphone, answer: true)
        results.append(("two single Allows grant the pair",
                        effective(scope: secure, type: .cameraAndMicrophone) == true))
        set(scope: secure, type: .camera, answer: false)
        results.append(("a single Block refuses the pair",
                        effective(scope: secure, type: .cameraAndMicrophone) == false))
        set(scope: secure, type: .camera, answer: nil)
        results.append(("Ask leaves a partially answered pair unanswered",
                        effective(scope: secure, type: .cameraAndMicrophone) == nil))
        remember(scope: secure, type: .cameraAndMicrophone, allow: true)
        set(scope: secure, type: .camera, answer: false)
        results.append(("panel Block splits and replaces a pair Allow",
                        remembered(scope: secure, type: .cameraAndMicrophone) == nil
                        && effective(scope: secure, type: .camera) == false
                        && effective(scope: secure, type: .microphone) == true))
        let listed = all(profileID: profile)
        results.append(("Privacy lists only this profile and the full origin",
                        listed.contains { $0.scope.origin == "https://scoped.example" && !$0.allowed }
                        && all(profileID: otherProfile).isEmpty))
        results.append(("Privacy grants have stable order and device labels",
                        listed.map(\.id) == listed.map(\.id).sorted()
                        && listed.contains { $0.what == "Microphone" }))
        results.append(("malformed permission keys are ignored",
                        parse(key: "sitePermission.v2.no-uuid.camera.https.443.example.com") == nil
                        && parse(key: "sitePermission.v2.\(profile).unsupported.https.443.example.com") == nil))
        remember(scope: alternatePort, type: .camera, allow: true)
        reset(scope: secure)
        results.append(("reset leaves other origins alone",
                        remembered(scope: alternatePort, type: .camera) == true))
        remember(scope: other, type: .camera, allow: true)
        resetAll(profileID: profile)
        results.append(("profile reset leaves other profiles alone",
                        remembered(scope: other, type: .camera) == true
                        && all(profileID: profile).isEmpty))
        resetAll()
        results.append(("global reset removes current and legacy grants",
                        all(profileID: otherProfile).isEmpty
                        && scratch.object(forKey: "sitePermission.camera.legacy.example") == nil))
        set(scope: secure, type: .popups, answer: true)
        results.append(("a Pop-ups Allow stays on its origin and is listed as Pop-ups",
                        effective(scope: secure, type: .popups) == true
                        && effective(scope: insecure, type: .popups) == nil
                        && all(profileID: profile).contains { $0.what == "Pop-ups" && $0.allowed }))
        remember(scope: secure, type: .cameraAndMicrophone, allow: true)
        set(scope: secure, type: .popups, answer: nil)
        results.append(("changing Pop-ups leaves a camera and microphone pair alone",
                        effective(scope: secure, type: .popups) == nil
                        && remembered(scope: secure, type: .cameraAndMicrophone) == true))
        resetAll()
        return results
    }
}

extension Popup {
    // MARK: - Checks

    package nonisolated static func check() -> [(String, Bool)] {
        func p(_ w: Double?, _ h: Double?, _ toolbars: Bool?, _ gesture: Bool,
               background: Bool = false) -> Placement {
            placement(width: w, height: h, toolbars: toolbars,
                      userInitiated: gesture, background: background)
        }

        return [
            ("a popup that asked for no size is a tab, and the user is taken to it",
             p(nil, nil, nil, true) == .tab(focus: true)),
            ("Google's 451×600 sign-in popup is a website window",
             p(451, 600, nil, true) == .window),
            ("a page that asks for no toolbars is a website window whatever size it named",
             p(nil, nil, false, true) == .window),
            ("…and toolbars it does want are no reason not to float a small one",
             p(451, 600, true, true) == .window),
            ("a popup nothing the user did asked for opens behind, not in front",
             p(nil, nil, nil, false) == .tab(focus: false)),
            ("…and never as a window, however small it asked to be",
             p(451, 600, false, false) == .tab(focus: false)),
            ("a window.open the size of a browser window is another page, so it is a tab",
             p(1400, 900, nil, true) == .tab(focus: true)),
            ("half a size is not a size", p(451, nil, nil, true) == .tab(focus: true)),
            ("the threshold is inclusive on both edges",
             p(Double(Look.popupWidth), Double(Look.popupHeight), nil, true) == .window),
            ("…and one pixel over it either way is a page",
             p(Double(Look.popupWidth) + 1, 600, nil, true) == .tab(focus: true)
                && p(451, Double(Look.popupHeight) + 1, nil, true) == .tab(focus: true)),
            ("a ⌘-clicked target=_blank stays behind the page it was clicked on",
             p(nil, nil, nil, true, background: true) == .tab(focus: false)),
            ("…and does not float, however much the page wanted a window",
             p(451, 600, false, true, background: true) == .tab(focus: false)),

            // The gesture flag itself. Both branches, on real objects: one that does not
            // answer to the SPI at all — the day WebKit renames it — and one that does and
            // says no. The version of this that asked KVC for the flag raised
            // NSUnknownKeyException on every popup there was, and no row could have caught
            // it, because an Objective-C exception is not something Swift can hold.
            ("with no gesture accessor to read, a popup is taken at its word",
             userInitiated(NSObject())),
            ("…and where there is one, its answer is the answer",
             userInitiated(GestureStub(answer: false)) == false
                && userInitiated(GestureStub(answer: true))),
            // A rename would quietly turn the popup blocker's toast back off. See `readsGesture`.
            ("this WebKit still answers the gesture accessor", readsGesture),

            // Where a floated popup lands in the stack, for the Little Vane / Peek case in
            // `TabStore.popup` — the one place a `.tab` placement is floated anyway.
            ("a website dialog comes to the front", takesFocus(.window)),
            ("a popup that asked for a tab in front floats in front",
             takesFocus(.tab(focus: true))),
            ("…and one that asked to stay behind stays behind, floating or not",
             takesFocus(.tab(focus: false)) == false),

            // ⇧⌘T. A sign-in window nobody chose to open is not a page anyone wants back.
            ("an ordinary tab closed with ⌘W is remembered for Reopen Closed Tab",
             TabStore.remembersClosed(keep: false, byScript: false, isPrivate: false)),
            ("a popup that closed itself is not",
             TabStore.remembersClosed(keep: false, byScript: true, isPrivate: false) == false),
            ("a favourite is not closed at all, so nothing is remembered for it",
             TabStore.remembersClosed(keep: true, byScript: false, isPrivate: false) == false),
            ("and a private tab is never written down anywhere",
             TabStore.remembersClosed(keep: false, byScript: false, isPrivate: true) == false),
            ("a tab moved to another Space was not closed, so nothing is remembered for it",
             TabStore.remembersClosed(keep: false, byScript: false, isPrivate: false, moving: true) == false),
        ]
    }
}

/// An object that answers to WebKit's gesture accessor, so `Popup.check` can drive the
/// branch that reads it as well as the branch that finds nothing to read. The name is the
/// SPI's, spelled out in `@objc` rather than in Swift, because that is the only part that
/// has to match.
private final class GestureStub: NSObject {
    let answer: Bool
    package init(answer: Bool) { self.answer = answer }
    @objc(_isUserInitiated) func gesture() -> Bool { answer }
}

extension DeveloperMode {
    package static func check() -> [(String, Bool)] {
        func u(_ s: String) -> URL { URL(string: s)! }
        var t: [String: Bool] = [:]
        var out: [(String, Bool)] = [
            ("localhost is local", isLocal(u("http://localhost:3000/"))),
            ("a .localhost subdomain is local", isLocal(u("http://api.localhost/"))),
            ("loopback is local", isLocal(u("http://127.0.0.1:8080/")) && isLocal(u("http://[::1]/"))),
            ("the LAN is not", !isLocal(u("http://192.168.1.1/"))),
            ("a real site is not", !isLocal(u("https://example.com/"))),
            ("local sites are on with nothing said", wants(u("http://localhost:3000/"), said: [:])),
            ("others are off with nothing said", !wants(u("https://example.com/"), said: [:])),
        ]
        set(false, for: u("http://localhost:3000/"), in: &t)
        out.append(("saying no to localhost is a row", t["localhost"] == false))
        out.append(("…and is honoured", !wants(u("http://localhost:3000/a"), said: t)))
        set(true, for: u("http://localhost:3000/"), in: &t)
        out.append(("saying the automatic answer removes the row", t.isEmpty))
        set(true, for: u("https://staging.example.com/x"), in: &t)
        out.append(("saying yes to a real site is a row", t == ["staging.example.com": true]))
        out.append(("…keyed by host, not page", wants(u("https://staging.example.com/y"), said: t)))
        return out
    }
}

extension ActAsChrome {
    package static func check() -> [(String, Bool)] {
        let chrome = chromeUA, firefox = Settings.userAgents.first { $0.name == "Firefox" }!.value
        let profile = UUID()
        defer { UserDefaults.vane.removeObject(forKey: key(profile)) }
        let site = URL(string: "https://Example.com/a")!, other = URL(string: "https://www.example.com/")!
        set("EXAMPLE.com", on: true, profileID: profile, isPrivate: false)
        let stored = UserDefaults.vane.stringArray(forKey: key(profile)) == ["example.com"]
        let exact = isOn(site, profileID: profile, isPrivate: false) && !isOn(other, profileID: profile, isPrivate: false)
        let privateApart = !isOn(site, profileID: profile, isPrivate: true)
        set("example.com", on: false, profileID: profile, isPrivate: false)
        set("p.test", on: true, profileID: profile, isPrivate: true)
        let privateNotPersisted = UserDefaults.vane.object(forKey: key(profile)) == nil
            && isOn(URL(string: "https://p.test/")!, profileID: UUID(), isPrivate: true)
        set("p.test", on: false, profileID: profile, isPrivate: true)
        return [
            ("act as chrome: off by default", !isOn(site, profileID: UUID(), isPrivate: false)),
            ("act as chrome: stored as the exact lowercased host", stored && exact),
            ("act as chrome: private windows keep their own, in memory", privateApart && privateNotPersisted),
            ("act as chrome: off again removes the key", UserDefaults.vane.object(forKey: key(profile)) == nil),
            ("act as chrome: on uses the Chrome identity", resolve(global: "S", siteOn: true, safari: "S") == chrome),
            ("act as chrome: off keeps the default", resolve(global: "S", siteOn: false, safari: "S") == "S"),
            ("act as chrome: a Develop override wins", resolve(global: firefox, siteOn: true, safari: "S") == firefox),
            ("act as chrome: the Chrome entry is a Chrome UA", chrome.contains(" Chrome/") && !chrome.contains("Version/")),
        ]
    }
}

extension Zoom {
    // MARK: - check

    /// Runs against a throwaway defaults suite that is deleted afterwards; the user's real
    /// preferences are never read or written, and nothing here needs a window server, a
    /// network, or a WKWebView.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.zoomcheck.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults
        defaults = scratch
        defer {
            defaults = real
            UserDefaults.dropScratchSuite(suite)
        }

        let p1 = UUID(), p2 = UUID()
        let example = URL(string: "https://example.com/page")!
        let www = URL(string: "https://www.example.com/other")!
        let news = URL(string: "https://news.example.com/")!
        var out: [(String, Bool)] = []

        // Default is 1.0 and is never written.
        out.append(("an unvisited site reads back as 100%", level(for: example, profile: p1) == 1.0))
        set(1.0, for: example, profile: p1)
        out.append(("setting a site to 100% stores NOTHING", sites(profile: p1).isEmpty))
        out.append(("...and the profile's key is not even created",
                    scratch.object(forKey: ProfileManager.defaultsKey("siteZoom", p1)) == nil))

        set(1.25, for: example, profile: p1)
        out.append(("a set level reads back", level(for: example, profile: p1) == 1.25))
        out.append(("the site now appears in the list", sites(profile: p1).map(\.host) == ["example.com"]))
        set(1.0, for: example, profile: p1)
        out.append(("setting a site back to 100% REMOVES its entry", sites(profile: p1).isEmpty))
        out.append(("...and it reads back as the 100% default", level(for: example, profile: p1) == 1.0))

        // Host keying: www is the same site, a deeper subdomain is not.
        set(1.5, for: example, profile: p1)
        out.append(("www.example.com shares example.com's level", level(for: www, profile: p1) == 1.5))
        set(2.0, for: www, profile: p1)
        out.append(("...in both directions", level(for: example, profile: p1) == 2.0))
        out.append(("the shared entry is stored once, under the bare host",
                    sites(profile: p1).map(\.host) == ["example.com"]))
        out.append(("a deeper subdomain keeps its own level", level(for: news, profile: p1) == 1.0))
        out.append(("host matching is case-insensitive",
                    level(for: URL(string: "https://EXAMPLE.COM/x")!, profile: p1) == 2.0))
        out.append(("a url with no host reads 100%",
                    level(for: URL(fileURLWithPath: "/tmp/x.html"), profile: p1) == 1.0))
        set(1.5, for: URL(fileURLWithPath: "/tmp/x.html"), profile: p1)
        out.append(("a url with no host stores nothing", sites(profile: p1).count == 1))
        // A hand-edited plist must not be able to make a page unusable.
        set(50, for: news, profile: p1)
        out.append(("an absurd level is clamped to the top of the ladder",
                    level(for: news, profile: p1) == 3.0))
        set(0.001, for: news, profile: p1)
        out.append(("...and to the bottom", level(for: news, profile: p1) == 0.5))
        set(Double.nan, for: news, profile: p1)
        out.append(("a NaN level is refused, leaving the old one", level(for: news, profile: p1) == 0.5))

        // Per-profile isolation.
        out.append(("another profile does not see the first profile's levels",
                    level(for: example, profile: p2) == 1.0 && sites(profile: p2).isEmpty))
        set(0.75, for: example, profile: p2)
        out.append(("the two profiles hold different levels for the same site",
                    level(for: example, profile: p1) == 2.0 && level(for: example, profile: p2) == 0.75))

        // Persistence round-trip: read the raw plist back through a separate defaults
        // object, which is what proves the value really left memory in a readable shape.
        let reread = UserDefaults(suiteName: suite)?
            .dictionary(forKey: ProfileManager.defaultsKey("siteZoom", p1)) ?? [:]
        out.append(("levels round-trip through UserDefaults as a host-keyed dictionary",
                    (reread["example.com"] as? NSNumber)?.doubleValue == 2.0))
        out.append(("the default profile stores under the unsuffixed key, like every other feature",
                    ProfileManager.defaultsKey("siteZoom", ProfileManager.defaultID) == "siteZoom"))

        // sites() ordering.
        set(1.5, for: URL(string: "https://zebra.example/")!, profile: p1)
        set(1.5, for: URL(string: "https://apple.example/")!, profile: p1)
        out.append(("sites() is sorted by host, not dictionary order",
                    sites(profile: p1).map(\.host) == ["apple.example", "example.com",
                                                       "news.example.com", "zebra.example"]))
        out.append(("sites() reports the stored level with each host",
                    sites(profile: p1).first { $0.host == "example.com" }?.level == 2.0))

        // forget semantics.
        set(1.25, for: URL(string: "https://example.com.au/")!, profile: p1)
        forget(host: "example.com", profile: p1)
        out.append(("forget(host:) drops that site", level(for: example, profile: p1) == 1.0))
        out.append(("forget(host:) does not eat a host that merely starts the same way",
                    level(for: URL(string: "https://example.com.au/")!, profile: p1) == 1.25))
        out.append(("forget(host:) does not eat a subdomain", level(for: news, profile: p1) == 0.5))
        out.append(("forget(host:) accepts the www form of the same site", {
            set(1.5, for: example, profile: p1)
            forget(host: "www.example.com", profile: p1)
            return level(for: example, profile: p1) == 1.0
        }()))
        set(1.5, for: example, profile: Profile.incognito.id)
        out.append(("a private window keeps its zoom across pages", level(for: www, profile: Profile.incognito.id) == 1.5))
        out.append(("a private zoom is never written down",
                    !scratch.dictionaryRepresentation().keys.contains { $0.contains(Profile.incognito.id.uuidString) }))
        forgetPrivate()
        out.append(("a private zoom goes with the last private window", level(for: example, profile: Profile.incognito.id) == 1.0))
        forgetAll(profile: p1)
        out.append(("forgetAll empties that profile", sites(profile: p1).isEmpty))
        out.append(("forgetAll leaves other profiles alone", level(for: example, profile: p2) == 0.75))

        set(1.75, for: news, profile: p1)
        forget(profile: p2)
        out.append(("forget(profile:) erases everything that profile stored",
                    sites(profile: p2).isEmpty && level(for: example, profile: p2) == 1.0))
        out.append(("forget(profile:) leaves the other profile untouched",
                    level(for: news, profile: p1) == 1.75))
        out.append(("forget(profile:) removes the key itself, leaving no empty dictionary behind",
                    scratch.object(forKey: ProfileManager.defaultsKey("siteZoom", p2)) == nil))

        return out
    }
}
