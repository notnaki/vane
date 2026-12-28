import AppKit
import SwiftUI
import WebKit
import vane

/// SwiftUI has a `Tab` too; in this module the name means the browser tab.
typealias Tab = vane.Tab

/// What the device APIs Vane adds to WebKit (Web Serial, WebHID, WebUSB, Web Bluetooth, Web MIDI)
/// have in common: who may ask, how a click is proven, where grants live, the chooser
/// bubble, and the one place the rest of the app tells them all that a tab, document or
/// profile ended. Each API's own file holds its page script and its rules.
@MainActor package enum DeviceAccess {
    typealias Scope = SitePermissions.Scope

    // MARK: - The app's side

    /// Connects these APIs to the hooks `vane` calls them through.
    package static func install() {
        DevicesHooks.install = { c in
            WebSerial.install(on: c)
            FileSystemAccess.install(on: c)
            WebHID.install(on: c)
            WebUSB.install(on: c)
            WebBluetooth.install(on: c)
            ProtocolHandlers.install(on: c)
            // Before the two that put their own `permissions.query` over the prototype's, which it changes.
            WindowManagement.install(on: c)
            DesignTools.install(on: c)
            WebKeyboard.install(on: c)
            WebMIDI.install(on: c)
        }
        DevicesHooks.attach = { tab, web in
            web.configuration.userContentController.add(WeakHandler(tab), contentWorld: WebSerial.gestureWorld, name: WebSerial.gestureName)
            WebSerial.attach(tab, to: web)
            FileSystemAccess.attach(tab, to: web)
            web.configuration.userContentController.add(WeakHandler(tab), contentWorld: WebHID.gestureWorld, name: WebHID.gestureName)
            WebHID.attach(tab, to: web)
            web.configuration.userContentController.add(WeakHandler(tab), contentWorld: WebUSB.gestureWorld, name: WebUSB.gestureName)
            WebUSB.attach(tab, to: web)
            web.configuration.userContentController.add(WeakHandler(tab), contentWorld: WebBluetooth.gestureWorld, name: WebBluetooth.gestureName)
            WebBluetooth.attach(tab, to: web)
            ProtocolHandlers.attach(tab, to: web)
            DesignTools.attach(tab, to: web)
            WindowManagement.attach(tab, to: web)
            WebKeyboard.attach(tab, to: web)
            WebMIDI.attach(tab, to: web)
        }
        DevicesHooks.detach = { old in
            WebSerial.detach(from: old)
            FileSystemAccess.detach(from: old)
            WebHID.detach(from: old)
            WebUSB.detach(from: old)
            WebBluetooth.detach(from: old)
            ProtocolHandlers.detach(from: old)
            DesignTools.detach(from: old)
            WindowManagement.detach(from: old)
            WebKeyboard.detach(from: old)
            WebMIDI.detach(from: old)
        }
        DevicesHooks.gesture = { m, tab in
            // Only the user's own click or key counts.
            let vouched = tab.hasRecentUserInput
            if m.name == WebSerial.gestureName { if vouched { WebSerial.gesture(m, tab: tab) }; return true }
            if m.name == WebHID.gestureName { if vouched { WebHID.gesture(m, tab: tab) }; return true }
            if m.name == WebUSB.gestureName { if vouched { WebUSB.gesture(m, tab: tab) }; return true }
            if m.name == WebBluetooth.gestureName { if vouched { WebBluetooth.gesture(m, tab: tab) }; return true }
            if m.name == ProtocolHandlers.messageName { ProtocolHandlers.receive(m, tab: tab); return true }
            return false
        }
        DevicesHooks.forgetPrivate = { tabID in
            forgetPrivate(tabID: tabID)
            FileSystemAccess.forgetPrivate(tabID: tabID)
        }
        DevicesHooks.endDocument = { tabID, navigationStarted in
            endDocument(tabID: tabID, navigationStarted: navigationStarted)
            FileSystemAccess.endDocument(tabID: tabID, navigationStarted: navigationStarted)
            DesignTools.endDocument(tabID: tabID)
            if !navigationStarted {
                WindowManagement.endDocument(tabID: tabID)
                WebKeyboard.endDocument(tabID: tabID)
            }
        }
        DevicesHooks.fullscreenChanged = { WindowManagement.fullscreenChanged(tab: $0, web: $1) }
        DevicesHooks.windowChanged = { WindowManagement.windowChanged($0) }
        DevicesHooks.lockedKey = { WebKeyboard.key($0) }
        DevicesHooks.holdsEscape = { WebKeyboard.holdsEscape($0) }
        DevicesHooks.forgetAll = { forgetAll(profileID: $0) }
        DevicesHooks.inUse = { inUse(tabID: $0) }
        DevicesHooks.prompt = { chooser(in: $0) ?? FileSystemAccess.prompt(in: $0) ?? ProtocolHandlers.prompt(in: $0) }
        DevicesHooks.grantNames = { kind, scope in
            switch kind {
            case .serial: WebSerial.grants(scope: scope).map(\.name)
            case .hid: WebHID.grants(scope: scope).map(\.name)
            case .usb: WebUSB.grants(scope: scope).map(\.name)
            case .bluetooth: WebBluetooth.grants(scope: scope).map(\.name)
            }
        }
        DevicesHooks.forget = { kind, scope, i in
            switch kind {
            case .serial:
                let all = WebSerial.grants(scope: scope)
                if all.indices.contains(i) { WebSerial.forget(scope: scope, id: all[i].id) }
            case .hid:
                let all = WebHID.grants(scope: scope)
                if all.indices.contains(i) { WebHID.forget(scope: scope, id: all[i].id) }
            case .usb:
                let all = WebUSB.grants(scope: scope)
                if all.indices.contains(i) { WebUSB.forget(scope: scope, id: all[i].id) }
            case .bluetooth:
                let all = WebBluetooth.grants(scope: scope)
                if all.indices.contains(i) { WebBluetooth.forget(scope: scope, id: all[i].id) }
            }
        }
        DevicesHooks.listed = { listed(profileID: $0) + ProtocolHandlers.listed(profileID: $0) }
        DevicesHooks.linkAddress = { ProtocolHandlers.address(for: $0, profileID: $1) }
        DevicesHooks.linkHandlers = { ProtocolHandlers.rows(on: $0) }
        DevicesHooks.toggleLinkHandler = { ProtocolHandlers.toggle($0, on: $1) }
    }

    /// A profile is going, or Reset Permissions (every profile when nil).
    static func forgetAll(profileID: UUID? = nil) {
        WebSerial.forgetAll(profileID: profileID)
        WebHID.forgetAll(profileID: profileID)
        WebUSB.forgetAll(profileID: profileID)
        WebBluetooth.forgetAll(profileID: profileID)
        ProtocolHandlers.forgetAll(profileID: profileID)
    }

    static func forgetPrivate(tabID: UUID) {
        WebSerial.forgetPrivate(tabID: tabID)
        WebHID.forgetPrivate(tabID: tabID)
        WebUSB.forgetPrivate(tabID: tabID)
        WebBluetooth.forgetPrivate(tabID: tabID)
    }

    static func endDocument(tabID: UUID, navigationStarted: Bool) {
        WebSerial.endDocument(tabID: tabID, navigationStarted: navigationStarted)
        WebHID.endDocument(tabID: tabID, navigationStarted: navigationStarted)
        WebUSB.endDocument(tabID: tabID, navigationStarted: navigationStarted)
        WebBluetooth.endDocument(tabID: tabID, navigationStarted: navigationStarted)
        ProtocolHandlers.endDocument(tabID: tabID, navigationStarted: navigationStarted)
        WebMIDI.endDocument(tabID: tabID, navigationStarted: navigationStarted)
    }

    /// A tab talking to hardware is busy, however long it has been in the background, and one part-way
    /// through saving a file. The camera and microphone too: a page that records plays nothing itself.
    static func inUse(tabID: UUID) -> Bool {
        if let web = SitePermissions.captureOwners[tabID]?.web,
           web.cameraCaptureState != .none || web.microphoneCaptureState != .none { return true }
        return WebSerial.hasOpenPort(tabID: tabID) || WebHID.hasOpenDevice(tabID: tabID)
            || WebUSB.hasOpenDevice(tabID: tabID) || WebBluetooth.hasConnection(tabID: tabID) || WebMIDI.isConnected(tabID: tabID)
            || FileSystemAccess.isWriting(tabID: tabID)
    }

    /// The chooser open in this window, if any.
    static func chooser(in window: NSWindow) -> SitePermissionPrompt? {
        WebSerial.chooser(in: window) ?? WebHID.chooser(in: window) ?? WebUSB.chooser(in: window)
            ?? WebBluetooth.chooser(in: window)
    }

    /// Every device this profile's sites were given, one Settings → Site Permissions row each.
    static func listed(profileID: UUID) -> [DevicesHooks.Listed] {
        WebSerial.all(profileID: profileID).map { entry in
            DevicesHooks.Listed(id: "serial." + entry.grant.id, origin: entry.scope.origin, text: "Serial port: " + entry.grant.name, name: entry.grant.name) {
                WebSerial.forget(scope: entry.scope, id: entry.grant.id)
                SiteChanges.shared.bump()
            }
        } + WebHID.all(profileID: profileID).map { entry in
            DevicesHooks.Listed(id: "hid." + entry.grant.id, origin: entry.scope.origin, text: "HID device: " + entry.grant.name, name: entry.grant.name) {
                WebHID.forget(scope: entry.scope, id: entry.grant.id)
                SiteChanges.shared.bump()
            }
        } + WebUSB.all(profileID: profileID).map { entry in
            DevicesHooks.Listed(id: "usb." + entry.grant.id, origin: entry.scope.origin, text: "USB device: " + entry.grant.name, name: entry.grant.name) {
                WebUSB.forget(scope: entry.scope, id: entry.grant.id)
            }
        } + WebBluetooth.all(profileID: profileID).map { entry in
            DevicesHooks.Listed(id: "bluetooth." + entry.grant.id, origin: entry.scope.origin, text: "Bluetooth device: " + entry.grant.name, name: entry.grant.name) {
                WebBluetooth.forget(scope: entry.scope, id: entry.grant.id)
            }
        }
    }

    // MARK: - Who may ask

    /// HTTPS, or HTTP to this Mac itself. Mirrors the page's `isSecureContext`, so not
    /// `DeveloperMode.isLocal`: that one also takes `0.0.0.0`, which is no loopback address and no secure context.
    nonisolated static func isSecure(_ scope: Scope) -> Bool {
        if scope.scheme == "https" { return true }
        let host = scope.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Exactly localhost, as WebKit's isSecureContext has it; `*.localhost` is not one.
        if host == "localhost" { return true }
        // inet_pton, not a resolver: a name is never looked up to decide this.
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return v4.s_addr & 0xff == 127 }    // network order: first octet
        return inet_pton(AF_INET6, host, &v6) == 1 && withUnsafeBytes(of: &v6) { $0.dropLast().allSatisfy { $0 == 0 } && $0.last == 1 }
    }

    /// The main-frame document that sent this, in a secure context; nil for anything else.
    static func scope(of message: WKScriptMessage, tab: Tab) -> Scope? {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame,
              let scope = Scope(scheme: origin.protocol, host: origin.host, port: origin.port, profileID: tab.profileID,
                                privateTabID: tab.isPrivate ? tab.id : nil), isSecure(scope) else { return nil }
        return scope
    }

    /// Run in a world page code cannot reach, so "the user just clicked" is not the page's to claim.
    static func gestureScript(event: String, handler: String) -> String {
        """
        addEventListener('\(event)', () => {
          if (navigator.userActivation.isActive) webkit.messageHandlers.\(handler).postMessage(1);
        }, true);
        """
    }

    /// What every device page script starts with: the bridge call, errors, `on…` attributes
    /// and BufferSource reading. `unavailable` is the rejection when the bridge itself fails.
    static func pagePrelude(unavailable: String) -> String {
        """
        const post = handler.postMessage.bind(handler);
          const activation = navigator.userActivation;
          const toBase64 = Uint8Array.prototype.toBase64, fromBase64 = Uint8Array.fromBase64;
          const fail = (name, message) => name === 'TypeError' ? new TypeError(message) : new DOMException(message, name);
          const call = async (op, args) => {
            let reply;
            try { reply = await post({ op, ...args }); } catch (e) { throw fail(\(unavailable)); }
            if (reply && reply.error) throw fail(reply.error[0], reply.error[1]);
            return reply ? reply.value : undefined;
          };
          const bytes = text => new DataView(fromBase64.call(Uint8Array, text).buffer);
          const handlerAttribute = (target, type) => {
            const set = new WeakMap();
            Object.defineProperty(target.prototype, 'on' + type, { configurable: true, enumerable: true,
              get() { return set.get(this) || null; },
              set(value) {
                if (set.has(this)) this.removeEventListener(type, set.get(this));
                set.delete(this);
                if (typeof value === 'function') { set.set(this, value); this.addEventListener(type, value); }
              } });
          };
          const view = data => {
            const tag = Object.prototype.toString.call(data);
            if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
            if (tag === '[object ArrayBuffer]' || tag === '[object SharedArrayBuffer]') return new Uint8Array(data);
            throw new TypeError('The provided value is not of type BufferSource.');
          };
          const expose = pairs => {
            for (const [target, name] of pairs) {
              Object.defineProperty(target.prototype, Symbol.toStringTag, { value: name, configurable: true });
              Object.defineProperty(window, name, { value: target, writable: true, configurable: true });
            }
          };
        """
    }

    // MARK: - The chooser

    /// The user's answer to a chooser, or false. Only the window showing this page can be
    /// asked, only when nothing else is asking there, and only while the page that asked
    /// stays the page on screen. `hold` is told the bubble (and its window) while it is up.
    static func choose(tab: Tab, web: WKWebView, scope: Scope, busy: Bool, width: CGFloat = 300,
                       hold: (SitePermissionPrompt?, NSWindow?) -> Void,
                       content: @escaping (_ site: String, _ respond: @escaping (Bool) -> Void) -> AnyView) async -> Bool {
        // The bubble names the origin that asked; that has to be the one in the address bar.
        guard scope == SitePermissions.scope(for: tab), !busy,
              let window = web.window, window.isVisible, !web.isOutOfSight, window.attachedSheet == nil,
              SitePermissions.activePrompt(in: window) == nil else { return false }
        let site = scope.scheme == "https" ? String(scope.origin.dropFirst("https://".count)) : scope.origin
        let prompt = SitePermissionPrompt(width: width) { respond in
            content(site) { respond($0 ? .OK : .abort) }
        }
        hold(prompt, window)
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                if tab.existingWeb !== web || web.window !== window || web.isOutOfSight { prompt.finish(.abort) }
            }
        }
        let response = await prompt.present(in: window, tabID: tab.id)
        monitor.cancel()
        hold(nil, nil)
        return response == .OK
    }
}

