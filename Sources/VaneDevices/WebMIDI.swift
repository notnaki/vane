import Combine
import CryptoKit
import Foundation
import WebKit
import vane

/// The Web MIDI API (`navigator.requestMIDIAccess`) for system WebKit, which has none.
///
/// A page script defines the spec's objects as Chrome has them and forwards to here;
/// MIDIDevice.swift does the I/O. There is no chooser: as in Chrome the site asks for every
/// MIDI port at once, a permission like the microphone (`SitePermissions`), and system
/// exclusive messages, which can reprogram an instrument, are a second and stronger one. The
/// page script is the page's own and is trusted with nothing: both answers are looked up again
/// here for everything that goes either way, and what a page sends has to be whole messages.
@MainActor enum WebMIDI {
    typealias Scope = SitePermissions.Scope
    static let messageName = "vaneMIDI"

    /// Definitions only: no listener, timer or message until the page uses the API.
    static let script = """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(messageName);
      if (!isSecureContext || !handler || 'requestMIDIAccess' in Navigator.prototype) return;
      \(DeviceAccess.pagePrelude(unavailable: "'InvalidStateError', 'Platform dependent initialization failed.'"))
      const define = Object.defineProperty, tag = value => Object.prototype.toString.call(value);
      // The page's clock goes along with every call: it is how the other side reads its timestamps.
      const ask = (op, args) => call(op, { ...args, now: performance.now() });
      const tell = (op, args) => { ask(op, args).catch(() => {}); };

      // `generation` ends a listen loop left over from before the back/forward cache.
      let building = false, listening = false, generation = 0, turn = Promise.resolve(), outbox = [];
      // ponytail: an access is kept for as long as the page is, with the ports it opened. A page
      // makes one or two; hold them weakly if one ever makes thousands.
      const accesses = new Set(), slots = new WeakMap();
      const illegal = () => { if (!building) throw new TypeError('Illegal constructor'); };
      const build = (type, state) => {
        building = true;
        try {
          const made = new type();
          slots.set(made, state);
          return made;
        } finally { building = false; }
      };
      const slot = object => {
        const s = slots.get(object);
        if (!s) throw new TypeError('Illegal invocation');
        return s;
      };

      class MIDIMessageEvent extends Event {
        #data = null;
        constructor(type, init) {
          super(...arguments);
          if (!init || init.data === undefined) return;
          if (tag(init.data) !== '[object Uint8Array]') throw new TypeError("Failed to construct 'MIDIMessageEvent': member data is not of type Uint8Array.");
          this.#data = init.data;
        }
        get data() { return this.#data; }
      }
      class MIDIConnectionEvent extends Event {
        #port = null;
        constructor(type, init) {
          super(...arguments);
          if (!init || init.port === undefined) return;
          if (!(init.port instanceof MIDIPort)) throw new TypeError("Failed to construct 'MIDIConnectionEvent': member port is not of type MIDIPort.");
          this.#port = init.port;
        }
        get port() { return this.#port; }
      }

      const changed = (port, target) => target.dispatchEvent(new MIDIConnectionEvent('statechange', { port }));
      const change = (port, s, state, connection) => {
        if (s.state === state && s.connection === connection) return;
        s.state = state;
        s.connection = connection;
        if (s.info.type === 'input') hear();
        changed(port, port);
        changed(port, s.access);
      };
      // Which inputs to listen to: the ones any access has open.
      const hear = () => {
        const open = [...accesses].flatMap(access => slots.get(access).ports).map(port => slots.get(port))
          .filter(s => s.info.type === 'input' && s.connection === 'open');
        tell('listen', { ids: open.map(s => s.info.id) });
      };
      // A turn later, so that what the page does next in this one comes first, as in Chrome.
      const opened = (port, s) => s.opening = s.opening || Promise.resolve().then(() => {
        s.opening = null;
        change(port, s, s.state, s.state === 'connected' ? 'open' : 'pending');
      });

      class MIDIPort extends EventTarget {
        constructor() { illegal(); super(); }
        get id() { return slot(this).info.id; }
        get manufacturer() { return slot(this).info.manufacturer; }
        get name() { return slot(this).info.name; }
        get type() { return slot(this).info.type; }
        get version() { return slot(this).info.version; }
        get state() { return slot(this).state; }
        get connection() { return slot(this).connection; }
        async open() {
          const s = slot(this);
          if (s.connection !== 'open') await opened(this, s);
          return this;
        }
        async close() {
          const s = slot(this);
          if (s.connection !== 'closed') {
            await undefined;
            change(this, s, s.state, 'closed');
          }
          return this;
        }
      }
      class MIDIInput extends MIDIPort {
        addEventListener(type, ...rest) {
          super.addEventListener(type, ...rest);
          const s = slot(this);
          if (type === 'midimessage' && s.connection !== 'open') opened(this, s);
        }
      }

      const refused = message => "Failed to execute 'send' on 'MIDIOutput': " + message;
      const octets = data => {
        if (tag(data) === '[object Uint8Array]') return new Uint8Array(data);
        if (!data || typeof data !== 'object' || typeof data[Symbol.iterator] !== 'function') {
          throw new TypeError(refused('The provided value cannot be converted to a sequence.'));
        }
        return Uint8Array.from(Array.from(data, value => value >>> 0), (value, i) => {
          if (value > 0xff) throw new TypeError(refused('The value at index ' + i + ' (' + value + ') is greater than 0xFF.'));
          return value;
        });
      };
      // Chrome's checks and words: whole messages with their status bytes. A real-time byte may be anywhere.
      const validate = (data, sysex) => {
        const reserved = [0xf4, 0xf5, 0xf9, 0xfd], realTime = byte => byte >= 0xf8 && !reserved.includes(byte);
        let i = 0;
        const bad = message => new TypeError(refused(message));
        const here = message => message + ' at index ' + i + ' (' + data[i] + ').';
        while (i < data.length) {
          const status = data[i], long = status === 0xf0;
          if (realTime(status)) { i++; continue; }
          if (status < 0x80) throw bad(here('Running status is not allowed'));
          if (status === 0xf7) throw bad(here('Unexpected end of system exclusive message'));
          if (reserved.includes(status)) throw bad(here('Reserved status is not allowed'));
          if (long && !sysex) throw new DOMException(refused(here('System exclusive message is not allowed')), 'NotAllowedError');
          let left = long ? Infinity : status < 0xf0 ? [2, 2, 2, 2, 1, 1, 2][(status >> 4) - 8] : { 0xf1: 1, 0xf2: 2, 0xf3: 1, 0xf6: 0 }[status];
          for (i++; left && i < data.length; i++) {
            if (realTime(data[i])) continue;
            if (long && data[i] === 0xf7) { left = 0; continue; }
            if (data[i] >= 0x80) throw bad(here(long ? 'System exclusive message contains a status byte' : 'Unexpected status byte'));
            left--;
          }
          if (left) throw bad(long ? 'System exclusive message is not ended by end of system exclusive message.' : 'Message is incomplete.');
        }
      };
      class MIDIOutput extends MIDIPort {
        send(data, timestamp = 0) {
          const s = slot(this);
          if (!arguments.length) throw new TypeError(refused('1 argument required, but only 0 present.'));
          const message = octets(data), at = Number(timestamp);
          if (!Number.isFinite(at)) throw new TypeError(refused('The provided double value is non-finite.'));
          if (s.connection !== 'open') opened(this, s);
          validate(message, slots.get(s.access).sysex);
          if (!message.length || s.state !== 'connected') return;
          // A chord is several calls in one turn, and goes over as one.
          if (outbox.push({ id: s.info.id, data: toBase64.call(message), at }) > 1) return;
          queueMicrotask(() => {
            const messages = outbox;
            outbox = [];
            tell('send', { messages });
          });
        }
      }

      // The spec's read-only maps: a snapshot of the ports connected now.
      class MIDIInputMap { constructor() { illegal(); } }
      class MIDIOutputMap { constructor() { illegal(); } }
      for (const { prototype } of [MIDIInputMap, MIDIOutputMap]) {
        const method = (name, value) => define(prototype, name, { value, writable: true, enumerable: typeof name === 'string', configurable: true });
        method('entries', function entries() { return slot(this).entries(); });
        method('keys', function keys() { return slot(this).keys(); });
        method('values', function values() { return slot(this).values(); });
        method('get', function get(id) { return slot(this).get(String(id)); });
        method('has', function has(id) { return slot(this).has(String(id)); });
        method('forEach', function forEach(callback, that) { slot(this).forEach((port, id) => callback.call(that, port, id, this)); });
        method(Symbol.iterator, prototype.entries);
        define(prototype, 'size', { get() { return slot(this).size; }, enumerable: true, configurable: true });
      }
      const map = (access, type, wanted) => build(type, new Map(slot(access).ports.map(port => [port, slots.get(port)])
        .filter(([, s]) => s.info.type === wanted && s.state === 'connected').map(([port, s]) => [s.info.id, port])));
      class MIDIAccess extends EventTarget {
        constructor() { illegal(); super(); }
        get inputs() { return map(this, MIDIInputMap, 'input'); }
        get outputs() { return map(this, MIDIOutputMap, 'output'); }
        get sysexEnabled() { return slot(this).sysex; }
      }

      const add = (access, info) => {
        const port = build(info.type === 'input' ? MIDIInput : MIDIOutput, { access, info, state: 'connected', connection: 'closed' });
        slots.get(access).ports.push(port);
        return port;
      };
      // A device came or went. One that is back is the same port, and opens again if it was open.
      const update = (access, list) => {
        const { ports } = slots.get(access);
        for (const port of ports) {
          const s = slots.get(port), info = list.find(info => info.id === s.info.id);
          if (!info) {
            change(port, s, 'disconnected', s.connection === 'closed' ? 'closed' : 'pending');
          } else if (s.state === 'disconnected') {
            s.info = info;
            if (s.connection === 'closed') change(port, s, 'connected', 'closed');
            else { s.state = 'connected'; opened(port, s); }
          }
        }
        for (const info of list) {
          if (!ports.some(port => slots.get(port).info.id === info.id)) changed(add(access, info), access);
        }
      };
      const deliver = ({ id, data, at }) => {
        const message = fromBase64.call(Uint8Array, data);
        for (const access of accesses) {
          const { sysex, ports } = slots.get(access), port = ports.find(port => slots.get(port).info.id === id);
          if (!port || slots.get(port).connection !== 'open' || (message[0] === 0xf0 && !sysex)) continue;
          const event = new MIDIMessageEvent('midimessage', { data: message.slice(), bubbles: true });
          define(event, 'timeStamp', { value: at, enumerable: true, configurable: true });
          port.dispatchEvent(event);
        }
      };
      // One held request, answered when something arrives or a device comes or goes.
      const listen = async () => {
        if (listening) return;
        listening = true;
        const mine = generation;
        try {
          for (;;) {
            const events = await ask('events');
            if (!events || mine !== generation) break;
            events.messages.forEach(deliver);
            if (events.ports) for (const access of accesses) update(access, events.ports);
          }
        } catch (e) {}
        if (mine === generation) listening = false;
      };
      // Back from the back/forward cache: the other side ended when the page left. A site that
      // is still allowed goes on where it was; to any other every port is gone.
      const resume = async e => {
        if (!e.persisted) return;
        generation++;
        listening = false;
        let list = [];
        try { list = await ask('request', { sysex: [...accesses].some(access => slots.get(access).sysex), resume: true }); } catch (e) {}
        for (const access of accesses) update(access, list);
        hear();
        listen();
      };

      handlerAttribute(MIDIAccess, 'statechange');
      handlerAttribute(MIDIPort, 'statechange');
      handlerAttribute(MIDIInput, 'midimessage');
      expose([[MIDIAccess, 'MIDIAccess'], [MIDIPort, 'MIDIPort'], [MIDIInput, 'MIDIInput'], [MIDIOutput, 'MIDIOutput'],
              [MIDIInputMap, 'MIDIInputMap'], [MIDIOutputMap, 'MIDIOutputMap'],
              [MIDIMessageEvent, 'MIDIMessageEvent'], [MIDIConnectionEvent, 'MIDIConnectionEvent']]);
      define(Navigator.prototype, 'requestMIDIAccess', { configurable: true, enumerable: true, writable: true,
        value: async function requestMIDIAccess(options = undefined) {
          if (!(this instanceof Navigator)) throw new TypeError('Illegal invocation');
          // `software` is the spec's too. Chrome lists software ports whatever it says, and so does this.
          const sysex = !!(options && options.sysex);
          // In turn: Vane asks one question at a time and turns a second away.
          const asked = turn.then(() => ask('request', { sysex }));
          turn = asked.catch(() => {});
          const list = await asked;
          const access = build(MIDIAccess, { sysex, ports: [] });
          for (const info of list) add(access, info);
          if (!accesses.size) addEventListener('pageshow', resume);
          accesses.add(access);
          listen();
          return access;
        } });

      // WebKit refuses to say anything about `midi`. A later change reaches the page only when it asks again.
      const permissions = navigator.permissions, query = permissions && permissions.query;
      if (typeof query === 'function') define(permissions, 'query', { configurable: true, writable: true,
        value: async function (descriptor) {
          if (!descriptor || descriptor.name !== 'midi') return query.apply(this, arguments);
          const state = await ask('query', { sysex: !!descriptor.sysex }), status = new EventTarget();
          for (const [name, value] of Object.entries({ name: 'midi', state, onchange: null })) {
            define(status, name, { value, writable: name === 'onchange', enumerable: true });
          }
          if (window.PermissionStatus) Object.setPrototypeOf(status, PermissionStatus.prototype);
          return status;
        } });
    })();
    """

