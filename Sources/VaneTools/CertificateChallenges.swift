import AppKit
import Security
import WebKit
import vane

/// The authentication challenges a navigation raises: server trust, client identity and
/// HTTP login. vane's `CertificateTrust` keeps the per-tab memory, the remembered
/// exceptions and the chain evaluation; this decides each challenge and raises
/// `CertificatePrompts`' dialogs. Reached through `ToolsHooks.authChallenge`, once per
/// challenge, never per frame.
@MainActor enum CertificateChallenges {

    /// ponytail: only the leaf is inspected. The chain is where an unknown *intermediate*
    /// would show up, but the leaf's own dates and self-signedness cover the reasons a user
    /// can act on.
    static func hints(for cert: SecCertificate, now: Date = .now) -> CertificateTrust.Hints {
        var h = CertificateTrust.Hints()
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
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM:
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
        // Not the page itself, or nothing on this Mac to offer: go on without a certificate, as
        // Chrome and Safari do. Most servers that ask do not need one, and cancelling cancels the
        // load and leaves a blank tab. The address decides first, before anything is looked up.
        guard CertificateTrust.shouldPrompt(host: scope.host, port: scope.port,
                                            navigationURL: tab.certificateNavigationURL ?? web.url) else {
            return (.useCredential, nil)
        }
        let found = await identities(space.distinguishedNames)
        guard !found.isEmpty else { return (.useCredential, nil) }
        guard tab.existingWeb === web else { return (.cancelAuthenticationChallenge, nil) }
        // Only a new eligible identity challenge replaces this chooser. Background
        // server-trust checks must not dismiss the person's unfinished selection.
        if CertificateTrust.memories.object(forKey: tab)?.clientChallenge != nil { CertificateTrust.navigationStarted(in: tab) }
        let memory = CertificateTrust.memory(for: tab)
        let request = UUID(), generation = memory.generation
        memory.clientChallenge = request
        defer { if memory.clientChallenge == request { memory.clientChallenge = nil } }
        let current = {
            tab.existingWeb === web && tab.profileID == scope.profileID
                && memory.generation == generation && memory.clientChallenge == request
                && CertificateTrust.shouldPrompt(host: scope.host, port: scope.port,
                                navigationURL: tab.certificateNavigationURL ?? web.url)
        }
        guard let chosen = await CertificateTrust.clientSession.choose(scope: scope, isPrivate: tab.isPrivate,
            previousFailureCount: challenge.previousFailureCount,
            load: { found },
            prompt: { candidates in
                // The chooser itself is `CertificatePrompts`'; the staleness and
                // refusal checks run here, after it is built and before it goes up.
                guard let picked = await CertificatePrompts.chooseClientCertificate(
                    display: scope.display, isPrivate: tab.isPrivate, titles: candidates.map(\.title), present: { alert in
                        guard current(), !CertificateTrust.refused("client " + scope.display, memory: memory) else { return nil }
                        return await present(alert, tab: tab, web: web, memory: memory)
                    }) else { return nil }
                if picked.response == .alertSecondButtonReturn { CertificateTrust.refuse("client " + scope.display, memory: memory) }
                guard picked.response == .alertFirstButtonReturn,
                      candidates.indices.contains(picked.index) else { return nil }
                return candidates[picked.index].id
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
        let memory = CertificateTrust.memory(for: tab)
        let generation = memory.generation
        let outcome = await CertificateTrust.evaluate(trust, host: host, port: port)
        // The overwhelmingly common case: the certificate is fine. Hand it back to the
        // system rather than minting a credential of our own.
        if outcome.ok { return (.performDefaultHandling, nil) }
        // The evaluation suspended, so the tab may have been navigated away or suspended
        // out from under this challenge. Answered either way — a challenge left unanswered
        // hangs the load until WebKit's own timeout.
        guard tab.existingWeb === web, memory.generation == generation else {
            return (.cancelAuthenticationChallenge, nil)
        }

        guard let scope = CertificateTrust.Scope(profileID: tab.profileID, host: host, port: port) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        guard let fp = outcome.fingerprint,
              let cert = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            // No certificate to pin an exception to, so there is no safe way to offer one.
            return (.cancelAuthenticationChallenge, nil)
        }
        let h = hints(for: cert)
        let fault = CertificateTrust.fault(status: outcome.status, hints: h)
        // An HTTPS-only (HSTS) host: no way through, and no exception from before it asked.
        // WebKit refuses it, not a cancel: a cancelled load shows no error page and no Wi-Fi login.
        if CertificateTrust.isHSTS(host, profileID: tab.profileID) { return (.performDefaultHandling, nil) }
        if CertificateTrust.trusted(scope: scope, fingerprint: fp, fault: fault,
                   privateMemory: tab.isPrivate ? memory.exceptions : nil) {
            memory.excepted.insert(scope)
            return (.useCredential, URLCredential(trust: trust))
        }

        guard CertificateTrust.shouldPrompt(host: host, port: port, navigationURL: tab.certificateNavigationURL),
              !CertificateTrust.refused("cert " + scope.display, memory: memory) else {
            return (.cancelAuthenticationChallenge, nil)
        }

        // A Wi-Fi network that wants a login first answers with its own certificate. No page fails
        // here, so its login page is looked for now, and takes the question's place.
        if let url = tab.certificateNavigationURL {
            tab.openPortal(after: URLError(.serverCertificateUntrusted, userInfo: [NSURLErrorFailingURLErrorKey: url]),
                           in: web, shown: web.url?.host, certificate: url)
        }

        guard await ask(host: scope.display, fault: fault, hints: h,
                        fingerprint: fp, tab: tab, web: web, memory: memory) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        CertificateTrust.remember(scope: scope, fingerprint: fp, fault: fault, memory: tab.isPrivate ? memory : nil)
        memory.excepted.insert(scope)
        return (.useCredential, URLCredential(trust: trust))
    }

    /// The two-step warning (`CertificatePrompts.warning`): Go Back by default,
    /// and clicking through takes a second, separate decision.
    private static func ask(host: String, fault: CertificateTrust.Fault, hints: CertificateTrust.Hints, fingerprint: String,
                            tab: Tab, web: WKWebView, memory: CertificateTrust.Memory) async -> Bool {
        await CertificatePrompts.warning(host: host, fault: fault, hints: hints, fingerprint: fingerprint,
            present: { await present($0, tab: tab, web: web, memory: memory) },
            refuse: { CertificateTrust.refuse("cert " + host, memory: memory) })
    }

    // MARK: - HTTP Basic / Digest / NTLM

    /// WebKit keeps the credential in the profile's own data store, in memory, for the rest of
    /// the session or until its cookies are cleared. Never in the login keychain.
    private static func login(_ challenge: URLAuthenticationChallenge, tab: Tab, web: WKWebView) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        if let answer = await ExtensionHooks.proxySignIn(challenge, tab.profileID,
                                                       tab.certificateNavigationURL ?? web.url) { return answer }
        // Going on without a login gets the page the site's own 401, as in Chrome and Safari.
        // Cancelling the challenge would cancel the load and leave a blank tab.
        let without: (URLSession.AuthChallengeDisposition, URLCredential?) =
            (space.isProxy() ? .cancelAuthenticationChallenge : .useCredential, nil)
        guard CertificateTrust.shouldOfferLogin(space, navigationURL: tab.certificateNavigationURL ?? web.url) else {
            return without
        }
        let defaultPort = space.protocol?.lowercased() == "http" ? 80 : 443
        let site = space.port > 0 && space.port != defaultPort
            ? "\(space.host):\(space.port)" : space.host
        let memory = CertificateTrust.memory(for: tab)
        let key = "\(space.protocol ?? "")://\(site)\(space.isProxy() ? " proxy" : "")"
        guard !CertificateTrust.refused("login " + key, memory: memory) else { return without }
        let (response, user, password) = await CertificatePrompts.signIn(
            site: site, realm: space.realm, insecure: space.protocol == "http", retry: challenge.previousFailureCount > 0,
            present: { await present($0, tab: tab, web: web, memory: memory) })
        if response == .alertSecondButtonReturn { CertificateTrust.refuse("login " + key, memory: memory) }
        // Aborted: nobody could be asked, or the page has gone.
        guard response != .abort else { return (.cancelAuthenticationChallenge, nil) }
        // Some routers and printers sign in with a password and a blank username.
        guard response == .alertFirstButtonReturn, !(user.isEmpty && password.isEmpty) else { return without }
        ExtensionHooks.proxySignedIn(space, tab.profileID, user, password)
        return (.useCredential, CertificateTrust.loginCredential(user: user,
                                                password: password))
    }

    private static func present(_ alert: StyledAlert, tab: Tab, web: WKWebView,
                                memory: CertificateTrust.Memory) async -> NSApplication.ModalResponse {
        guard memory.prompt == nil, let window = web.window,
              !web.isOutOfSight, window.attachedSheet == nil else {
            // A page that never showed anything would stay blank; a shown page's own
            // request just goes without.
            if memory.prompt == nil { tab.askWhenShown() }
            return .abort
        }
        let generation = memory.generation
        memory.prompt = alert
        memory.window = window
        // A page can raise this without a click, so the way through isn't clickable until
        // the sheet has been up a moment; Go Back always is.
        let onward = alert.buttons.filter { ["Details…", "Visit This Site"].contains($0.title) && $0.isEnabled }
        onward.forEach { SitePermissionPrompt.hold($0) }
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
        guard !Task.isCancelled, CertificateTrust.stillCurrent(generation: generation, currentGeneration: memory.generation,
                           sameWeb: tab.existingWeb === web, sameWindow: web.window === window,
                           visible: !web.isOutOfSight) else { return .abort }
        return response
    }
}