/// Grants for one kind of device, per origin and profile. Regular tabs keep theirs in
/// UserDefaults under `prefix` (which backups leave out); private tabs keep theirs in
/// memory until the tab closes. `lasting` says which grants may outlive the device being
/// plugged in: the others stay in memory too, and `drop` ends them.
@MainActor final class DeviceGrants<Grant: Codable & Equatable & Sendable> {
    typealias Scope = SitePermissions.Scope
    private let prefix: String
    private let defaults: UserDefaults
    private let lasting: (Grant) -> Bool
    private var privateGrants: [UUID: [String: [Grant]]] = [:]
    private var memory: [String: [Grant]] = [:]

    init(prefix: String, defaults: UserDefaults = .vane, lasting: @escaping (Grant) -> Bool = { _ in true }) {
        self.prefix = prefix
        self.defaults = defaults
        self.lasting = lasting
    }

    private func key(_ scope: Scope) -> String {
        prefix + scope.profileID.uuidString.lowercased() + "." + Data(scope.origin.utf8).base64EncodedString()
    }

    func grants(scope: Scope?) -> [Grant] {
        guard let scope else { return [] }
        let key = key(scope)
        if let tab = scope.privateTabID { return privateGrants[tab]?[key] ?? [] }
        let stored = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Grant].self, from: $0) } ?? []
        return stored + (memory[key] ?? [])
    }

    func save(_ grants: [Grant], scope: Scope) {
        let key = key(scope)
        if let tab = scope.privateTabID { privateGrants[tab, default: [:]][key] = grants.isEmpty ? nil : grants; return }
        let kept = grants.filter(lasting), held = grants.filter { !lasting($0) }
        memory[key] = held.isEmpty ? nil : held
        if kept.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(try? JSONEncoder().encode(kept), forKey: key) }
    }

    /// Settings' list: every origin of this profile outside private tabs, and what it was given.
    func all(profileID: UUID) -> [(scope: Scope, grant: Grant)] {
        let match = prefix + profileID.uuidString.lowercased() + "."
        let keys = Set(defaults.dictionaryRepresentation().keys).union(memory.keys).filter { $0.hasPrefix(match) }
        return keys.sorted().flatMap { key -> [(scope: Scope, grant: Grant)] in
            guard let data = Data(base64Encoded: String(key.dropFirst(match.count))),
                  let origin = String(data: data, encoding: .utf8),
                  let scope = Scope(url: URL(string: origin), profileID: profileID) else { return [] }
            return grants(scope: scope).map { (scope, $0) }
        }
    }

    /// Every profile when nil. Private tabs keep theirs until they close.
    func forgetAll(profileID: UUID?) {
        let match = prefix + (profileID.map { $0.uuidString.lowercased() + "." } ?? "")
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(match) { defaults.removeObject(forKey: key) }
        memory = memory.filter { !$0.key.hasPrefix(match) }
    }

    func forgetPrivate(tabID: UUID) { privateGrants.removeValue(forKey: tabID) }

    /// Ends the in-memory grants `ended` names (private tabs' included). True if any went.
    func drop(where ended: (Grant) -> Bool) -> Bool {
        func keep(_ grants: [Grant]) -> [Grant]? {
            let kept = grants.filter { lasting($0) || !ended($0) }
            return kept.isEmpty ? nil : kept
        }
        let before = (memory, privateGrants)
        memory = memory.compactMapValues(keep)
        privateGrants = privateGrants.compactMapValues { tab in
            let kept = tab.compactMapValues(keep)
            return kept.isEmpty ? nil : kept
        }
        return before.0 != memory || before.1 != privateGrants
    }
}

