import AppKit
import WebKit

/// Camera, microphone, and location answers are scoped to a Web origin and profile. Private tab
/// answers live in memory only and disappear when the tab closes. One-time grants
/// belong to a single tab document and are never written to defaults.
@MainActor package enum SitePermissions {
    package enum Kind: String, CaseIterable, Hashable, Sendable {
        case camera, microphone, cameraAndMicrophone, location
        /// A `window.open` nothing the user did asked for. Never prompted: Ask is "block it
        /// and say so", Allow opens it, Block drops it quietly. See `Tab.createWebViewWith`.
        case popups
        /// The page `Notification` API, which only `WebNotifications`' shim gives a page.
        case notifications
        /// `queryLocalFonts`, which only VaneDevices' `DesignTools` gives a page.
        case localFonts
        /// The displays by name and place, and putting windows and full screen on them
        /// (`WindowManagement` in VaneDevices).
        case windowManagement
        /// Every MIDI port, for a page in WebMIDI.swift; the second also with system exclusive
        /// messages, which can reprogram an instrument.
        case midi, midiSysex
        init?(_ media: WKMediaCaptureType) {
            switch media {
            case .camera: self = .camera
            case .microphone: self = .microphone
            case .cameraAndMicrophone: self = .cameraAndMicrophone
            @unknown default: return nil
            }
        }
        var devices: Set<Kind> {
            self == .cameraAndMicrophone ? [.camera, .microphone] : [self]
        }
    }
    // The compatibility delegate covers the minimum runtime; macOS 27 also has a public delegate.
    package nonisolated static let supportsLocation = true
    @MainActor package final class CaptureOwner {
        weak var tab: Tab?
        package weak var web: WKWebView?
        var permissions: [Scope: Set<Kind>] = [:]
        init(tab: Tab, web: WKWebView) { self.tab = tab; self.web = web }
    }
    package static var captureOwners: [UUID: CaptureOwner] = [:]

    private static func track(scope: Scope, type: Kind, tab: Tab, web: WKWebView) {
        let owner = captureOwners[tab.id] ?? CaptureOwner(tab: tab, web: web)
        owner.permissions[scope, default: []].formUnion(type.devices)
        captureOwners[tab.id] = owner
    }

    /// Capture setters are web-view-wide; stopping one device may also end another
    /// frame's use of that device. Location has no stop API, so revocation reloads the
    /// owning page to destroy existing watches. Never request or alter macOS TCC here.
    private static func revoke(scope: Scope, type: Kind? = nil) {
        for id in Array(captureOwners.keys) {
            guard let owner = captureOwners[id], let held = owner.permissions[scope],
                  let tab = owner.tab, let web = owner.web, tab.existingWeb === web else { continue }
            let devices = type.map { held.intersection($0.devices) } ?? held
            if devices.contains(.camera) { web.setCameraCaptureState(.none, completionHandler: nil) }
            if devices.contains(.microphone) { web.stopMicrophone() }
            if devices.contains(.location) {
                // Reload can be cancelled without destroying the old watches. Keep
                // ownership until commit/destruction so a later revocation can retry.
                tab.endPermissionDocument(navigationStarted: true)
                web.reload()
            } else {
                owner.permissions[scope]?.subtract(devices)
            }
        }
    }

    package static var defaults: UserDefaults = .vane
    package static var privateAnswers: [UUID: [String: Bool]] = [:]
    package static var onceAnswers: [UUID: [Scope: Set<Kind>]] = [:]
    /// What a page may ask for without a click.
    private static let clickless: Set<Kind> = [.location, .midi, .midiSysex]
    private struct Question: Hashable { let scope: Scope, type: Kind }
    /// Those the user left unanswered (Not Now, or navigating past it). Search pages ask for the
    /// location on every load, so until Vane quits these are asked again only on a click, and
    /// location only in a document that hasn't asked yet: WebKit keeps a denial for its lifetime.
    private static var unanswered: Set<Question> = []
    @MainActor private final class Pending {
        let token = UUID()
        let scope: Scope
        let type: Kind
        let presentation: SitePermissionPrompt
        var closeObserver: NSObjectProtocol?
        var monitor: Task<Void, Never>?
        weak var window: NSWindow?
        init(scope: Scope, type: Kind, presentation: SitePermissionPrompt, window: NSWindow) {
            self.scope = scope; self.type = type; self.presentation = presentation; self.window = window
        }
        func stopObserving() {
            monitor?.cancel(); monitor = nil
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
        }
    }
    private static var pending: [UUID: Pending] = [:]
    /// How many of a tab's requests wait for the question on screen.
    private static var inLine: [UUID: Int] = [:]
    private static let prefix = "sitePermission.v2."

    package struct Scope: Hashable, Sendable {
        package let scheme: String
        package let host: String
        package let port: Int
        package let profileID: UUID
        package let privateTabID: UUID?

        package init?(scheme: String, host: String, port: Int, profileID: UUID,
              privateTabID: UUID? = nil) {
            let scheme = scheme.lowercased(), host = host.lowercased()
            guard (scheme == "https" || scheme == "http"), !host.isEmpty,
                  (0...65535).contains(port) else { return nil }
            self.scheme = scheme
            self.host = host
            self.port = port == 0 ? (scheme == "https" ? 443 : 80) : port
            self.profileID = profileID
            self.privateTabID = privateTabID
        }

        package init?(url: URL?, profileID: UUID, privateTabID: UUID? = nil) {
            guard let url, let scheme = url.scheme, let host = url.host else { return nil }
            self.init(scheme: scheme, host: host, port: url.port ?? 0,
                      profileID: profileID, privateTabID: privateTabID)
        }

        package var origin: String {
            let hostname = host.contains(":") ? "[\(host)]" : host
            let defaultPort = scheme == "https" ? 443 : 80
            return "\(scheme)://\(hostname)" + (port == defaultPort ? "" : ":\(port)")
        }
    }

    package static func scope(for tab: Tab) -> Scope? {
        Scope(url: tab.currentURL, profileID: tab.profileID,
              privateTabID: tab.isPrivate ? tab.id : nil)
    }

    private static func label(_ type: Kind) -> String { type.rawValue }

    /// The question waiting in `tabID`'s window, for an agent told it must wait for the user.
    package static func waiting(tabID: UUID) -> String? {
        pending[tabID].map { "\($0.scope.host) asks to \(phrase($0.type))" }
    }

    private static func phrase(_ type: Kind) -> String {
        switch type {
        case .camera: "use your camera"
        case .microphone: "use your microphone"
        case .cameraAndMicrophone: "use your camera and microphone"
        case .location: "access your location"
        case .popups: "open pop-up windows"
        case .notifications: "show notifications"
        case .localFonts: "use the fonts installed on your Mac"
        case .windowManagement: "manage windows on all your displays"
        case .midi: "use your MIDI devices"
        case .midiSysex: "control and reprogram your MIDI devices"
        }
    }

    private static func key(scope: Scope, type: Kind) -> String {
        prefix + scope.profileID.uuidString.lowercased() + "." + label(type) + "."
            + scope.scheme + "." + String(scope.port) + "." + scope.host
    }

    package static func remembered(scope: Scope, type: Kind) -> Bool? {
        let name = key(scope: scope, type: type)
        if let tabID = scope.privateTabID { return privateAnswers[tabID]?[name] }
        return defaults.object(forKey: name) as? Bool
    }

    package static func remember(scope: Scope, type: Kind, allow: Bool) {
        cancelPrompts(scope: scope, type: type)
        unanswered.remove(Question(scope: scope, type: type))
        let name = key(scope: scope, type: type)
        if let tabID = scope.privateTabID { privateAnswers[tabID, default: [:]][name] = allow }
        else { defaults.set(allow, forKey: name) }
        if !allow { revoke(scope: scope, type: type) }
        if type == .notifications { WebNotifications.permissionChanged() }
    }

    private static func forget(scope: Scope, type: Kind) {
        unanswered.remove(Question(scope: scope, type: type))
        let name = key(scope: scope, type: type)
        if let tabID = scope.privateTabID { privateAnswers[tabID]?.removeValue(forKey: name) }
        else { defaults.removeObject(forKey: name) }
        if type == .notifications { WebNotifications.permissionChanged() }
    }

    /// A Block covering a requested device wins even against an older pair Allow.
    package static func effective(scope: Scope, type: Kind, tabID: UUID? = nil) -> Bool? {
        // An extension's `contentSettings` rule wins over the user's answer, as in Chrome.
        // Its Ask still honours this tab's Allow Once.
        // ponytail: an Allow given under it lasts this document only.
        if let forced = ExtensionHooks.forcedContentSetting(scope, type, { effective(scope: scope, type: $0, tabID: tabID) }) {
            return forced ?? (tabID.flatMap { onceAnswers[$0]?[scope] }?.contains(type) == true ? true : nil)
        }
        let once = tabID.flatMap { onceAnswers[$0]?[scope] } ?? []
        // Notification Center keeps delivered ones outside Vane; private tabs say no, as Chrome's do.
        if type == .notifications, scope.privateTabID != nil { return false }
        if type == .location || type == .popups || type == .notifications || type == .localFonts || type == .windowManagement {
            return remembered(scope: scope, type: type) ?? (once.contains(type) ? true : nil)
        }
        if type == .midi || type == .midiSysex {
            // The two go together as in Chrome: whoever may reprogram a device may use it, and
            // a site that may not use them may not reprogram them.
            let midi = remembered(scope: scope, type: .midi)
            let sysex = remembered(scope: scope, type: .midiSysex) ?? (once.contains(.midiSysex) ? true : nil)
            if type == .midiSysex { return midi == false ? false : sysex }
            return midi ?? (once.contains(.midi) || sysex == true ? true : nil)
        }
        let pair = remembered(scope: scope, type: .cameraAndMicrophone)
        let camera = remembered(scope: scope, type: .camera)
        let microphone = remembered(scope: scope, type: .microphone)
        let oncePair: Bool? = once.contains(.cameraAndMicrophone) ? true : nil
        let cameraAnswer = camera ?? pair ?? (once.contains(.camera) ? true : nil) ?? oncePair
        let microphoneAnswer = microphone ?? pair ?? (once.contains(.microphone) ? true : nil) ?? oncePair
        switch type {
        case .camera:
            if camera == false || pair == false { return false }
            return cameraAnswer
        case .microphone:
            if microphone == false || pair == false { return false }
            return microphoneAnswer
        case .cameraAndMicrophone:
            if pair == false || camera == false || microphone == false { return false }
            if pair == true { return true }
            return cameraAnswer == true && microphoneAnswer == true ? true : nil
        case .location, .popups, .notifications, .localFonts, .windowManagement, .midi, .midiSysex: return nil
        }
    }

    /// What `navigator.permissions.query` tells a page: what asking now would get it. A page that
    /// can't be seen is refused even with an Allow (`decide`), so it isn't told "granted".
    /// WebKit names only the page, so a frame inside it hears the page's answer, though its own
    /// request is refused; and a later change reaches the page only when it asks again.
    static func queried(_ name: String, scope: Scope?, tabID: UUID, visible: Bool) -> WKPermissionDecision {
        let kinds: [String: Kind] = ["camera": .camera, "microphone": .microphone, "geolocation": .location]
        guard let type = kinds[name], let scope, let answer = effective(scope: scope, type: type, tabID: tabID) else { return .prompt }
        return !answer ? .deny : visible ? .grant : .prompt
    }

    /// Preserve the untouched device's pair answer when the panel changes one device.
    package static func set(scope: Scope, type: Kind, answer: Bool?, tabID: UUID? = nil) {
        cancelPrompts(scope: scope, type: type)
        // Split a combined one-time grant just like a saved combined answer, so changing
        // Camera to Ask does not also discard Microphone's one-time access.
        for id in Array(onceAnswers.keys) {
            guard var grants = onceAnswers[id]?[scope] else { continue }
            if type == .camera || type == .microphone, grants.contains(.cameraAndMicrophone) {
                grants.formUnion([.camera, .microphone])
                grants.remove(.cameraAndMicrophone)
            }
            grants.remove(type)
            onceAnswers[id]?[scope] = grants.isEmpty ? nil : grants
            if onceAnswers[id]?.isEmpty == true { onceAnswers.removeValue(forKey: id) }
        }
        if type == .camera || type == .microphone || type == .cameraAndMicrophone,
           let pair = remembered(scope: scope, type: .cameraAndMicrophone) {
            for kind in [Kind.camera, .microphone]
            where remembered(scope: scope, type: kind) == nil {
                remember(scope: scope, type: kind, allow: pair)
            }
            forget(scope: scope, type: .cameraAndMicrophone)
        }
        if let answer { remember(scope: scope, type: type, allow: answer) }
        else { forget(scope: scope, type: type) }
        if answer == nil { revoke(scope: scope, type: type) }
        // An allowed Reprogram would keep plain use allowed too, or bring itself back with it later.
        if type == .midi, answer != true, remembered(scope: scope, type: .midiSysex) != false {
            set(scope: scope, type: .midiSysex, answer: nil, tabID: tabID)
        }
    }

    static func makePrompt(scope: Scope, type: Kind) -> SitePermissionPrompt {
        let symbol: String = switch type {
        case .camera: "video.fill"
        case .microphone: "mic.fill"
        case .cameraAndMicrophone: "video.badge.waveform.fill"
        case .location: "location.fill"
        case .popups: "macwindow.on.rectangle"
        case .notifications: "bell.fill"
        case .localFonts: "textformat"
        case .windowManagement: "display.2"
        case .midi, .midiSysex: "pianokeys"
        }
        let site = scope.scheme == "https" ? String(scope.origin.dropFirst("https://".count)) : scope.origin
        return SitePermissionPrompt(
            message: "Allow \(site) to \(phrase(type))?",
            information: "\(scope.origin) — Allow Once lasts until this tab navigates or closes. " +
                (scope.privateTabID == nil ? "Allow remembers your choice for this site in this profile."
                 : "Private permissions are never saved and last only in this private tab.")
                // macOS has no question of its own for these.
                + (type == .localFonts ? " The list of fonts can help the site recognize this Mac."
                   : [.windowManagement, .midi, .midiSysex].contains(type) ? "" : " macOS authorization is separate and may still prevent access."),
            persistentAllowTitle: scope.privateTabID == nil ? "Always Allow" : "Allow for This Private Tab",
            symbol: symbol)
    }

    /// The device choosers (DeviceAccess), file access questions and the tab-share picker are
    /// these bubbles too, and nothing may stack on them.
    package static func activePrompt(in window: NSWindow) -> SitePermissionPrompt? {
        pending.values.first { $0.window === window }?.presentation ?? DevicesHooks.prompt(window)
            ?? TabShareHooks.prompt(window)
    }

    /// The page, and for camera and microphone also a frame of the page's own origin: it can do
    /// all the page can, and Zoom runs its whole meeting in one.
    private static func mayAsk(_ type: Kind, frame: WKFrameInfo, top: WKSecurityOrigin) -> Bool {
        if frame.isMainFrame { return true }
        let own = frame.securityOrigin
        return type.devices.isSubset(of: [.camera, .microphone]) && !own.host.isEmpty
            && own.protocol == top.protocol && own.host == top.host && own.port == top.port
    }

    /// Capture public lifecycle identity synchronously at the delegate boundary. A
    /// WKFrameInfo exposes no original document ID or exhaustive subframe destruction
    /// notifications, so another origin's embedded requests cannot safely enter our saved policy.
    package static func handle(origin: WKSecurityOrigin, frame: WKFrameInfo, type: Kind,
                       tab: Tab, web: WKWebView,
                       completion: @escaping @MainActor (WKPermissionDecision) -> Void) {
        guard mayAsk(type, frame: frame, top: origin), let window = web.window, tab.existingWeb === web else { completion(.deny); return }
        let generation = tab.permissionGeneration
        Task { @MainActor in
            completion(await decide(origin: origin, frame: frame, type: type, tab: tab, web: web,
                                    generation: generation, window: window))
        }
    }

    private static func decide(origin: WKSecurityOrigin, frame: WKFrameInfo, type: Kind,
                               tab: Tab, web: WKWebView, generation: UInt, window: NSWindow) async -> WKPermissionDecision {
        guard let document = await SitePermissionDocument.capture(tab: tab, web: web, topOrigin: origin, frame: frame,
                                                                  generation: generation, window: window)
        else { return .deny }
        let scope = document.scope
        return await request(scope: scope, type: type, tabID: tab.id, window: window, clicked: document.clicked,
                             isCurrent: { document.ownerIsCurrent }, validate: { await document.isCurrent() },
                             onGrant: { [weak tab, weak web] in
            if let tab, let web { track(scope: scope, type: type, tab: tab, web: web) }
        })
    }

    /// The same request path is used by WebKit and popup fixtures. Only the requesting
    /// window owns the popover; detached pages and stale documents fail closed.
    static func request(scope: Scope, type: Kind, tabID: UUID,
                        window: NSWindow?, clicked: Bool = true,
                        isCurrent: @escaping @MainActor () -> Bool,
                        validate: @escaping @MainActor () async -> Bool = { true },
                        onGrant: @escaping @MainActor () -> Void = {}) async -> WKPermissionDecision {
        guard !Task.isCancelled, isCurrent(), let window,
              scope.privateTabID == nil || scope.privateTabID == tabID else { return .deny }
        guard type != .location || supportsLocation else { return .deny }
        // One at a time in a window, as in Chrome: what asks while a question is up waits for its
        // turn, and what that question asked for too takes its answer.
        var answered = false
        while true {
            guard await validate(), !Task.isCancelled, isCurrent() else { return .deny }
            if let known = effective(scope: scope, type: type, tabID: tabID) {
                if known { onGrant() }
                return known ? .grant : .deny
            }
            guard !answered, window.attachedSheet == nil else { return .deny }
            guard let open = activePrompt(in: window) else { break }
            guard inLine[tabID, default: 0] < 8 else { return .deny }
            inLine[tabID, default: 0] += 1
            defer { inLine[tabID] = inLine[tabID].flatMap { $0 > 1 ? $0 - 1 : nil } }
            answered = pending[tabID].map { $0.scope == scope && type.devices.isSubset(of: $0.type.devices) } ?? false
            while activePrompt(in: window) === open, !Task.isCancelled, isCurrent() {
                // One put away with its own tab may be long in coming back.
                guard !open.isAway else { return .deny }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard pending[tabID] == nil else { return .deny }
        let question = Question(scope: scope, type: type)
        if clickless.contains(type) {
            guard clicked || !unanswered.contains(question) else { return .deny }
            unanswered.insert(question)  // until an answer below, or Site Controls, takes it out
        }
        let presentation = makePrompt(scope: scope, type: type)
        let prompt = Pending(scope: scope, type: type, presentation: presentation, window: window)
        pending[tabID] = prompt
        let token = prompt.token
        prompt.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                Task { @MainActor in
                    if pending[tabID]?.token == token { cancel(tabID: tabID) }
                }
            }
        // Poll only while a popover is pending. Check the isolated document token and
        // presentation changes such as hiding or window transfer between callbacks.
        prompt.monitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, pending[tabID] === prompt else { return }
                let valid = await validate()
                if pending[tabID] === prompt && (!valid || !isCurrent()) { cancel(tabID: tabID); return }
            }
        }
        // An auto-hidden Little Vane or Peek bar comes back for the question and stays for it.
        let bar = TabStore.all.first { $0.isLittle && $0.window === window }
        bar?.barHeld += 1
        let response = await withTaskCancellationHandler {
            await presentation.present(in: window, tabID: tabID)
        } onCancel: {
            Task { @MainActor in
                if pending[tabID] === prompt { cancel(tabID: tabID) }
            }
        }
        bar?.barHeld -= 1
        guard pending[tabID] === prompt else { return .deny }
        let valid = await validate()
        guard pending[tabID] === prompt else { return .deny }
        pending.removeValue(forKey: tabID)
        prompt.stopObserving()
        guard valid, !Task.isCancelled, isCurrent() else { return .deny }
        switch response {
        case .alertFirstButtonReturn, .alertSecondButtonReturn:
            // A saved Allow is also this document's: an extension's Ask rule hides the saved one.
            onceAnswers[tabID, default: [:]][scope, default: []].insert(type)
            unanswered.remove(question)
            if response == .alertSecondButtonReturn { remember(scope: scope, type: type, allow: true) }
        case .alertThirdButtonReturn:
            remember(scope: scope, type: type, allow: false)
        default: return .deny
        }
        SiteChanges.shared.bump()
        if response != .alertThirdButtonReturn { onGrant() }
        return response == .alertThirdButtonReturn ? .deny : .grant
    }

    private static func cancel(tabID: UUID) {
        guard let prompt = pending.removeValue(forKey: tabID) else { return }
        prompt.stopObserving()
        prompt.presentation.finish(.abort)
    }

    private static func cancelPrompts(scope: Scope, type: Kind? = nil) {
        for id in Array(pending.keys) {
            guard let prompt = pending[id], prompt.scope == scope else { continue }
            if type == nil || !type!.devices.isDisjoint(with: prompt.type.devices) { cancel(tabID: id) }
        }
    }

    static func endDocument(tabID: UUID, navigationStarted: Bool = false) {
        cancel(tabID: tabID)
        guard !navigationStarted else { return }
        captureOwners.removeValue(forKey: tabID)
        if onceAnswers.removeValue(forKey: tabID) != nil { SiteChanges.shared.bump() }
    }

    static func isAllowedOnce(scope: Scope, type: Kind, tabID: UUID) -> Bool {
        // The pill asks for eight kinds on every change to its page; hardly any page has a grant.
        guard onceAnswers[tabID]?[scope]?.isEmpty == false else { return false }
        return effective(scope: scope, type: type) == nil && effective(scope: scope, type: type, tabID: tabID) == true
    }

    /// Forget one saved answer and leave the site's others alone.
    package static func reset(_ grant: Grant) {
        cancelPrompts(scope: grant.scope, type: grant.type)
        revoke(scope: grant.scope, type: grant.type)
        for id in Array(onceAnswers.keys) {
            onceAnswers[id]?[grant.scope]?.remove(grant.type)
        }
        forget(scope: grant.scope, type: grant.type)
    }

    package static func reset(scope: Scope) {
        cancelPrompts(scope: scope)
        revoke(scope: scope)
        for id in Array(onceAnswers.keys) {
            onceAnswers[id]?.removeValue(forKey: scope)
            if onceAnswers[id]?.isEmpty == true { onceAnswers.removeValue(forKey: id) }
        }
        for type in Kind.allCases {
            forget(scope: scope, type: type)
        }
    }

    package static func forgetPrivate(tabID: UUID) {
        endDocument(tabID: tabID)
        unanswered = unanswered.filter { $0.scope.privateTabID != tabID }
        privateAnswers.removeValue(forKey: tabID)
    }

    /// Origin → saved Notifications answer: what the shim reports as `Notification.permission`
    /// before the page can ask. A private tab has only its own answers.
    package static func notificationAnswers(profileID: UUID, privateTabID: UUID?) -> [String: Bool] {
        let saved: [String: Any] = privateTabID.map { privateAnswers[$0] ?? [:] } ?? defaults.dictionaryRepresentation()
        var out: [String: Bool] = [:]
        for (name, value) in saved {
            guard let parsed = parse(key: name), parsed.what == "Notifications", parsed.scope.profileID == profileID,
                  let allow = value as? Bool else { continue }
            out[parsed.scope.origin] = allow
        }
        return out
    }

    package struct Grant: Identifiable, Equatable, Sendable {
        package let scope: Scope
        let type: Kind
        package let what: String
        package let allowed: Bool
        package var id: String { scope.origin + "." + what }
    }

    /// Old host-only keys cannot safely map to one origin or profile, so they are ignored.
    package static func parse(key: String) -> (scope: Scope, type: Kind, what: String)? {
        guard key.hasPrefix(prefix) else { return nil }
        let fields = key.dropFirst(prefix.count)
            .split(separator: ".", maxSplits: 4, omittingEmptySubsequences: false)
        guard fields.count == 5, let profileID = UUID(uuidString: String(fields[0])),
              let port = Int(fields[3]),
              let scope = Scope(scheme: String(fields[2]), host: String(fields[4]),
                                port: port, profileID: profileID) else { return nil }
        guard let type = Kind(rawValue: String(fields[1])) else { return nil }
        let what = switch type {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .cameraAndMicrophone: "Camera and microphone"
        case .location: "Location"
        case .popups: "Pop-ups"
        case .notifications: "Notifications"
        case .localFonts: "Fonts"
        case .windowManagement: "Window management"
        case .midi: "MIDI devices"
        case .midiSysex: "Reprogram MIDI devices"
        }
        return (scope, type, what)
    }

    package static func all(profileID: UUID) -> [Grant] {
        defaults.dictionaryRepresentation().compactMap { name, value in
            guard let parsed = parse(key: name), parsed.scope.profileID == profileID,
                  let allowed = value as? Bool else { return nil }
            return Grant(scope: parsed.scope, type: parsed.type, what: parsed.what, allowed: allowed)
        }
        .sorted { $0.id < $1.id }
    }

    /// A global reset also removes old host-only keys. Private answers are never persisted.
    package static func resetAll(profileID: UUID? = nil) {
        let scopes = Set(captureOwners.values.flatMap { $0.permissions.keys })
        for scope in scopes where profileID == nil || scope.profileID == profileID { revoke(scope: scope) }
        for id in Array(pending.keys) where profileID == nil || pending[id]?.scope.profileID == profileID {
            cancel(tabID: id)
        }
        for id in Array(onceAnswers.keys) {
            onceAnswers[id] = onceAnswers[id]?.filter { profileID != nil && $0.key.profileID != profileID }
            if onceAnswers[id]?.isEmpty == true { onceAnswers.removeValue(forKey: id) }
        }
        unanswered = unanswered.filter { profileID != nil && $0.scope.profileID != profileID }
        for name in defaults.dictionaryRepresentation().keys where name.hasPrefix("sitePermission.") {
            if let profileID, parse(key: name)?.scope.profileID != profileID { continue }
            defaults.removeObject(forKey: name)
        }
        if let profileID {
            for tabID in Array(privateAnswers.keys) {
                privateAnswers[tabID] = privateAnswers[tabID]?.filter {
                    parse(key: $0.key)?.scope.profileID != profileID
                }
            }
        } else { privateAnswers.removeAll() }
        WebNotifications.permissionChanged()
    }
}
