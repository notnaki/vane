import WebKit
import vane

// `chrome.tabGroups`' page script, and dissolving an extension's finished groups. Group
// numbers, events and the folders' own rules stay in `vane` (ExtensionTabGroups.swift).

extension ExtensionTabGroupsAPI {
    // Requests travel as `ExtensionDebuggerAPI`'s do: a `tabs.create` for a reserved URL,
    // answered by a "tab" whose title is JSON. WebKit resolves `openerTabId` and
    // `windowId`, so a tab or window the extension may not see never reaches the host.
    // WebKit's tabs carry no `groupId`, icon, last use or `discarded`, and an empty address and
    // title for an extension with the `tabs` permission alone, which is enough in Chrome. Those
    // `tabs.get` and `query`, `windows` and the tab events hand back get them from one call per
    // window, which answers for each tab by its index. WebKit's `runtime.lastError` cannot be
    // replaced, so a callback that fails here is answered by a bridge call that fails with
    // the same message: WebKit sets it. Only `chrome.tabGroups` itself needs `tabGroups`.
    // ponytail: a group's `windowId` is learned from those per-window calls. A group first
    // heard of in an event costs one call per window to place.
    package nonisolated static let script = #"""
        ;(() => {
          // Chrome's API: Safari app extensions get Safari's (`ExtensionChromiumGaps.safariFlag`).
          if (globalThis[Symbol.for('vane.safari.extension')] === true) return;
          for (const api of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              if (!api?.tabs?.create || !api.runtime?.getManifest || api.tabs.group !== undefined) continue;
              const runtime = api.runtime, tabs = api.tabs, manifest = runtime.getManifest();
              if (manifest.manifest_version !== 3) continue;
              const reads = manifest.permissions?.includes('tabs') === true;
              // WebKit weakly caches nested API wrappers; keep these and their additions.
              const owners = [runtime, tabs, api.windows];
              Object.defineProperty(api, Symbol('Vane tab group owners'), {value: owners});
              const NONE = -1;
              const original = {get: tabs.get.bind(tabs), query: tabs.query.bind(tabs), create: tabs.create.bind(tabs)};
              const call = async (op, target = {}, values = {}) => {
                const properties = {url: runtime.getURL('/__vane_tab_groups__?' + new URLSearchParams({op, ...values})), active: false};
                if (Number.isInteger(target.tabId)) properties.openerTabId = target.tabId;
                if (Number.isInteger(target.windowId)) properties.windowId = target.windowId;
                let tab;
                try { tab = await original.create(properties); }
                catch (error) { throw new Error(String(error?.message ?? error).replace(/^Invalid call to tabs\.create\(\)\. /, '')); }
                return JSON.parse(tab.title).result;
              };
              const settle = (promise, callback) => {
                if (typeof callback !== 'function') return promise;
                promise.then(callback, error => original.create({active: false, url: runtime.getURL('/__vane_tab_groups__?'
                  + new URLSearchParams({op: 'fail', message: String(error?.message ?? error)}))}, () => callback()));
              };
              // WebKit's own call with a callback sets `runtime.lastError` itself.
              const wrap = (method, args, callback, after) => {
                if (typeof callback !== 'function') return method(...args).then(after);
                method(...args, result => runtime.lastError ? callback() : after(result).then(callback, error => console.error(error)));
              };
              const windowIds = new Map();
              const inWindow = async windowId => {
                const reply = await call('window', {windowId});
                windowIds.set(reply.window, windowId);
                return reply;
              };
              const shape = group => ({id: group.id, collapsed: group.collapsed, color: group.color, title: group.title,
                                       windowId: windowIds.get(group.window) ?? -1, shared: false});
              const snapshot = async () => {
                const ids = [...new Set((await original.query({})).map(tab => tab.windowId).filter(Number.isInteger))];
                const groups = new Map();
                // A window that is not Vane's, such as the extension's own popup, is skipped.
                const replies = await Promise.all(ids.map(id => inWindow(id).catch(() => ({groups: []}))));
                for (const reply of replies)
                  for (const group of reply.groups) if (!groups.has(group.id)) groups.set(group.id, shape(group));
                return [...groups.values()];
              };
              const place = async group => {
                if (!windowIds.has(group.window)) await snapshot();
                return shape(group);
              };
              const annotate = async (list, tries = 3) => {
                const windows = new Map(), at = tab => tab.windowId + '/' + tab.index;
                // The extension's own popup is a window, but not one of Vane's.
                await Promise.all([...new Set(list.map(tab => tab.windowId))].filter(Number.isInteger).map(async id => {
                  try { windows.set(id, await inWindow(id)); } catch {}
                }));
                // The answer is by position, so it holds only if the tabs still stand as they did.
                const now = windows.size ? await original.query({}).catch(() => []) : [];
                const placed = new Map(now.map(tab => [at(tab), tab.id]));
                if (tries > 1 && list.some(tab => windows.has(tab.windowId) && placed.get(at(tab)) !== tab.id && now.some(other => other.id === tab.id))) {
                  for (const tab of list) {
                    const moved = placed.get(at(tab)) !== tab.id && now.find(other => other.id === tab.id);
                    if (moved) Object.assign(tab, {index: moved.index, windowId: moved.windowId});
                  }
                  return annotate(list, tries - 1);
                }
                for (const tab of list) {
                  const known = placed.get(at(tab)) === tab.id ? windows.get(tab.windowId)?.tabs[tab.index] : undefined;
                  const {group = NONE, ...facts} = known ?? {};
                  tab.groupId = group;
                  for (const [key, value] of Object.entries(facts)) if (tab[key] === undefined || tab[key] === '') tab[key] = value;
                }
                return list;
              };
              // As Chrome matches `tabs.query`'s `url` and `title`: WebKit wants site access for it.
              const glob = text => text.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*');
              const matcher = pattern => {
                if (pattern === '<all_urls>') return url => /^(https?|ftp|file|wss?):/.test(url);
                const parts = /^(\*|[a-z][a-z0-9+.-]*):\/\/([^/]*)(\/.*)$/i.exec(pattern);
                if (!parts) throw new Error("Invalid url pattern '" + pattern + "'");
                const [, scheme, host, path] = parts, any = host === '*' || host.startsWith('*.'), base = host.replace(/^\*\.?/, '').toLowerCase();
                const whole = new RegExp('^' + glob(path) + '$');
                return text => {
                  let url;
                  try { url = new URL(text); } catch { return false; }
                  return (scheme === '*' ? /^https?:$/.test(url.protocol) : url.protocol === scheme.toLowerCase() + ':')
                    && (any ? !base || url.hostname === base || url.hostname.endsWith('.' + base) : url.host === base || url.hostname === base)
                    && whole.test(url.pathname + url.search);
                };
              };
              const tokens = async value => {
                const ids = [value].flat();
                if (!ids.length || !ids.every(Number.isInteger)) throw new Error('A tab id must be an integer.');
                return Promise.all(ids.map(tabId => call('token', {tabId})));
              };
              const extra = {
                get(tabId, callback) { return wrap(original.get, [tabId], callback, async tab => (await annotate([tab]))[0]); },
                query(info, callback) {
                  if (typeof info === 'function') [info, callback] = [{}, info];
                  // What WebKit does not filter by, or only where the extension has site access.
                  const {groupId, discarded, autoDiscardable, frozen, ...rest} = info ?? {}, own = {groupId, discarded, autoDiscardable, frozen};
                  let urls, title;
                  if (reads) {
                    const {url, title: pattern, ...others} = rest;
                    try { urls = url === undefined ? undefined : [url].flat().map(matcher); }
                    catch (error) { return settle(Promise.reject(error), callback); }
                    if (typeof pattern === 'string') title = new RegExp('^' + glob(pattern).replace(/\\\?/g, '.') + '$', 's');
                    info = others;
                  } else info = rest;
                  return wrap(original.query, [info], callback, async list => {
                    // A shared Space can return the same tab once per window.
                    const unique = [...new Map(list.map(tab => [tab.id, tab])).values()];
                    return (await annotate(unique)).filter(tab => Object.entries(own).every(([key, value]) => value === undefined || tab[key] === value)
                      && (!urls || urls.some(matches => matches(tab.url ?? ''))) && (!title || title.test(tab.title ?? '')));
                  });
                },
                // WebKit resolves the requested target window as well as each tab.
                group(options, callback) {
                  return settle((async () => {
                    const values = {tabs: (await tokens(options?.tabIds)).join(',')};
                    if (options?.groupId !== undefined) values.groupId = String(options.groupId);
                    const windowId = options?.createProperties?.windowId;
                    if (windowId !== undefined) {
                      if (!Number.isInteger(windowId) || options.groupId !== undefined) throw new Error('Invalid group destination.');
                      values.targetWindow = 'true';
                    }
                    return (await call('group', {windowId}, values)).groupId;
                  })(), callback);
                },
                ungroup(value, callback) {
                  return settle((async () => { await call('ungroup', {}, {tabs: (await tokens(value)).join(',')}); })(), callback);
                }
              };
              for (const name of ['getCurrent', 'update', 'duplicate', 'move']) {
                const native = tabs[name]?.bind(tabs);
                if (native) extra[name] = (...args) => {
                  const callback = typeof args.at(-1) === 'function' ? args.pop() : undefined;
                  return wrap(native, args, callback, async found => { await annotate([found].flat().filter(Boolean)); return found; });
                };
              }
              // macOS 26's WebKit has no `tabs.move`. As in Chrome, one tab comes back by itself.
              extra.move ??= (value, properties, callback) => settle((async () => {
                const {index, windowId} = properties ?? {};
                if (!Number.isInteger(index)) throw new Error('A tab moves to an integer index.');
                const values = {tabs: (await tokens(value)).join(','), index: String(index)};
                if (windowId !== undefined) values.targetWindow = 'true';
                await call('moveTabs', {windowId}, values);
                const moved = await annotate(await Promise.all([value].flat().map(id => original.get(id))));
                return moved.length === 1 ? moved[0] : moved;
              })(), callback);
              // `{populate: true}` lists each window's tabs.
              for (const name of ['get', 'getAll', 'getCurrent', 'getLastFocused']) {
                const native = api.windows?.[name]?.bind(api.windows);
                if (!native || !Object.isExtensible(api.windows)) continue;
                Object.defineProperty(api.windows, name, {configurable: true, writable: true, value: (...args) => {
                  const callback = typeof args.at(-1) === 'function' ? args.pop() : undefined;
                  if (!args.some(arg => arg?.populate === true)) return callback ? native(...args, callback) : native(...args);
                  return wrap(native, args, callback, async found => {
                    await annotate([found].flat().flatMap(window => window?.tabs ?? []));
                    return found;
                  });
                }});
              }
              // The tab events of an extension that may read addresses but was given none.
              if (reads) {
                const last = new Map();
                // Also of an event that has its address: a site without access may be left and come back to.
                const keep = tab => last.set(tab.id, {url: tab.url, title: tab.title, favIconUrl: tab.favIconUrl});
                let queue = Promise.resolve();
                for (const [event, at] of [[tabs.onCreated, 0], [tabs.onUpdated, 2]]) {
                  const keys = ['addListener', 'removeListener', 'hasListener'];
                  if (!event || !Object.isExtensible(event) || !keys.every(key => typeof event[key] === 'function')) continue;
                  const own = new WeakMap();
                  const make = listener => (...args) => {
                    const tab = args[at];
                    if (tab?.url && at === 2) keep(tab);
                    if (!tab || tab.url) return listener(...args);
                    queue = queue.then(() => annotate([tab])).then(() => {
                      if (at === 2) {
                        const before = last.get(tab.id), change = {...args[1]};
                        // The first event since the worker started has nothing to compare with.
                        const loading = [tab.status, change.status].includes('loading');
                        for (const key of before ? ['url', 'title', 'favIconUrl'] : [loading ? 'url' : 'title'])
                          if (tab[key] !== undefined && tab[key] !== before?.[key]) change[key] ??= tab[key];
                        args[1] = change;
                        // After every listener of this event has compared.
                        queueMicrotask(() => keep(tab));
                      }
                      listener(...args);
                    }).catch(error => console.error(error));
                  };
                  owners.push(event);
                  for (const key of keys) {
                    const call = event[key].bind(event);
                    Object.defineProperty(event, key, {configurable: true, value: (listener, ...rest) => {
                      if (typeof listener !== 'function') return call(listener, ...rest);
                      if (key === 'addListener' && !own.has(listener)) own.set(listener, make(listener));
                      return call(own.get(listener) ?? listener, ...rest);
                    }});
                  }
                }
                tabs.onRemoved?.addListener?.(id => last.delete(id));
              }
              for (const [key, value] of Object.entries(extra)) {
                try { Object.defineProperty(tabs, key, {configurable: true, writable: true, value}); }
                catch (error) { console.error(error); }
              }
              if (api.tabGroups !== undefined || !manifest.permissions?.includes('tabGroups')) continue;
              const listeners = {created: new Set(), updated: new Set(), removed: new Set(), moved: new Set()};
              const listening = () => Object.values(listeners).some(set => set.size > 0);
              let polling = false, cursor;
              // ponytail: while it has listeners, a context keeps one call open, and so stays awake.
              const poll = async () => {
                if (polling || !listening()) return;
                polling = true;
                try {
                  cursor ??= (await call('events')).cursor;
                  while (listening()) {
                    const reply = await call('events', {}, {after: String(cursor)});
                    cursor = reply.cursor;
                    for (const item of reply.events) {
                      const group = await place(item.group);
                      for (const listener of [...listeners[item.type]]) {
                        try { listener(group); } catch (error) { console.error(error); }
                      }
                    }
                  }
                } catch (error) { console.error(error); } finally { polling = false; }
              };
              const event = set => Object.freeze({
                addListener(listener) { if (typeof listener === 'function') { set.add(listener); poll(); } },
                removeListener(listener) { set.delete(listener); },
                hasListener: listener => set.has(listener),
                hasListeners: () => set.size > 0
              });
              const Color = Object.freeze({GREY: 'grey', BLUE: 'blue', RED: 'red', YELLOW: 'yellow', GREEN: 'green',
                                           PINK: 'pink', PURPLE: 'purple', CYAN: 'cyan', ORANGE: 'orange'});
              Object.defineProperty(api, 'tabGroups', {configurable: true, value: Object.freeze({
                TAB_GROUP_ID_NONE: NONE,
                Color,
                get(groupId, callback) { return settle(call('get', {}, {groupId: String(groupId)}).then(place), callback); },
                query(info, callback) {
                  if (typeof info === 'function') [info, callback] = [{}, info];
                  return settle((async () => {
                    const {collapsed, color, title, windowId, shared} = info ?? {};
                    const window = windowId === -2 ? (await api.windows.getCurrent()).id : windowId;
                    const pattern = typeof title === 'string'
                      ? new RegExp('^' + title.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$') : null;
                    return (await snapshot()).filter(group => (collapsed === undefined || group.collapsed === collapsed)
                      && (color === undefined || group.color === color) && (!pattern || pattern.test(group.title))
                      && (window === undefined || group.windowId === window) && (shared === undefined || group.shared === shared));
                  })(), callback);
                },
                update(groupId, properties, callback) {
                  const {title, color, collapsed} = properties ?? {}, values = {groupId: String(groupId)};
                  if (typeof title === 'string') values.title = title;
                  if (typeof color === 'string') values.color = color;
                  if (typeof collapsed === 'boolean') values.collapsed = String(collapsed);
                  return settle(call('update', {}, values).then(place), callback);
                },
                move(groupId, properties, callback) {
                  return settle((async () => {
                    const {index, windowId} = properties ?? {};
                    if (!Number.isInteger(index)) throw new Error('A group moves to an integer index.');
                    // Windows on one Space share its folders: the host moves the group there
                    // and refuses a window on another Space.
                    const values = {groupId: String(groupId), index: String(index)};
                    let target = windowId;
                    if (windowId !== undefined) {
                      if (!Number.isInteger(windowId)) throw new Error('Invalid group destination.');
                      if (windowId === -2) target = (await api.windows.getCurrent()).id;
                      values.targetWindow = 'true';
                    }
                    const group = await call('move', {windowId: target}, values);
                    // Its tabs may all report the other window, so learn this one's number here.
                    if (values.targetWindow) windowIds.set(group.window, target);
                    return place(group);
                  })(), callback);
                },
                onCreated: event(listeners.created),
                onUpdated: event(listeners.updated),
                onRemoved: event(listeners.removed),
                onMoved: event(listeners.moved)
              })});
            } catch (error) { console.error(error); }
          }
        })();
        """#

    static func configure(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
            forMainFrameOnly: true, in: .page))
    }
}

extension ExtensionTabGroups {
    /// An extension's group whose tabs it has not driven for its idle time (`idle` unless the
    /// user picked one) is a session it has finished. Claude's own clean-up for that waits on
    /// a flag Anthropic sets per account, so Vane does it too. The folder goes, its tabs stay, out of the shared folder too.
    // ponytail: idle time is the only signal; an extension that says it is done would be better.
    func dissolveIdle(used: [Tab.ID: (owner: String, at: Date)], after idle: TimeInterval, contexts: [WKWebExtensionContext]) {
        let now = Date()
        for store in stores {
            store.syncShapes()
            var shape = store.todayShape
            // Not one the extension says it is working on or waiting on the user in.
            for folder in shape.entries.compactMap(\.folder) where !Self.isHome(folder) && !Self.protected(folder.id, in: shape)
                && folder.extensionStatus != .working && folder.extensionStatus != .attention {
                guard let owner = folder.extensionOwner, Self.dissolves(owner),
                      let last = shape.tabs(in: folder.id).compactMap({ UUID(uuidString: $0).flatMap { used[$0] } })
                          .filter({ $0.owner == owner }).map(\.at).max(),
                      now.timeIntervalSince(last) >= Self.dissolveAfter(owner, fallback: idle), let i = shape.index(of: folder.id) else { continue }
                let parent = shape.entries[i].parent
                let rows = shape.entries.filter { $0.parent == folder.id }.map(\.id)
                shape.remove(folder: folder.id)
                if let parent, let home = shape.folder(parent), Self.isHome(home) {
                    for row in rows.reversed() { shape.move(row, next: parent.uuidString, after: true) }
                }
            }
            shape.removeEmptyFolders()
            guard shape != store.todayShape else { continue }
            Motion.list {
                store.todayShape = shape
                store.applyOrder(.today)
            }
            store.savePins()
        }
        sync(contexts: contexts)
    }
}
