import AppKit
import CryptoKit
import Security
import SwiftUI
import WebKit

/// The one place a bad certificate can be got past, and the HTTP auth prompt that lives in
/// the same delegate method. Without this, `WKNavigationDelegate` never answers a challenge
/// at all: a self-signed host is a dead end with an error page, and a Basic-auth realm is a
/// 401 the user can do nothing about.
///
@MainActor package enum CertificateTrust {

    /// Challenges have no frame information. Only the current main-frame HTTPS
    /// destination may offer an exception; an invalid background connection fails closed.
    static func shouldPrompt(host: String, port: Int, navigationURL: URL?) -> Bool {
        guard let navigationURL, navigationURL.scheme?.lowercased() == "https",
              let destinationHost = navigationURL.host else { return false }
        return destinationHost.lowercased() == host.lowercased()
            && (navigationURL.port ?? 443) == (port > 0 ? port : 443)
    }

    /// A proxy's challenge comes from the system's own proxy settings, not from the page, so it
    /// is always offered; a server's only for the main document's own origin.
    static func shouldOfferLogin(_ space: URLProtectionSpace, navigationURL: URL?) -> Bool {
        if space.isProxy() { return true }
        guard let navigationURL,
              let scheme = space.protocol?.lowercased(), ["http", "https"].contains(scheme),
              navigationURL.scheme?.lowercased() == scheme,
              navigationURL.host?.lowercased() == space.host.lowercased() else { return false }
        let defaultPort = scheme == "http" ? 80 : 443
        return (navigationURL.port ?? defaultPort) == (space.port > 0 ? space.port : defaultPort)
    }

    /// Swapped out under `check()` so assertions never touch the user's real preferences.
    private static var defaults: UserDefaults = .vane

    /// v1 keys contained only a hostname and fingerprint. They are deliberately never read:
    /// treating one as a v2 decision would silently spread it to every profile and port.
    private static let legacyPrefix = "certException."
    /// v3 values are sealed (see `seal`); v2's plain `true` is never read either.
    private static let prefix = "certException.v3."
    /// As in Chrome: "visit anyway" lasts a week, then the warning comes back.
    static let lifetime: TimeInterval = 7 * 24 * 3600
    static var now: () -> Date = Date.init

    /// "expiry|HMAC" with a key only this app's keychain holds: an entry written into
    /// Vane's preferences by anything else is not an exception Vane made, and is ignored.
    private static func seal(_ key: String, until expiry: Int) -> String {
        "\(expiry)|" + Data(HMAC<SHA256>.authenticationCode(for: Data("\(key)|\(expiry)".utf8),
                                                           using: LocalSecret.key("cert-exceptions"))).base64EncodedString()
    }

    private static func unsealed(_ key: String) -> Bool {
        guard let value = defaults.string(forKey: key), let bar = value.firstIndex(of: "|"),
              let expiry = Int(value[..<bar]), Double(expiry) > now().timeIntervalSince1970 else { return false }
        return seal(key, until: expiry) == value
    }

    package struct Scope: Hashable, Codable, Sendable {
        let profileID: UUID
        let host: String
        let port: Int

        init?(profileID: UUID, host: String, port: Int) {
            let host = host.lowercased()
            guard !host.isEmpty else { return nil }
            self.profileID = profileID
            self.host = host
            self.port = port > 0 ? port : 443
        }

        var display: String { port == 443 ? host : "\(host):\(port)" }
    }

    @MainActor private final class Memory: NSObject {
        var exceptions: Set<String> = []
        var generation = UUID()
        var clientChallenge: UUID?
        /// What this tab let through on a certificate exception. A frame from one of these is
        /// never a password origin, as an excepted main frame is not either.
        var excepted: Set<Scope> = []
        var prompt: StyledAlert?
        weak var window: NSWindow?
        /// Sheets you turned down (sign-in, certificate warning, client certificate), by kind
        /// and server, with the input they were answered with. A page that requests or
        /// navigates there again on its own gets no sheet; your next click or key press does.
        var refused: [String: TimeInterval] = [:]
    }
    private static let memories = NSMapTable<Tab, Memory>.weakToStrongObjects()
    private static let clientSession = ClientCertificates.Session()

    /// Whether `host:port` may have been served to `tab` on a certificate exception. A
    /// challenge belongs to a connection, not a frame: a connection another tab opened, or
    /// one a remembered exception let through, reaches this tab with no challenge of its
    /// own. So any exception for the scope in the profile, remembered or private, or any
    /// tab's let-through, counts — failing closed for passwords rather than trusting a
    /// frame whose certificate was only ever accepted by someone clicking through.
    static func servedWithException(host: String, port: Int, in tab: Tab) -> Bool {
        guard let scope = Scope(profileID: tab.profileID, host: host, port: port) else { return true }
        return hasException(scope)
    }

    static func hasException(_ scope: Scope) -> Bool {
        let memories = memories.objectEnumerator()?.allObjects as? [Memory] ?? []
        if memories.contains(where: { $0.excepted.contains(scope) }) { return true }
        if memories.contains(where: { $0.exceptions.contains { scopeMatches($0, scope) } }) { return true }
        return defaults.dictionaryRepresentation().keys.contains { scopeMatches($0, scope) }
    }

    /// Whether `key` is an exception for `scope`, whatever certificate and fault it pins.
    private static func scopeMatches(_ key: String, _ scope: Scope) -> Bool {
        key.hasPrefix(prefix) && self.scope(from: key) == scope
    }

    private static func memory(for tab: Tab) -> Memory {
        if let memory = memories.object(forKey: tab) { return memory }
        let memory = Memory()
        memories.setObject(memory, forKey: tab)
        return memory
    }

    /// The fault is part of the decision: accepting an expired certificate is not accepting
    /// the same certificate once it is revoked or presented for the wrong name.
    private static func key(scope: Scope, fingerprint: String, fault: Fault) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(scope) else { return "" }
        return prefix + data.base64EncodedString() + "|" + fingerprint + "|" + fault.rawValue
    }

    private static func scope(from key: String) -> Scope? {
        guard key.hasPrefix(prefix),
              let bar = key.firstIndex(of: "|"),
              let data = Data(base64Encoded: String(key[key.index(key.startIndex,
                                                                  offsetBy: prefix.count)..<bar])),
              let scope = try? JSONDecoder().decode(Scope.self, from: data)
        else { return nil }
        return Scope(profileID: scope.profileID, host: scope.host, port: scope.port)
    }

    // MARK: - Remembered exceptions

    /// Keyed on the certificate too, not just the host: an exception for one certificate
    /// must not silently cover whatever certificate shows up tomorrow. Swapping the cert is
    /// exactly what an interception looks like, so it has to ask again.
    static func trusted(scope: Scope, fingerprint: String, fault: Fault,
                        privateMemory: Set<String>? = nil) -> Bool {
        let key = key(scope: scope, fingerprint: fingerprint, fault: fault)
        if let privateMemory { return privateMemory.contains(key) }
        return unsealed(key)
    }

    /// Only ever called from the branch where the user clicked through both alerts.
    private static func remember(scope: Scope, fingerprint: String, fault: Fault, memory: Memory?) {
        let key = key(scope: scope, fingerprint: fingerprint, fault: fault)
        if let memory { memory.exceptions.insert(key) }
        else { defaults.set(seal(key, until: Int(now().timeIntervalSince1970 + lifetime)), forKey: key) }
    }

    static func forget(host: String, profileID: UUID) {
        clientSession.forget(host: host, profileID: profileID)
        let host = host.lowercased()
        for key in defaults.dictionaryRepresentation().keys {
            guard let scope = scope(from: key), scope.profileID == profileID,
                  scope.host == host else { continue }
            defaults.removeObject(forKey: key)
        }
        for memory in memories.objectEnumerator()?.allObjects as? [Memory] ?? [] {
            memory.exceptions = Set(memory.exceptions.filter {
                guard let parsed = scope(from: $0) else { return false }
                return parsed.profileID != profileID || parsed.host != host
            })
        }
    }

    static func forget(profile profileID: UUID) {
        clientSession.forget(profileID: profileID)
        for key in defaults.dictionaryRepresentation().keys
            where scope(from: key)?.profileID == profileID { defaults.removeObject(forKey: key) }
        for memory in memories.objectEnumerator()?.allObjects as? [Memory] ?? [] {
            memory.exceptions = Set(memory.exceptions.filter { scope(from: $0)?.profileID != profileID })
        }
    }

    static func forgetAll() {
        clientSession.forgetAll()
        for k in defaults.dictionaryRepresentation().keys
            where k.hasPrefix(prefix) || k.hasPrefix(legacyPrefix) {
            defaults.removeObject(forKey: k)
        }
        for memory in memories.objectEnumerator()?.allObjects as? [Memory] ?? [] {
            memory.exceptions.removeAll()
        }
    }

    // MARK: - Why the evaluation failed

    /// What is actually wrong. Kept separate from the alert so the wording can be asserted
    /// offline, and so "something is wrong" is never a reachable answer.
    enum Fault: String, CaseIterable {
        case expired, notYetValid, hostname, revoked, selfSigned, unknownRoot, unknown
    }

    /// What the leaf certificate says about itself. macOS collapses several different
    /// problems into one generic `errSecNotTrusted`, so these are what turn that back into
    /// a real reason.
    struct Hints: Equatable {
        var expired = false
        var notYetValid = false
        var selfSigned = false
        var notAfter: Date?
    }

    static func fault(status: OSStatus, hints: Hints = Hints()) -> Fault {
        // A specific status beats anything we worked out ourselves.
        switch status {
        case errSecCertificateExpired:     return .expired
        case errSecCertificateNotValidYet: return .notYetValid
        case errSecHostNameMismatch:       return .hostname
        case errSecCertificateRevoked:     return .revoked
        default: break
        }
        if hints.expired     { return .expired }
        if hints.notYetValid { return .notYetValid }
        if hints.selfSigned  { return .selfSigned }
        switch status {
        case errSecNotTrusted, errSecCreateChainFailed: return .unknownRoot
        default: return .unknown
        }
    }

    /// Plain language, in the words a person would use. Every case says what is wrong *and*
    /// what the innocent explanation is, because most of these really are just neglect.
    static func detail(_ fault: Fault) -> String {
        switch fault {
        case .expired:
            return "This site’s certificate has expired. Usually that means nobody renewed it — but an expired certificate is also what a replayed old one looks like."
        case .notYetValid:
            return "This site’s certificate isn’t valid yet. It was issued for a date in the future, or this Mac’s clock is wrong."
        case .hostname:
            return "This certificate was issued for a different site. Whoever answered is not the address you typed."
        case .revoked:
            return "This site’s certificate was revoked by the authority that issued it. Certificates get revoked when their private key is known to be stolen."
        case .selfSigned:
            return "This certificate signed itself. Nobody vouches for it, so it proves nothing at all about who is on the other end."
        case .unknownRoot:
            return "This certificate was issued by an authority this Mac doesn’t recognise. That is normal behind a corporate proxy — and it is also exactly what someone intercepting the connection looks like."
        case .unknown:
            return "Vane couldn’t verify this site’s identity, and macOS didn’t say why."
        }
    }

    // MARK: - Reading the certificate

    nonisolated static func fingerprint(_ cert: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(cert) as Data)
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Evaluating the chain

    /// What the system made of a chain, and which leaf it made it of. `status` is only
    /// meaningful when `ok` is false.
    struct Outcome: Sendable {
        var fingerprint: String?
        var ok = false
        var status: OSStatus = errSecSuccess
    }

    /// `SecTrust` is WebKit's, alive for the length of the challenge and touched by nothing
    /// else while `judge` has it. Swift has no way to know that, hence the box.
    private struct Chain: @unchecked Sendable { let trust: SecTrust }

    /// Every challenge supplies a new trust context: date, chain, policy and revocation
    /// information may differ even when the host and leaf certificate are unchanged.
    /// Keep the expensive system evaluation off the main actor, without caching its answer.
    static func evaluate(_ trust: SecTrust, host: String, port: Int) async -> Outcome {
        let chain = Chain(trust: trust)
        return await Task.detached(priority: .userInitiated) { judge(chain) }.value
    }

    private nonisolated static func judge(_ chain: Chain) -> Outcome {
        var error: CFError?
        let ok = SecTrustEvaluateWithError(chain.trust, &error)
        let leaf = (SecTrustCopyCertificateChain(chain.trust) as? [SecCertificate])?.first
        return Outcome(fingerprint: leaf.map(fingerprint), ok: ok,
                       status: OSStatus(error.map { CFErrorGetCode($0) } ?? Int(errSecNotTrusted)))
    }

    /// ponytail: only the leaf is inspected. The chain is where an unknown *intermediate*
    /// would show up, but the leaf's own dates and self-signedness cover the reasons a user
    /// can act on.
    static func hints(for cert: SecCertificate, now: Date = .now) -> Hints {
        var h = Hints()
        let subject = SecCertificateCopyNormalizedSubjectSequence(cert) as Data?
        let issuer  = SecCertificateCopyNormalizedIssuerSequence(cert) as Data?
        h.selfSigned = subject != nil && subject == issuer

        let oids = [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(cert, oids, nil) as? [String: Any] else { return h }
        // Each entry is {label, type, value}; the validity dates come back as a
        // CFAbsoluteTime, i.e. seconds since 2001, not since 1970.
        func date(_ oid: CFString) -> Date? {
            guard let entry = values[oid as String] as? [String: Any],
                  let seconds = (entry[kSecPropertyKeyValue as String] as? NSNumber)?.doubleValue
            else { return nil }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        h.notAfter = date(kSecOIDX509V1ValidityNotAfter)
        if let after = h.notAfter, after < now { h.expired = true }
        if let before = date(kSecOIDX509V1ValidityNotBefore), before > now { h.notYetValid = true }
        return h
    }

    // MARK: - The delegate method

    /// Answer the supported trust, client identity and HTTP login challenges.
    /// Other authentication methods remain managed by WebKit.
    static func handle(challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView,
                       clientIdentities: ([Data]?) async -> [ClientCertificates.Candidate] = {
                           await ClientCertificates.candidates(issuers: $0)
                       }) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard tab.existingWeb === web else { return (.cancelAuthenticationChallenge, nil) }
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            return await serverTrust(challenge, tab: tab, web: web)
        case NSURLAuthenticationMethodClientCertificate:
            return await clientCertificate(challenge, tab: tab, web: web, identities: clientIdentities)
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest:
            return await login(challenge, tab: tab, web: web)
        default:
            return (.performDefaultHandling, nil)
        }
    }

    private static func clientCertificate(_ challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView,
                                          identities: ([Data]?) async -> [ClientCertificates.Candidate]) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard !space.isProxy(), let scope = ClientCertificates.Scope(profileID: tab.profileID,
            host: space.host, port: space.port, scheme: space.protocol) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        guard shouldPrompt(host: scope.host, port: scope.port,
                           navigationURL: tab.certificateNavigationURL ?? web.url) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        // Only a new eligible identity challenge replaces this chooser. Background
        // server-trust checks must not dismiss the person's unfinished selection.
        if memories.object(forKey: tab)?.clientChallenge != nil { navigationStarted(in: tab) }
        let memory = memory(for: tab)
        let request = UUID(), generation = memory.generation
        memory.clientChallenge = request
        defer { if memory.clientChallenge == request { memory.clientChallenge = nil } }
        let current = {
            tab.existingWeb === web && tab.profileID == scope.profileID
                && memory.generation == generation && memory.clientChallenge == request
                && shouldPrompt(host: scope.host, port: scope.port,
                                navigationURL: tab.certificateNavigationURL ?? web.url)
        }
        guard let chosen = await clientSession.choose(scope: scope, isPrivate: tab.isPrivate,
            previousFailureCount: challenge.previousFailureCount,
            load: { await identities(space.distinguishedNames) },
            prompt: { candidates in
                let alert = StyledAlert()
                alert.symbol = "person.text.rectangle"
                alert.messageText = "Choose a certificate for “\(scope.display)”"
                alert.informativeText = "This site wants to verify your identity with a client certificate."
                    + (tab.isPrivate ? " Your choice won’t be remembered by Vane." : " Vane will remember your choice for this site during this session.")
                let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
                picker.addItems(withTitles: candidates.map(\.title))
                picker.select(nil)
                picker.setAccessibilityLabel("Client certificate")
                alert.accessoryView = picker
                alert.window.initialFirstResponder = picker
                alert.addButton(withTitle: "Continue").keyEquivalent = ""
                let cancel = alert.addButton(withTitle: "Cancel")
                cancel.keyEquivalent = "\r"
                guard current(), !refused("client " + scope.display, memory: memory) else { return nil }
                let answer = await present(alert, tab: tab, web: web, memory: memory)
                if answer == .alertSecondButtonReturn { refuse("client " + scope.display, memory: memory) }
                guard answer == .alertFirstButtonReturn,
                      candidates.indices.contains(picker.indexOfSelectedItem) else { return nil }
                return candidates[picker.indexOfSelectedItem].id
            }, isCurrent: current) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, chosen.credential)
    }

    private static func serverTrust(_ challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let host = challenge.protectionSpace.host
        let port = challenge.protectionSpace.port
        let memory = memory(for: tab)
        let generation = memory.generation
        let outcome = await evaluate(trust, host: host, port: port)
        // The overwhelmingly common case: the certificate is fine. Hand it back to the
        // system rather than minting a credential of our own.
        if outcome.ok { return (.performDefaultHandling, nil) }
        // The evaluation suspended, so the tab may have been navigated away or suspended
        // out from under this challenge. Answered either way — a challenge left unanswered
        // hangs the load until WebKit's own timeout.
        guard tab.existingWeb === web, memory.generation == generation else {
            return (.cancelAuthenticationChallenge, nil)
        }

        guard let scope = Scope(profileID: tab.profileID, host: host, port: port) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        guard let fp = outcome.fingerprint,
              let cert = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            // No certificate to pin an exception to, so there is no safe way to offer one.
            return (.cancelAuthenticationChallenge, nil)
        }
        let h = hints(for: cert)
        let fault = fault(status: outcome.status, hints: h)
        if trusted(scope: scope, fingerprint: fp, fault: fault,
                   privateMemory: tab.isPrivate ? memory.exceptions : nil) {
            memory.excepted.insert(scope)
            return (.useCredential, URLCredential(trust: trust))
        }

        guard shouldPrompt(host: host, port: port, navigationURL: tab.certificateNavigationURL),
              !refused("cert " + scope.display, memory: memory) else {
            return (.cancelAuthenticationChallenge, nil)
        }

        guard await ask(host: scope.display, fault: fault, hints: h,
                        fingerprint: fp, tab: tab, web: web, memory: memory) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        remember(scope: scope, fingerprint: fp, fault: fault, memory: tab.isPrivate ? memory : nil)
        memory.excepted.insert(scope)
        return (.useCredential, URLCredential(trust: trust))
    }

    private static func refuse(_ key: String, memory: Memory) { memory.refused[key] = AutoDownloads.lastInput }

    /// Whether `key` was turned down with no click or key press since.
    private static func refused(_ key: String, memory: Memory) -> Bool {
        guard let at = memory.refused[key] else { return false }
        if at != AutoDownloads.lastInput { memory.refused[key] = nil; return false }
        return true
    }

    /// Two alerts, deliberately. The first defaults to Go Back and its only other button
    /// asks to see the details — clicking through takes a second, separate decision, and
    /// neither Return nor Escape can reach the button that proceeds.
    private static func ask(host: String, fault: Fault, hints: Hints, fingerprint: String,
                            tab: Tab, web: WKWebView, memory: Memory) async -> Bool {
        let first = StyledAlert()
        first.alertStyle = .critical
        first.symbol = "lock.trianglebadge.exclamationmark.fill"
        first.messageText = "Vane can’t verify that this is “\(host)”"
        var detailText = detail(fault)
        if fault == .expired, let after = hints.notAfter {
            detailText += "\n\nIt expired on " + after.formatted(date: .abbreviated, time: .omitted) + "."
        }
        first.informativeText = detailText
        first.addButton(withTitle: "Go Back")
        let details = first.addButton(withTitle: "Details…")
        details.keyEquivalent = ""
        let answer = await present(first, tab: tab, web: web, memory: memory)
        if answer == .alertFirstButtonReturn { refuse("cert " + host, memory: memory) }
        guard answer == .alertSecondButtonReturn else { return false }

        let second = StyledAlert()
        second.alertStyle = .critical
        second.symbol = "exclamationmark.shield.fill"
        second.messageText = "Visit “\(host)” anyway?"
        second.informativeText = """
            Everything you type on this site — passwords included — will go over a \
            connection Vane cannot vouch for, and anyone able to produce this certificate \
            can read it.

            Vane will stop asking for this one certificate on this one site. If the site \
            ever presents a different certificate, you will be asked again.

            SHA-256: \(spaced(fingerprint))
            """
        second.addButton(withTitle: "Go Back")
        let proceed = second.addButton(withTitle: "Visit This Site")
        proceed.keyEquivalent = ""
        proceed.hasDestructiveAction = true
        let proceeding = await present(second, tab: tab, web: web, memory: memory)
        if proceeding == .alertFirstButtonReturn { refuse("cert " + host, memory: memory) }
        return proceeding == .alertSecondButtonReturn
    }

    /// A 64-character hex run is unreadable and unverifiable; grouped bytes can actually be
    /// compared against what the site's operator tells you over the phone.
    static func spaced(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).map { i in
            let s = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[s..<hex.index(s, offsetBy: min(2, hex.count - i))])
        }.joined(separator: " ")
    }

    // MARK: - HTTP Basic / Digest

    /// The credential answers this challenge only. WebKit's profile data store may reuse the
    /// authenticated connection, but Vane never puts the password in process-wide session
    /// credential storage or the login keychain.
    private static func login(_ challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        if let answer = await ExtensionChromeSettings.proxySignIn(challenge, profileID: tab.profileID,
                                                                  url: tab.certificateNavigationURL ?? web.url) { return answer }
        guard shouldOfferLogin(space, navigationURL: tab.certificateNavigationURL ?? web.url) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let defaultPort = space.protocol?.lowercased() == "http" ? 80 : 443
        let site = space.port > 0 && space.port != defaultPort
            ? "\(space.host):\(space.port)" : space.host
        let memory = memory(for: tab)
        let key = "\(space.protocol ?? "")://\(site)\(space.isProxy() ? " proxy" : "")"
        guard !refused("login " + key, memory: memory) else { return (.cancelAuthenticationChallenge, nil) }
        let alert = StyledAlert()
        alert.symbol = "person.badge.key"
        alert.messageText = "“\(site)” requires a username and password"
        var info = space.realm.map { $0.isEmpty ? "" : "The site says: “\(realmText($0))”\n" } ?? ""
        if space.protocol == "http" {
            alert.accessory = AnyView(
                Label("This connection is not encrypted, so the password is sent in the clear.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true))
        }
        if challenge.previousFailureCount > 0 { info += "The last attempt was rejected.\n" }
        alert.informativeText = info.trimmingCharacters(in: .newlines)

        let user = NSTextField(frame: NSRect(x: 0, y: 28, width: 260, height: 22))
        user.autoresizingMask = [.width, .minYMargin]
        user.placeholderString = "Username"
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        password.autoresizingMask = [.width, .maxYMargin]
        password.placeholderString = "Password"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 50))
        box.addSubview(user)
        box.addSubview(password)
        alert.accessoryView = box
        alert.window.initialFirstResponder = user

        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        let response = await present(alert, tab: tab, web: web, memory: memory)
        if response == .alertSecondButtonReturn { refuse("login " + key, memory: memory) }
        guard response == .alertFirstButtonReturn, !user.stringValue.isEmpty else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, loginCredential(user: user.stringValue,
                                                password: password.stringValue))
    }

    /// The server's realm is its own words: quoted, on one line and short, so it can't pass
    /// for Vane's (or macOS's) instructions under the real host name.
    static func realmText(_ realm: String) -> String {
        let line = realm.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > 40 ? String(line.prefix(40)) + "…" : line
    }

    private static func loginCredential(user: String, password: String) -> URLCredential {
        URLCredential(user: user, password: password, persistence: .none)
    }

    private static func stillCurrent(generation: UUID, currentGeneration: UUID,
                                     sameWeb: Bool, sameWindow: Bool, visible: Bool) -> Bool {
        generation == currentGeneration && sameWeb && sameWindow && visible
    }

    private static func present(_ alert: StyledAlert, tab: Tab, web: WKWebView,
                                memory: Memory) async -> NSApplication.ModalResponse {
        guard memory.prompt == nil, let window = web.window,
              !web.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil else { return .abort }
        let generation = memory.generation
        memory.prompt = alert
        memory.window = window
        // A page can raise this without a click, so the way through isn't clickable until
        // the sheet has been up a moment; Go Back always is.
        let onward = alert.buttons.filter { ["Details…", "Visit This Site"].contains($0.title) && $0.isEnabled }
        onward.forEach { $0.isEnabled = false }
        Task { try? await Task.sleep(for: SitePermissionPrompt.armDelay); onward.forEach { $0.isEnabled = true } }
        let response = await withTaskCancellationHandler {
            if Task.isCancelled { return NSApplication.ModalResponse.abort }
            return await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if memory.prompt === alert, memory.window === window {
                    window.endSheet(alert.window, returnCode: .abort)
                }
            }
        }
        if memory.prompt === alert { memory.prompt = nil; memory.window = nil }
        guard !Task.isCancelled, stillCurrent(generation: generation, currentGeneration: memory.generation,
                           sameWeb: tab.existingWeb === web, sameWindow: web.window === window,
                           visible: !web.isHiddenOrHasHiddenAncestor) else { return .abort }
        return response
    }

    static func navigationStarted(in tab: Tab) {
        guard let memory = memories.object(forKey: tab) else { return }
        memory.generation = UUID()
        memory.clientChallenge = nil
        if let prompt = memory.prompt, let window = memory.window {
            window.endSheet(prompt.window, returnCode: .abort)
        }
    }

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
        out.append(("HTTP auth credentials are never put in session credential storage",
                    loginCredential(user: "alice", password: "secret").persistence == .none))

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
