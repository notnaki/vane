import WebKit
import vane

// `chrome.tabGroups`' page script, and dissolving an extension's finished groups. Group
// numbers, events and the folders' own rules stay in `vane` (ExtensionTabGroups.swift).

extension ExtensionTabGroupsAPI {
    // Requests travel as `ExtensionDebuggerAPI`'s do: a `tabs.create` for a reserved URL,
    // answered by a "tab" whose title is JSON. WebKit resolves `openerTabId` and
    // `windowId`, so a tab or window the extension may not see never reaches the host.
    // WebKit's tabs carry no `groupId`; those `tabs.get` and `query` hand back get it from
    // one call per window, which answers each tab's group by its index. WebKit's
    // `runtime.lastError` and `tabs` events cannot be replaced, so a callback that fails
    // here is answered by a bridge call that fails with the same message: WebKit sets it.
    // ponytail: a group's `windowId` is learned from those per-window calls. A group first
    // heard of in an event costs one call per window to place.
    package nonisolated static let script = #"""
        ;(() => {
          // Chrome's API: Safari app extensions get Safari's (`ExtensionChromiumGaps.safariFlag`).
          if (globalThis[Symbol.for('vane.safari.extension')] === true) return;
          for (const api of new Set([globalThis.chrome, globalThis.browser])) {
            try {
              if (!api?.tabs?.create || !api.runtime?.getManifest || api.tabGroups !== undefined) continue;
              const runtime = api.runtime, tabs = api.tabs, manifest = runtime.getManifest();
              if (manifest.manifest_version !== 3 || !manifest.permissions?.includes('tabGroups')) continue;
              // WebKit weakly caches nested API wrappers; keep these and their additions.
              Object.defineProperty(api, Symbol('Vane tab group owners'), {value: [runtime, tabs, api.windows]});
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
              const annotate = async list => {
                const members = new Map();
                await Promise.all([...new Set(list.map(tab => tab.windowId))].filter(Number.isInteger).map(async id => {
                  try { members.set(id, (await inWindow(id)).members); } catch (error) { console.error(error); }
                }));
                for (const tab of list) tab.groupId = members.get(tab.windowId)?.[tab.index] ?? NONE;
                return list;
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
                  const {groupId, ...rest} = info ?? {};
                  return wrap(original.query, [rest], callback, async list => {
                    // A shared Space can return the same tab once per window.
                    const unique = [...new Map(list.map(tab => [tab.id, tab])).values()];
                    const annotated = await annotate(unique);
                    return groupId === undefined ? annotated : annotated.filter(tab => tab.groupId === groupId);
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
              for (const [key, value] of Object.entries(extra)) {
                try { Object.defineProperty(tabs, key, {configurable: true, writable: true, value}); }
                catch (error) { console.error(error); }
              }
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
