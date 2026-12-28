import AppKit
import WebKit
import vane

/// What an extension sets up once, in `runtime.onInstalled`, and Chrome keeps: its
/// context-menu items, its alarms and whether its button opens the side panel. WebKit drops
/// all of them with the loaded extension, so at the next launch, or once turned off and on,
/// the items were gone and the alarms never fired again. Vane notes each as it is made, and
/// the first worker after a load makes them again.
///
/// WebKit counts down to an alarm on a clock that stops while the Mac sleeps, so after a night with
/// the lid closed each came a night late. Chrome's go by the time of day: one missed while the Mac
/// slept comes as it wakes, and the others at their time. So they are made again then too.
///
/// WebKit also tells an extension it was just installed whenever it is loaded after launch:
/// turned back on, or restarted for another user agent. Chrome says so once.
@MainActor enum ExtensionStartup {
    struct Menu: Codable, Equatable {
        let id: String
        /// The item as the extension described it, as JSON.
        var item: String
    }

    struct Alarm: Codable, Equatable {
        /// Milliseconds since 1970, as Chrome counts: the first time, and when it last fired.
        var time: Double
        /// Whether the extension named the time itself (`when`).
        var exact: Bool
        /// In minutes.
        var period: Double?
        var fired: Double?

        /// When it is next due, nil once a single one has fired.
        var due: Double? {
            guard let fired else { return time }
            guard let period, period > 0 else { return nil }
            let step = period * 60_000
            return time + ((fired - time) / step + 1).rounded(.down) * step
        }
    }

    struct State: Codable, Equatable {
        var version = ""
        var installed = false
        var panelOnAction = false
        var menus: [Menu] = []
        var alarms: [String: Alarm] = [:]
    }

    nonisolated static let key = "extensionStartup"
    /// Chrome allows an extension 500 alarms; menus have no limit there.
    static let most = 500
    static let largest = 16_384

    /// Grows by the time the Mac sleeps, and only by that.
    static var asleep: TimeInterval { Date.now.timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime }
    /// So much sleep, in seconds, puts the alarms too far behind.
    static let behind: TimeInterval = 60
    private static var wake: (any NSObjectProtocol)?