/// The list a device chooser shows: one row per device, a pick, Cancel and Connect. It
/// follows its rows as they change, because the usual order is to click Connect and then
/// go looking for the cable (or switch the device on).
struct DeviceChooserList<ID: Hashable>: View {
    struct Row { let id: ID; let label: String }
    let symbol: String
    let title: String
    let rows: [Row]
    var empty = "No compatible devices found."
    let accessibility: String
    let respond: (ID?) -> Void
    @State private var selection: ID?

    var body: some View {
        let picked = selection.flatMap { id in rows.contains { $0.id == id } ? id : nil }
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: .circle)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // One height whatever is found, so the bubble does not resize under the pointer.
            ZStack {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(rows, id: \.id) { row in
                        Button { selection = row.id } label: {
                            Text(row.label).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(.primary.opacity(picked == row.id ? 0.21 : 0.04), in: .rect(cornerRadius: 8))
                                .contentShape(.rect(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked == row.id ? .isSelected : [])
                    }
                }
            }
                if rows.isEmpty {
                    Text(empty).font(.system(size: 13)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 12)
                }
            }
            .frame(height: 120)
            HStack(spacing: 8) {
                Button { respond(nil) } label: { Text("Cancel") }
                    .buttonStyle(PermissionButtonStyle())
                    .keyboardShortcut(.cancelAction)
                // No default key: a keystroke meant for the page must not be able to grant.
                Button { respond(picked) } label: { Text("Connect") }
                    .buttonStyle(PermissionButtonStyle(emphasized: true))
                    .disabled(picked == nil)
                    .opacity(picked == nil ? 0.5 : 1)
            }
            .font(.system(size: 14, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.8))
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibility)
        // Only the first one: Bluetooth can go on finding devices for as long as it looks.
        .onChange(of: rows.isEmpty) { axAnnounce(rows.first.map { "Found \($0.label)." } ?? empty) }
    }
}
