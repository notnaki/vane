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
    package static func shouldPrompt(host: String, port: Int, navigationURL: URL?) -> Bool {
        guard let navigationURL, navigationURL.scheme?.lowercased() == "https",
              let destinationHost = navigationURL.host else { return false }
        return destinationHost.lowercased() == host.lowercased()
            && (navigationURL.port ?? 443) == (port > 0 ? port : 443)
    }

    /// A proxy's challenge comes from the system's own proxy settings, not from the page, so it
    /// is always offered; a server's only for the main document's own origin.
    package static func shouldOfferLogin(_ space: URLProtectionSpace, navigationURL: URL?) -> Bool {
        if space.isProxy() { return true }
        guard let navigationURL,
              let scheme = space.protocol?.lowercased(), ["http", "https"].contains(scheme),
              navigationURL.scheme?.lowercased() == scheme,
              navigationURL.host?.lowercased() == space.host.lowercased() else { return false }
        let defaultPort = scheme == "http" ? 80 : 443
        return (navigationURL.port ?? defaultPort) == (space.port > 0 ? space.port : defaultPort)
    }

    /// Swapped out under `check()` so assertions never touch the user's real preferences.
    package static var defaults: UserDefaults = .vane

    /// v1 keys contained only a hostname and fingerprint. They are deliberately never read:
    /// treating one as a v2 decision would silently spread it to every profile and port.
    package static let legacyPrefix = "certException."
    /// v3 values are sealed (see `seal`); v2's plain `true` is never read either.
    private static let prefix = "certException.v3."
    /// As in Chrome: "visit anyway" lasts a week, then the warning comes back.
    package static let lifetime: TimeInterval = 7 * 24 * 3600
    package static var now: () -> Date = Date.init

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

        package init?(profileID: UUID, host: String, port: Int) {
            let host = host.lowercased()
            guard !host.isEmpty else { return nil }
            self.profileID = profileID
            self.host = host
            self.port = port > 0 ? port : 443
        }

        package var display: String { port == 443 ? host : "\(host):\(port)" }
    }

    @MainActor package final class Memory: NSObject {
        package var exceptions: Set<String> = []
        package var generation = UUID()
        package var clientChallenge: UUID?
        /// What this tab let through on a certificate exception. A frame from one of these is
        /// never a password origin, as an excepted main frame is not either.
        package var excepted: Set<Scope> = []
        package var prompt: StyledAlert?
        package weak var window: NSWindow?
        /// Sheets you turned down (sign-in, certificate warning, client certificate), by kind
        /// and server, with the input they were answered with. A page that requests or
        /// navigates there again on its own gets no sheet; your next click or key press does.
        package var refused: [String: TimeInterval] = [:]
        package override init() { super.init() }
    }
    package static let memories = NSMapTable<Tab, Memory>.weakToStrongObjects()
    package static let clientSession = ClientCertificates.Session()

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

    package static func hasException(_ scope: Scope) -> Bool {
        let memories = memories.objectEnumerator()?.allObjects as? [Memory] ?? []
        if memories.contains(where: { $0.excepted.contains(scope) }) { return true }
        if memories.contains(where: { $0.exceptions.contains { scopeMatches($0, scope) } }) { return true }
        return defaults.dictionaryRepresentation().keys.contains { scopeMatches($0, scope) }
    }

    /// Whether `key` is an exception for `scope`, whatever certificate and fault it pins.
    private static func scopeMatches(_ key: String, _ scope: Scope) -> Bool {
        key.hasPrefix(prefix) && self.scope(from: key) == scope
    }

    package static func memory(for tab: Tab) -> Memory {
        if let memory = memories.object(forKey: tab) { return memory }
        let memory = Memory()
        memories.setObject(memory, forKey: tab)
        return memory
    }

    /// The fault is part of the decision: accepting an expired certificate is not accepting
    /// the same certificate once it is revoked or presented for the wrong name.
    package static func key(scope: Scope, fingerprint: String, fault: Fault) -> String {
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
    package static func trusted(scope: Scope, fingerprint: String, fault: Fault,
                        privateMemory: Set<String>? = nil) -> Bool {
        let key = key(scope: scope, fingerprint: fingerprint, fault: fault)
        if let privateMemory { return privateMemory.contains(key) }
        return unsealed(key)
    }

    /// Only ever called from the branch where the user clicked through both alerts.
    package static func remember(scope: Scope, fingerprint: String, fault: Fault, memory: Memory?) {
        let key = key(scope: scope, fingerprint: fingerprint, fault: fault)
        if let memory { memory.exceptions.insert(key) }
        else { defaults.set(seal(key, until: Int(now().timeIntervalSince1970 + lifetime)), forKey: key) }
    }

    package static func forget(host: String, profileID: UUID) {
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

    package static func forget(profile profileID: UUID) {
        clientSession.forget(profileID: profileID)
        for key in defaults.dictionaryRepresentation().keys
            where scope(from: key)?.profileID == profileID { defaults.removeObject(forKey: key) }
        for memory in memories.objectEnumerator()?.allObjects as? [Memory] ?? [] {
            memory.exceptions = Set(memory.exceptions.filter { scope(from: $0)?.profileID != profileID })
        }
    }

    /// Whether `forget(profile:)` has anything to forget.
    package static func remembersAny(profile profileID: UUID) -> Bool {
        let memories = memories.objectEnumerator()?.allObjects as? [Memory] ?? []
        return clientSession.remembersAny(profileID: profileID)
            || memories.contains { $0.exceptions.contains { scope(from: $0)?.profileID == profileID } }
            || defaults.dictionaryRepresentation().keys.contains { scope(from: $0)?.profileID == profileID }
    }

    package static func forgetAll() {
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
    package enum Fault: String, CaseIterable {
        case expired, notYetValid, hostname, revoked, selfSigned, unknownRoot, unknown
    }

    /// What the leaf certificate says about itself. macOS collapses several different
    /// problems into one generic `errSecNotTrusted`, so these are what turn that back into
    /// a real reason.
    package struct Hints: Equatable {
        package var expired = false
        package var notYetValid = false
        package var selfSigned = false
        package var notAfter: Date?
        package init(expired: Bool = false, notYetValid: Bool = false, selfSigned: Bool = false, notAfter: Date? = nil) {
            self.expired = expired; self.notYetValid = notYetValid; self.selfSigned = selfSigned; self.notAfter = notAfter
        }
    }

    package static func fault(status: OSStatus, hints: Hints = Hints()) -> Fault {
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

    // MARK: - Reading the certificate

    nonisolated static func fingerprint(_ cert: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(cert) as Data)
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Evaluating the chain

    /// What the system made of a chain, and which leaf it made it of. `status` is only
    /// meaningful when `ok` is false.
    package struct Outcome: Sendable {
        package var fingerprint: String?
        package var ok = false
        package var status: OSStatus = errSecSuccess
    }

    /// `SecTrust` is WebKit's, alive for the length of the challenge and touched by nothing
    /// else while `judge` has it. Swift has no way to know that, hence the box.
    private struct Chain: @unchecked Sendable { let trust: SecTrust }

    /// Every challenge supplies a new trust context: date, chain, policy and revocation
    /// information may differ even when the host and leaf certificate are unchanged.
    /// Keep the expensive system evaluation off the main actor, without caching its answer.
    package static func evaluate(_ trust: SecTrust, host: String, port: Int) async -> Outcome {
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

    // MARK: - The delegate method

    /// Answer the supported trust, client identity and HTTP login challenges (VaneTools'
    /// `CertificateChallenges`, once per challenge, never per frame). Without VaneTools
    /// WebKit's own handling applies, which refuses a certificate it cannot verify.
    static func handle(challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await ToolsHooks.authChallenge(challenge, tab, web)
    }

    package static func refuse(_ key: String, memory: Memory) { memory.refused[key] = AutoDownloads.lastInput }

    /// Whether `key` was turned down with no click or key press since.
    package static func refused(_ key: String, memory: Memory) -> Bool {
        guard let at = memory.refused[key] else { return false }
        if at != AutoDownloads.lastInput { memory.refused[key] = nil; return false }
        return true
    }

    package static func loginCredential(user: String, password: String) -> URLCredential {
        // `.forSession` is the profile's data store until Vane quits, in memory: WebKit never
        // reuses a `.none` one, so every page and every file on it asked for the login again.
        URLCredential(user: user, password: password, persistence: .forSession)
    }

    package static func stillCurrent(generation: UUID, currentGeneration: UUID,
                                     sameWeb: Bool, sameWindow: Bool, visible: Bool) -> Bool {
        generation == currentGeneration && sameWeb && sameWindow && visible
    }

    package static func navigationStarted(in tab: Tab) {
        guard let memory = memories.object(forKey: tab) else { return }
        memory.generation = UUID()
        memory.clientChallenge = nil
        if let prompt = memory.prompt, let window = memory.window {
            window.endSheet(prompt.window, returnCode: .abort)
        }
    }
}

// MARK: - HSTS

/// A host that asked for HTTPS only gets no way past a certificate error, as in Chrome and
/// Safari, and no exception remembered from before it asked. Vane does not see WebKit's
/// own HSTS store, so it keeps one: what this profile was told over a certificate that was
/// fine, plus the preloaded names below.
extension CertificateTrust {
    package nonisolated static let hstsKey = "hsts"

    /// ponytail: a few whole-TLD and high-value entries, not Chromium's ~150k preload list;
    /// ship the full list if click-through on another preloaded site turns up.
    nonisolated static let preloaded: Set<String> = [
        "app", "dev", "page", "foo", "new", "day", "bank", "insurance", "android", "chrome", "google", "gle",
        "youtube", "nexus", "zip", "mov", "boo", "esq", "prof", "phd", "ing", "meme", "rsvp", "channel", "dad",
        "google.com", "gmail.com", "youtube.com", "facebook.com", "instagram.com", "whatsapp.com", "x.com",
        "twitter.com", "github.com", "paypal.com", "apple.com", "icloud.com", "microsoft.com", "live.com",
        "dropbox.com", "stripe.com", "mozilla.org", "wikipedia.org", "torproject.org", "cloudflare.com"
    ]

    /// Whether `host` (or a parent that said includeSubDomains, or a preloaded parent) is HTTPS-only.
    package static func isHSTS(_ host: String, profileID: UUID) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let labels = host.split(separator: ".")
        let stored = defaults.dictionary(forKey: ProfileManager.defaultsKey(hstsKey, profileID)) ?? [:]
        let now = Self.now().timeIntervalSince1970
        for start in labels.indices {
            let name = labels[start...].joined(separator: ".")
            if preloaded.contains(name) { return true }
            guard let entry = stored[name] as? [String: Any], let until = entry["until"] as? Double, until > now else { continue }
            if start == labels.startIndex || entry["subdomains"] as? Bool == true { return true }
        }
        return false
    }

    /// `Strict-Transport-Security` from an https response whose certificate needed no
    /// exception (a header over a clicked-through certificate is ignored, per RFC 6797).
    package static func noteHSTS(_ response: URLResponse, profileID: UUID, servedWithException: @autoclosure () -> Bool) {
        guard let http = response as? HTTPURLResponse, let url = http.url, url.scheme?.lowercased() == "https",
              let host = url.host()?.lowercased(), !host.isEmpty, !HTTPSOnly.isLocal(host),
              host.contains(where: \.isLetter),                                  // no IP literals
              let header = http.value(forHTTPHeaderField: "Strict-Transport-Security"),
              let policy = parseHSTS(header) else { return }
        let key = ProfileManager.defaultsKey(hstsKey, profileID)
        var stored = defaults.dictionary(forKey: key) ?? [:]
        // Most responses only repeat what is stored: skip the exception scan and the write
        // unless the entry appears, goes, changes scope or would last a day longer.
        let old = stored[host] as? [String: Any], oldUntil = old?["until"] as? Double
        if policy.maxAge > 0, let oldUntil, old?["subdomains"] as? Bool == policy.subdomains,
           now().timeIntervalSince1970 + policy.maxAge - oldUntil < 86_400 { return }
        if policy.maxAge <= 0, old == nil { return }
        guard !servedWithException() else { return }
        let current = now().timeIntervalSince1970
        stored = stored.filter { ($0.value as? [String: Any])?["until"] as? Double ?? 0 > current }   // prune expired
        let entry: [String: Any] = ["until": current + policy.maxAge, "subdomains": policy.subdomains]
        stored[host] = policy.maxAge > 0 ? entry : nil
        defaults.set(stored, forKey: key)
    }

    package static func forgetHSTS(profileID: UUID) {
        defaults.removeObject(forKey: ProfileManager.defaultsKey(hstsKey, profileID))
    }

    nonisolated static func parseHSTS(_ header: String) -> (maxAge: TimeInterval, subdomains: Bool)? {
        var maxAge: TimeInterval?, subdomains = false
        for directive in header.split(separator: ";") {
            let parts = directive.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            switch parts.first?.lowercased() {
            case "max-age": maxAge = parts.count == 2 ? TimeInterval(parts[1]) : nil
            case "includesubdomains": subdomains = true
            default: break
            }
        }
        return maxAge.map { ($0, subdomains) }
    }
}