    static func watchSleep() {
        guard wake == nil else { return }
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { woke() }
        }
    }

    /// Starts each worker whose alarms are behind; one still running notices by itself (`script`).
    private static func woke() {
        for host in ProfileManager.shared.profiles.compactMap({ ExtensionHost.running(for: $0.id) }) {
            for context in host.installed {
                guard let last = host.extras.restored[ObjectIdentifier(context)], asleep - last > behind,
                      state(owner: context.uniqueIdentifier, profileID: host.profileID).alarms.values.contains(where: { $0.due != nil })
                else { continue }
                context.loadBackgroundContent { _ in }
            }
        }
    }

    private static var cache: [UUID: [String: State]] = [:]
    private static func states(_ profileID: UUID) -> [String: State] {
        if let hit = cache[profileID] { return hit }
        let saved = ExtensionChromeSettings.defaults.data(forKey: ProfileManager.defaultsKey(key, profileID))
            .flatMap { try? JSONDecoder().decode([String: State].self, from: $0) } ?? [:]
        cache[profileID] = saved
        return saved
    }

    static func state(owner: String, profileID: UUID) -> State { states(profileID)[owner] ?? State() }

    static func update(owner: String, profileID: UUID, _ change: (inout State) -> Void) {
        var all = states(profileID), state = all[owner] ?? State()
        change(&state)
        guard state != all[owner] ?? State() else { return }
        all[owner] = state
        save(all, profileID)
    }

    /// An uninstalled extension's go for good.
    static func removed(owner: String, profileID: UUID) {
        var all = states(profileID)
        if all.removeValue(forKey: owner) != nil { save(all, profileID) }
    }

    private static func save(_ all: [String: State], _ profileID: UUID) {
        cache[profileID] = all
        let name = ProfileManager.defaultsKey(key, profileID)
        if all.isEmpty { ExtensionChromeSettings.defaults.removeObject(forKey: name) }
        else { ExtensionChromeSettings.defaults.set(try? JSONEncoder().encode(all), forKey: name) }
    }

    nonisolated static func handles(_ operation: String) -> Bool { operation.hasPrefix("startup.") || operation.hasPrefix("alarms.") }

    static func answer(_ operation: String, _ arguments: [String: Any], extras: ExtensionExtrasState,
                       for context: WKWebExtensionContext, profileID: UUID) throws -> Any {
        let owner = context.uniqueIdentifier, now = Date.now.chromeTime, version = context.webExtension.version ?? ""
        /// The version that ran here last, if it was another one: the update came through iCloud, or
        /// while the extension was off.
        func earlier() -> String? {
            let last = state(owner: owner, profileID: profileID).version
            return last.isEmpty || last == version ? nil : last
        }
        func change(_ body: (inout State) -> Void) { update(owner: owner, profileID: profileID, body) }
        switch operation {
        case "startup.awake":
            return NSNull()          // the call itself is what keeps the worker (`ExtensionHost.keepsAwake`)
        case "startup.reloading":
            extras.restored[ObjectIdentifier(context)] = nil
            return NSNull()
        case "startup.installed":
            let known = state(owner: owner, profileID: profileID).installed
            let previous = extras.replacedVersions.removeValue(forKey: ObjectIdentifier(context)) ?? earlier()
            let restored = extras.restored[ObjectIdentifier(context)] != nil
            change { state in
                state.installed = true
                // What "startup.restore" does, which only a worker with menus or alarms asks for.
                if !restored, state.version != version { state.menus = []; state.alarms = [:] }
                state.version = version
            }
            guard known, arguments["reason"] as? String == "install" else { return arguments }
            return previous.map { ["reason": "update", "previousVersion": $0] as [String: Any] } ?? NSNull()
        case "startup.restore":
            let slept = asleep, last = extras.restored[ObjectIdentifier(context)]
            if let last, slept - last <= behind { return NSNull() }
            extras.restored[ObjectIdentifier(context)] = slept
            if last == nil, extras.replacedVersions[ObjectIdentifier(context)] == nil { extras.replacedVersions[ObjectIdentifier(context)] = earlier() }
            // An update from a folder can keep its version.
            let updated = last == nil && extras.replacedVersions[ObjectIdentifier(context)] != nil
            change { state in
                // Chrome drops both when the extension is updated, and it makes them again.
                if updated || state.version != version { state.version = version; state.menus = []; state.alarms = [:] }
            }
            let state = state(owner: owner, profileID: profileID)
            // The menus are still there after a sleep.
            let menus = last == nil ? state.menus : []
            return ["again": last != nil, "menus": menus.compactMap { try? JSONSerialization.jsonObject(with: Data($0.item.utf8)) },
                    "alarms": state.alarms.sorted { $0.key < $1.key }.compactMap { name, alarm -> [String: Any]? in
                        // One due while Vane was closed, or the Mac asleep, fires now.
                        alarm.due.map { ["name": name, "when": max($0, now), "period": alarm.period ?? NSNull()] }
                    }]
        case "startup.menus":
            change { state in for change in arguments["ops"] as? [[String: Any]] ?? [] { apply(change, to: &state.menus) } }
            return NSNull()
        case "alarms.when":
            let name = arguments["name"] as? String ?? ""
            change { state in
                state.alarms = state.alarms.filter { $0.value.due != nil }
                state.alarms[name] = nil
                guard let time = (arguments["time"] as? NSNumber)?.doubleValue, state.alarms.count < most else { return }
                state.alarms[name] = Alarm(time: time, exact: arguments["exact"] as? Bool == true,
                                           period: (arguments["period"] as? NSNumber)?.doubleValue)
            }
            return NSNull()
        case "alarms.cleared":
            change { state in
                if let name = arguments["name"] as? String { state.alarms[name] = nil } else { state.alarms = [:] }
            }
            return NSNull()
        case "alarms.times", "alarms.fired":
            // An alarm a minute past its time has fired, or moved on to its next period.
            let times = state(owner: owner, profileID: profileID).alarms.filter { $0.value.exact && $0.value.time > now - 60_000 }.mapValues(\.time)
            if operation == "alarms.fired", let name = arguments["name"] as? String { change { $0.alarms[name]?.fired = now } }
            return times
        default:
            throw ExtensionHost.Failure("Vane does not answer \(operation).")
        }
    }

    /// One `contextMenus` call, as the worker reports it once WebKit has taken it.
    static func apply(_ change: [String: Any], to menus: inout [Menu]) {
        func json(_ item: [String: Any]) -> String? {
            (try? JSONSerialization.data(withJSONObject: item, options: .sortedKeys)).flatMap { $0.count <= largest ? String(decoding: $0, as: UTF8.self) : nil }
        }
        func fields(_ menu: Menu) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(menu.item.utf8))) as? [String: Any] ?? [:]
        }
        if let item = change["create"] as? [String: Any], let id = item["id"].map({ "\($0)" }) {
            guard menus.count < most, !menus.contains(where: { $0.id == id }), let text = json(item) else { return }
            menus.append(Menu(id: id, item: text))
        } else if let id = change["update"].map({ "\($0)" }), let index = menus.firstIndex(where: { $0.id == id }) {
            let new = (change["item"] as? [String: Any] ?? [:]).filter { $0.key != "id" }
            let item = fields(menus[index]).merging(new) { $1 }
            guard let text = json(item) else { return }
            menus[index].item = text
            // Checking a radio item unchecks the ones it stands with.
            guard new["checked"] as? Bool == true, item["type"] as? String == "radio" else { return }
            func parent(_ item: [String: Any]) -> String? { item["parentId"].map { "\($0)" } }
            let all = menus.map { fields($0) }, home = parent(item)
            let level = all.indices.filter { parent(all[$0]) == home }
            let after = level.drop(while: { $0 <= index }).prefix(while: { all[$0]["type"] as? String == "radio" })
            let before = level.prefix(while: { $0 < index }).reversed().prefix(while: { all[$0]["type"] as? String == "radio" })
            for other in Array(after) + Array(before) {
                if let text = json(all[other].merging(["checked": false]) { $1 }) { menus[other].item = text }
            }
        } else if let id = change["remove"].map({ "\($0)" }) {
            // An item takes the ones under it along.
            var gone: Set<String> = [id]
            while let next = menus.first(where: { !gone.contains($0.id) && fields($0)["parentId"].map { gone.contains("\($0)") } == true }) { gone.insert(next.id) }
            menus.removeAll { gone.contains($0.id) }
        } else if change["clear"] != nil {
            menus = []
        }
    }

    /// Ahead of `ExtensionChromiumGaps.script`'s loop over `chrome` and `browser`: what both share.
    nonisolated static let shared = #"""
        // The first worker after a load puts back what the extension set up once (`ExtensionStartup`).
        // `early`: what its own code has already done by the time that arrives.
        const inWorker = typeof ServiceWorkerGlobalScope === 'function' && globalThis instanceof ServiceWorkerGlobalScope;
        const early = {menus: false, menu: new Set()}, wrapped = new WeakSet();
        let restoring = null, installed = null, held = 0, beat = null;
        """#

    /// Inside that loop, with its `api`, `ask`, `answer`, `runtime` and `owners`.
    nonisolated static let script = #"""
        // An event whose listeners get what `make` turns them into.
        const relisten = (event, make) => {
          const keys = ['addListener', 'removeListener', 'hasListener'];
          if (!event || wrapped.has(event) || !Object.isExtensible(event) || !keys.every(key => typeof event[key] === 'function')) return;
          wrapped.add(event);
          owners.push(event);
          const listeners = new WeakMap();
          for (const key of keys) {
            const call = event[key].bind(event);
            Object.defineProperty(event, key, {configurable: true, value: (listener, ...args) => {
              if (typeof listener !== 'function') return call(listener, ...args);
              if (key === 'addListener' && !listeners.has(listener)) listeners.set(listener, make(listener));
              return call(listeners.get(listener) ?? listener, ...args);
            }});
          }
        };
        // WebKit stops a worker 30 seconds after its last event, in the middle of an answer or
        // a download too. Chrome gives one event five minutes.
        const keepAwake = work => {
          if (!inWorker) return work;
          if (!held++) beat = setInterval(() => ask('startup.awake').catch(() => {}), 20000);
          let limit;
          const done = () => { clearTimeout(limit); if (!--held) clearInterval(beat); };
          Promise.race([work, new Promise(resolve => { limit = setTimeout(resolve, 300000); })]).then(done, done);
          return work;
        };
        if (inWorker) relisten(runtime.onMessage, listener => (message, sender, reply) => {
          let answered;
          const waiting = new Promise(resolve => { answered = resolve; });
          const result = listener(message, sender, (...args) => { answered(); return reply(...args); });
          if (result === true) keepAwake(waiting);
          else if (typeof result?.then === 'function') keepAwake(result);
          return result;
        });
        if (inWorker && globalThis.fetch && !globalThis.fetch.awake) {
          const fetch = globalThis.fetch.bind(globalThis);
          globalThis.fetch = Object.assign((...args) => keepAwake(fetch(...args)), {vane: true, awake: true});
        }
        relisten(runtime.onInstalled, listener => details => {
          installed ??= ask('startup.installed', {reason: details?.reason, previousVersion: details?.previousVersion}).catch(() => details);
          installed.then(told => { if (told) listener(told); }).catch(error => console.error(error));
        });
        if (typeof runtime.reload === 'function') {
          const reload = runtime.reload.bind(runtime);
          Object.defineProperty(runtime, 'reload', {configurable: true, value: () => { ask('startup.reloading').catch(() => {}).then(() => reload()); }});
        }
        const menus = [...new Set([api.contextMenus, api.menus])].filter(menu => typeof menu?.create === 'function' && !wrapped.has(menu));
        const makeMenu = menus[0]?.create.bind(menus[0]);
        const makeAlarm = api.alarms?.create?.bind(api.alarms), listAlarms = api.alarms?.getAll?.bind(api.alarms);
        if (inWorker && !restoring && (makeMenu || makeAlarm)) {
          const restore = () => ask('startup.restore').then(async kept => {
            if (makeMenu && !early.menus) for (const item of kept?.menus ?? [])
              if (!early.menu.has(String(item.id))) makeMenu(item, () => void runtime.lastError);
            if (!makeAlarm || !kept?.alarms?.length) return;
            const times = new Map((await listAlarms()).map(alarm => [alarm.name, alarm.scheduledTime]));
            for (const {name, when, period} of kept.alarms) {
              // One that has only just begun a new round ran a moment ago: WebKit's own, late, may be what started this worker.
              const next = times.get(name) - Date.now() - period * 60000;
              // So may a single one that WebKit no longer has, after a sleep.
              const ran = period ? when <= Date.now() && next > -5000 && next < 1000 : kept.again && !times.has(name);
              if (!ran && !(times.get(name) <= when + 1000)) makeAlarm(name, {when, ...(period ? {periodInMinutes: period} : {})});
            }
          }).catch(error => console.error(error)).finally(() => { restoring = false; });
          restoring = restore();
          // `performance.now` stops while the Mac sleeps, and `Date.now` does not.
          const asleep = () => Date.now() - performance.now();
          let last = asleep();
          if (makeAlarm) setInterval(() => {
            const now = asleep();
            if (now - last > 5000) restoring = restore();
            last = now;
          }, 10000);
        }
        // Until then an alarm call waits: `alarms.get` must find what is about to come back.
        const settled = run => restoring ? restoring.then(run) : run();
        for (const menu of menus) {
          wrapped.add(menu);
          owners.push(menu);
          const native = Object.fromEntries(['create', 'update', 'remove', 'removeAll'].map(key => [key, menu[key]?.bind(menu)]));
          const ops = [];
          let sending = false;
          const note = async op => {
            ops.push(op);
            if (sending) return;
            sending = true;
            while (ops.length) await ask('startup.menus', {ops: ops.splice(0)}).catch(() => {});
            sending = false;
          };
          const set = (key, value) => Object.defineProperty(menu, key, {configurable: true, value});
          set('create', (item, callback) => {
            const id = native.create(item, () => {
              const error = runtime.lastError;
              if (error && typeof callback !== 'function') console.error(error.message);
              if (!error && item?.id !== undefined) note({create: item});
              callback?.();
            });
            // WebKit hands an id that looks like a number back as one.
            return typeof item?.id === 'string' ? item.id : id;
          });
          set('update', (id, item, callback) => answer(native.update(id, item).then(() => { note({update: id, item}); }), callback));
          set('remove', (id, callback) => {
            early.menu.add(String(id));
            return answer(native.remove(id).then(() => { note({remove: id}); }), callback);
          });
          set('removeAll', callback => {
            early.menus = true;
            return answer(native.removeAll().then(() => { note({clear: true}); }), callback);
          });
          // A worker's items all have ids of its own, which Chrome keeps as text.
          if (inWorker) relisten(menu.onClicked, listener => (info, tab) => {
            const text = {};
            for (const key of ['menuItemId', 'parentMenuItemId']) if (typeof info?.[key] === 'number') text[key] = String(info[key]);
            // The click changed its checkmark, which Chrome keeps as well.
            if (typeof info?.checked === 'boolean') note({update: info.menuItemId, item: {checked: info.checked}});
            return listener({...info, ...text}, tab);
          });
        }
        """#
}

extension ExtensionHost {
    /// Whether this call from an extension's worker is one it waits on: an event poll, a
    /// socket, or work it has not finished. WebKit stops a worker 30 s after the last event
    /// of WebKit's own, whatever it is waiting for from Vane, so each of these starts that
    /// clock again (`loadBackgroundContent`), as the polls come back every 25 s.
    // ponytail: a poll from one of the extension's pages wakes its worker too.
    nonisolated static func keepsAwake(_ operation: String) -> Bool {
        operation.hasPrefix("ws.") || operation == "events" || [".events", ".next", ".awake"].contains(where: operation.hasSuffix)
            || operation.lowercased().hasSuffix("watch")
    }

    static func keepAwake(_ context: WKWebExtensionContext, during operation: String) {
        if keepsAwake(operation) { context.loadBackgroundContent { _ in } }
    }
}