    /// Main frame only: `WKFrameInfo` cannot say whether a child frame was delegated `midi`
    /// by its parent's Permissions Policy, so frames get no API rather than a guessed one.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        web.configuration.userContentController.addScriptMessageHandler(Bridge(tab), contentWorld: .page, name: messageName)
    }

    static func detach(from web: WKWebView) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: messageName, contentWorld: .page)
    }

    /// The reply-handler form, not `async`: WebKit calls it on the main thread in the order the page sent.
    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        private weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            MainActor.assumeIsolated {
                guard let tab, !tab.tornDown, let web = tab.existingWeb, message.webView === web,
                      let body = message.body as? [String: Any], let op = body["op"] as? String,
                      let scope = DeviceAccess.scope(of: message, tab: tab) else {
                    return replyHandler(["error": [MIDIError.denied.name, MIDIError.denied.message]], nil)
                }
                let session = sessions[tab.id].flatMap { $0.scope == scope ? $0 : nil }
                session?.sync(body["now"])
                // At once, not in a task: a page that leaves turns its notes off as it goes, and
                // its session ends right behind that message.
                if op == "listen" || op == "send" {
                    if op == "send" { session?.send(body["messages"]) } else { session?.listen(to: body["ids"]) }
                    return replyHandler(nil, nil)
                }
                let generation = tab.permissionGeneration
                _ = Task { @MainActor in
                    do throws(MIDIError) {
                        replyHandler(["value": try await WebMIDI.handle(op, body, message, tab: tab, web: web, scope: scope,
                                                                        generation: generation) ?? NSNull()], nil)
                    } catch { replyHandler(["error": [error.name, error.message]], nil) }
                }
            }
        }
    }

    // MARK: - One document's ports

    @MainActor private final class Session {
        /// What CoreMIDI is given early, in milliseconds, so that a busy main thread does not
        /// make a note late. The rest waits here, where the page's end can still stop it.
        static let ahead = 250.0
        /// The most bytes that wait: messages for their time (Chrome's limit), and as many arrived
        /// ones for a page that is not collecting them. New ones are dropped past it.
        static let maxWaiting = 10 << 20
        /// What a message takes to hold, besides its bytes.
        static let overhead = 100

        let tabID: UUID
        let scope: Scope
        /// The page asked for system exclusive messages and got them.
        var sysex = false
        /// `MIDIClock` when the page's `performance.now()` was 0. Every call can only show it too
        /// late, by the time the call took, so the earliest answer is the best one.
        private var origin = Double.infinity
        private(set) var transport: (any MIDITransport)?
        private var wanted: Set<Int32> = []
        private var connected: [MIDIPortInfo] = []
        private var names: [Int32: String] = [:]
        private var arrived: [MIDIMessage] = [], arrivedSize = 0
        private var later: [(time: Double, to: MIDIPortInfo, data: [UInt8])] = [], laterSize = 0
        private var timer: Task<Void, Never>?
        private var portsChanged = false
        private var waiter: CheckedContinuation<Bool, Never>?

        init(tabID: UUID, scope: Scope) { self.tabID = tabID; self.scope = scope }

        private func may(_ type: SitePermissions.Kind) -> Bool {
            SitePermissions.effective(scope: scope, type: type, tabID: tabID) == true
        }
        var allowed: Bool { may(.midi) }

        func sync(_ page: Any?) {
            guard let page = page as? Double, page.isFinite else { return }
            origin = min(origin, MIDIClock.now - page)
        }

        /// This site's name for a port. CoreMIDI's own id would tell every site the same thing.
        private func name(_ port: Int32) -> String {
            if let name = names[port] { return name }
            let text = [WebMIDI.secret(scope), scope.profileID.uuidString, scope.origin, String(port)].joined(separator: "\n")
            let name = SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            names[port] = name
            return name
        }

        func list() -> [[String: String]] {
            MIDIDevices.shared.ports.map {
                ["id": name($0.id), "type": $0.isInput ? "input" : "output", "name": $0.name, "manufacturer": $0.manufacturer, "version": $0.version]
            }
        }

        private func open() -> (any MIDITransport)? {
            if transport == nil {
                let received: @MainActor @Sendable ([MIDIMessage]) -> Void = { [weak self] in self?.received($0) }
                #if DEBUG
                if let transportForTesting { transport = transportForTesting(received); return transport }
                #endif
                transport = MIDIDevices.shared.client.map { MIDIConnection(client: $0, received: received) }
            }
            return transport
        }

        // MARK: In

        func listen(to ids: Any?) {
            guard allowed else { return WebMIDI.end(self) }
            let ids = Set(ids as? [String] ?? [])
            wanted = Set(MIDIDevices.shared.ports.filter { ids.contains(name($0.id)) }.map(\.id))
            reconnect()
        }

        /// Matches the connections to the inputs the page has open and the devices there are.
        private func reconnect() {
            let sources = MIDIDevices.shared.ports.filter { $0.isInput && wanted.contains($0.id) }
            for old in connected where !sources.contains(where: { $0.endpoint == old.endpoint }) { transport?.disconnect(old) }
            for new in sources where !connected.contains(where: { $0.endpoint == new.endpoint }) { open()?.connect(new) }
            connected = sources
        }

        func devicesChanged() {
            portsChanged = true
            reconnect()
            wake()
        }

        private func received(_ messages: [MIDIMessage]) {
            guard sessions[tabID] === self else { return }
            guard allowed else { return WebMIDI.end(self) }
            let reprogram = sysex && may(.midiSysex)
            for message in messages where message.data.first != 0xF0 || reprogram {
                let size = message.data.count + Self.overhead
                guard arrivedSize + size <= Self.maxWaiting else { break }
                arrivedSize += size
                arrived.append(message)
            }
            wake()
        }

        private var quiet: Bool { arrived.isEmpty && !portsChanged }

        private func wake() {
            guard let waiter, !quiet else { return }
            self.waiter = nil
            waiter.resume(returning: true)
        }

        /// Everything waiting for the page, once there is something. Nil when the document is over.
        func events() async -> [String: Any]? {
            waiter?.resume(returning: false)
            waiter = nil
            if quiet { guard await withCheckedContinuation({ waiter = $0 }) else { return nil } }
            var out: [String: Any] = ["messages": arrived.map { message in
                // A whole millisecond, as WebKit's own clock gives a page.
                ["id": name(message.port), "data": Data(message.data).base64EncodedString(),
                 "at": max(0, (message.time - origin).rounded(.down))] as [String: Any]
            }]
            if portsChanged { out["ports"] = list() }
            arrived = []; arrivedSize = 0; portsChanged = false
            return out
        }

        // MARK: Out

        func send(_ messages: Any?) {
            guard let messages = messages as? [[String: Any]] else { return }
            guard allowed else { return WebMIDI.end(self) }
            let reprogram = sysex && may(.midiSysex)
            var directSize = 0, added = false
            for entry in messages {
                guard let id = entry["id"] as? String, let at = entry["at"] as? Double,
                      let port = MIDIDevices.shared.ports.first(where: { !$0.isInput && name($0.id) == id }),
                      let text = entry["data"] as? String, text.utf8.count <= Self.maxWaiting, let data = Data(base64Encoded: text),
                      let split = MIDIStream.split([UInt8](data)), reprogram || !split.contains(where: { $0[0] == 0xF0 }) else { continue }
                // No time, or one that has passed, is now.
                let now = MIDIClock.now, time = (at + origin).isFinite ? max(now, at + origin) : now
                for message in split {
                    let size = message.count + Self.overhead
                    guard laterSize + directSize + size <= Self.maxWaiting else { break }
                    if time <= now + Self.ahead { directSize += size; open()?.send(message, to: port, at: time); continue }
                    laterSize += size
                    later.append((time, port, message))
                    added = true
                }
            }
            // Once, and stable: messages for the same time stay in the order they were sent.
            if added { later.sort { $0.time < $1.time } }
            schedule()
        }

        private func schedule() {
            timer?.cancel()
            timer = nil
            guard let next = later.first else { return }
            // An hour at most: a page can name any time, and a sleep cannot be any length.
            let wait = min(3_600_000, max(0, next.time - MIDIClock.now - Self.ahead))
            timer = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(wait))
                if !Task.isCancelled { self?.due() }
            }
        }

        private func due() {
            guard allowed else { return WebMIDI.end(self) }
            let limit = MIDIClock.now + Self.ahead
            let due = later.prefix { $0.time <= limit }
            later.removeFirst(due.count)
            let reprogram = may(.midiSysex)
            for message in due {
                laterSize -= message.data.count + Self.overhead
                guard message.data.first != 0xF0 || reprogram else { continue }
                open()?.send(message.data, to: message.to, at: message.time)
            }
            schedule()
        }

        /// The page is gone or no longer allowed. What it had put off is dropped, except what ends
        /// a note, right after the last thing CoreMIDI was given: an instrument holds a note until
        /// it is told not to.
        func end() {
            timer?.cancel()
            let limit = MIDIClock.now + Self.ahead
            for message in later where WebMIDI.endsNote(message.data) {
                transport?.send(message.data, to: message.to, at: min(message.time, limit))
            }
            later = []
            transport?.close()
            transport = nil
            waiter?.resume(returning: false)
            waiter = nil
        }
    }
    private static var sessions: [UUID: Session] = [:]
    /// Site Controls and Settings can take the answer back at any time.
    private static var changes: AnyCancellable?

    #if DEBUG
    /// Fixtures stand in for CoreMIDI, with `MIDIDevices.listForTesting`.
    static var transportForTesting: (@MainActor (@escaping @MainActor @Sendable ([MIDIMessage]) -> Void) -> any MIDITransport)?
    #endif

    /// A note off, a note on that says the same with no velocity, the pedal let go, or a channel told to stop.
    nonisolated static func endsNote(_ message: [UInt8]) -> Bool {
        guard message.count == 3 else { return false }
        return switch message[0] & 0xF0 {
        case 0x80: true
        case 0x90: message[2] == 0
        case 0xB0: message[1] >= 120 || message[1] == 64 && message[2] < 64
        default: false
        }
    }

    private static let secretKey = "midiPortSecret"
    /// What port names are made from besides the port, so that no site can work out another's. A
    /// private tab has its own, which goes with it.
    private static func secret(_ scope: Scope) -> String {
        if let tab = scope.privateTabID { return tab.uuidString }
        if let saved = UserDefaults.vane.string(forKey: secretKey) { return saved }
        let secret = UUID().uuidString
        UserDefaults.vane.set(secret, forKey: secretKey)
        return secret
    }

    /// A tab that plays or listens to an instrument is busy, however long it has been in the background.
    static func isConnected(tabID: UUID) -> Bool { sessions[tabID]?.transport != nil }

    /// A new document, or none. A navigation that has only started may yet be a download.
    static func endDocument(tabID: UUID, navigationStarted: Bool = false) {
        guard !navigationStarted, let session = sessions[tabID] else { return }
        end(session)
    }

    private static func end(_ session: Session) {
        sessions[session.tabID] = nil
        session.end()
    }

    /// The document's session, made once it has been allowed.
    private static func session(tabID: UUID, scope: Scope) -> Session {
        if let session = sessions[tabID], session.scope == scope { return session }
        endDocument(tabID: tabID)
        let session = Session(tabID: tabID, scope: scope)
        sessions[tabID] = session
        MIDIDevices.shared.onChange = { sessions.values.forEach { $0.devicesChanged() } }
        changes = changes ?? SiteChanges.shared.objectWillChange.sink { _ in
            for session in sessions.values where !session.allowed { end(session) }
        }
        return session
    }

    /// One call from the page. The reply is the call's result; a throw is its rejection.
    private static func handle(_ op: String, _ body: [String: Any], _ message: WKScriptMessage, tab: Tab, web: WKWebView,
                               scope: Scope, generation: UInt) async throws(MIDIError) -> Any? {
        let type: SitePermissions.Kind = body["sysex"] as? Bool == true ? .midiSysex : .midi
        var answer: Bool? { SitePermissions.effective(scope: scope, type: type, tabID: tab.id) }
        switch op {
        case "query":
            return answer.map { $0 ? "granted" : "denied" } ?? "prompt"
        case "events":
            guard let session = sessions[tab.id], session.scope == scope else { return nil }
            return await session.events()
        case "request":
            // An allowed site gets its ports in a background tab too, as in Chrome. Only the question needs the page on screen.
            if answer == nil, body["resume"] == nil {
                _ = await withCheckedContinuation { done in
                    SitePermissions.handle(origin: message.frameInfo.securityOrigin, frame: message.frameInfo, type: type,
                                           tab: tab, web: web) { done.resume(returning: $0) }
                }
            }
            guard answer == true else { throw .denied }
            guard await MIDIDevices.shared.start() else { throw .unavailable }
            // Asking and starting both wait, and the page or its answer can be gone by now.
            guard answer == true, tab.permissionGeneration == generation, tab.existingWeb === web else { throw .denied }
            let session = session(tabID: tab.id, scope: scope)
            session.sysex = session.sysex || type == .midiSysex
            return session.list()
        default: throw .denied
        }
    }
}
