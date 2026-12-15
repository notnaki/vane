import AppKit
import SwiftUI
import WebKit

/// The odd members missing from namespaces WebKit already has: `tabs.discard`, `highlight`
/// and the zoom settings; `action`'s badge text colour; `permissions`' host access requests;
/// and calls that answer as Chrome does for an extension outside the store or outside
/// ChromeOS kiosk mode. Each uses what Vane has: its tab unloading, its sidebar selection,
/// its per-site zoom, its badge, Site Control's access switch and its store updater.
@MainActor package enum ExtensionExtrasAPI {
    package nonisolated static func handles(_ operation: String) -> Bool {
        ["tabs.", "action.", "permissions.", "runtime."].contains { operation.hasPrefix($0) }
    }

    /// Chrome's own words for its kiosk-only calls.
    nonisolated static let restartError = "Function available only for ChromeOS kiosk mode."
    nonisolated static let restartAfterDelayError = "API available only for ChromeOS kiosk mode."

    /// Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `reply` and `define`.
    package nonisolated static let script = #"""
        {
          const tabs = api.tabs;
          const current = async tabId => {
            if (Number.isInteger(tabId)) return tabId;
            const [tab] = await tabs.query({active: true, lastFocusedWindow: true});
            if (!tab) throw new Error('No active tab.');
            return tab.id;
          };
          if (tabs) {
            // Vane unloads the tab as it does an idle one: it reloads when shown.
            define(tabs, 'discard', (tabId, callback) => {
              if (typeof tabId === 'function') [tabId, callback] = [undefined, tabId];
              return answer((async () => {
                let id = tabId;
                if (!Number.isInteger(id)) {
                  // The least important tab: the one used longest ago that Vane may unload.
                  const ranked = await Promise.all((await tabs.query({active: false})).map(async tab =>
                    [tab.id, await ask('tabs.discard', {probe: true}, tab.id).catch(() => null)]));
                  id = ranked.filter(([, used]) => used !== null).sort((a, b) => a[1] - b[1])[0]?.[0];
                  if (id === undefined) return undefined;
                }
                if (!await ask('tabs.discard', {}, id)) return undefined;
                return {...await tabs.get(id), discarded: true, status: 'unloaded'};
              })(), callback);
            });
            // Through WebKit's own `highlighted`, which is the sidebar's multi-selection.
            define(tabs, 'highlight', (info, callback) => answer((async () => {
              const windowId = Number.isInteger(info?.windowId) && info.windowId !== -2 ? info.windowId : undefined;
              const list = await tabs.query(windowId === undefined ? {currentWindow: true} : {windowId});
              const wanted = [info?.tabs].flat().map(index => {
                const tab = list.find(tab => tab.index === index);
                if (!tab) throw new Error('No tab at index: ' + index + '.');
                return tab;
              });
              if (!wanted.length) throw new Error('No tab at index: undefined.');
              await tabs.update(wanted[0].id, {active: true});
              for (const tab of wanted.slice(1)) await tabs.update(tab.id, {highlighted: true});
              for (const tab of await tabs.query({windowId: wanted[0].windowId, highlighted: true}))
                if (!wanted.some(item => item.id === tab.id)) await tabs.update(tab.id, {highlighted: false});
              return api.windows.get(wanted[0].windowId, {populate: true});
            })(), callback));
            // Vane's own Split View. Chrome's rules are checked here, on the tabs as the
            // extension sees them; the host checks the window and that neither is a pane yet.
            define(tabs, 'createSplit', (tabIds, callback) => answer((async () => {
              if (!Array.isArray(tabIds) || tabIds.length !== 2 || !tabIds.every(id => Number.isInteger(id) && id >= 0))
                throw new Error('tabIds must be an array of exactly two tab IDs.');
              const [a, b] = await Promise.all(tabIds.map(id => tabs.get(id)));
              if (a.id === b.id) throw new Error('A tab cannot be split with itself.');
              if (a.windowId !== b.windowId || a.pinned !== b.pinned || (a.groupId ?? -1) !== (b.groupId ?? -1))
                throw new Error('Tabs must be in the same window and have the same pinned and group state.');
              if (Math.abs(a.index - b.index) !== 1) throw new Error('Tabs must be adjacent.');
              const token = await ask('tabs.splitToken', {}, b.id);
              return ask('tabs.createSplit', {with: token}, a.id);
            })(), callback));
            define(tabs, 'unsplit', (splitViewId, callback) => answer((async () => {
              if (!Number.isInteger(splitViewId) || splitViewId < 0) throw new Error('splitViewId must be a non-negative integer.');
              await ask('tabs.unsplit', {id: splitViewId});
            })(), callback));
            // Vane zooms each site as a whole, remembering it: Chrome's default settings.
            const zoom = {mode: 'automatic', scope: 'per-origin', defaultZoomFactor: 1};
            define(tabs, 'getZoomSettings', (tabId, callback) => {
              if (typeof tabId === 'function') [tabId, callback] = [undefined, tabId];
              return answer(current(tabId).then(id => tabs.get(id)).then(() => ({...zoom})), callback);
            });
            define(tabs, 'setZoomSettings', (tabId, settings, callback) => {
              if (typeof tabId !== 'number' && tabId !== undefined) [tabId, settings, callback] = [undefined, tabId, settings];
              return answer(current(tabId).then(id => tabs.get(id)).then(() => {
                if ((settings?.mode ?? zoom.mode) !== zoom.mode || (settings?.scope ?? zoom.scope) !== zoom.scope)
                  throw new Error('Vane zooms each site as a whole and remembers it; a tab’s zoom mode and scope cannot change.');
              }), callback);
            });
          }
          if (api.action) {
            // Any CSS colour, as Chrome takes it, read back as RGBA.
            const rgba = color => {
              if (Array.isArray(color) && color.length === 4 && color.every(value => Number.isInteger(value) && value >= 0 && value <= 255)) return color;
              if (typeof color === 'string' && typeof OffscreenCanvas === 'function') {
                const pen = new OffscreenCanvas(1, 1).getContext('2d');
                pen.fillStyle = '#010203';
                pen.fillStyle = color;
                if (pen.fillStyle !== '#010203' || /^#0*10203$/i.test(color.trim())) {
                  pen.fillRect(0, 0, 1, 1);
                  return [...pen.getImageData(0, 0, 1, 1).data];
                }
              }
              throw new Error('The color specification could not be parsed.');
            };
            define(api.action, 'setBadgeTextColor', (details, callback) => answer((async () => {
              const color = rgba(details?.color);
              await ask('action.badgeTextColor', {color}, details?.tabId);
            })(), callback));
            define(api.action, 'getBadgeTextColor', (details, callback) => {
              if (typeof details === 'function') [details, callback] = [undefined, details];
              return answer(ask('action.badgeTextColor', {}, details?.tabId), callback);
            });
          }
          if (api.permissions) {
            const request = op => (details, callback) => answer((async () => {
              if (details?.documentId !== undefined && details?.tabId === undefined) throw new Error('Vane cannot show a request for a document; give its tabId.');
              if (!Number.isInteger(details?.tabId)) throw new Error('Must specify either documentId or tabId.');
              await ask(op, details.pattern === undefined ? {} : {pattern: String(details.pattern)}, details.tabId);
            })(), callback);
            define(api.permissions, 'addHostAccessRequest', request('permissions.addHostAccessRequest'));
            define(api.permissions, 'removeHostAccessRequest', request('permissions.removeHostAccessRequest'));
          }
          // WebKit keeps no cache of webRequest decisions to flush.
          if (api.webRequest) define(api.webRequest, 'handlerBehaviorChanged', callback => reply(callback, undefined));
          // Vane updates only store extensions, from the store: no update URL to add data to.
          if (api.extension) define(api.extension, 'setUpdateUrlData', () => {});
          define(api.runtime, 'requestUpdateCheck', callback => answer(ask('runtime.requestUpdateCheck'), callback));
          define(api.runtime, 'restart', () => console.error(new Error('\#(restartError)')));
          define(api.runtime, 'restartAfterDelay', (seconds, callback) => answer(Promise.reject(new Error('\#(restartAfterDelayError)')), callback));
        }
        """#
}

/// Per profile: what extensions asked of the toolbar and the user. Lost with the extension.
@MainActor final class ExtensionExtrasState {
    package struct Key: Hashable { let context: ObjectIdentifier; let tab: Tab.ID? }
    struct AccessRequest { let origin: String; let pattern: WKWebExtension.MatchPattern? }
    private(set) var badgeTextColors: [Key: [Int]] = [:]
    private var requests: [Key: AccessRequest] = [:]
    var updateChecks: [ObjectIdentifier: Date] = [:]
    /// Each extension's `tabs.createSplit` ids, naming the tabs it split. Vane's splits have no
    /// id of their own: the id names the split holding exactly those tabs, so one the user has
    /// since grown or remade with other tabs is not the extension's to undo.
    /// ponytail: an id outlives its split until `unsplit` asks for it, and tabs carry no
    /// `splitViewId`. Add both if an extension needs to find splits it didn't make.
    var splitPanes: [ObjectIdentifier: [Int: Set<Tab.ID>]] = [:]
    private var lastSplitID = 0

    func splitID(_ context: WKWebExtensionContext, panes: [Tab.ID]) -> Int {
        lastSplitID += 1
        // A newer split of the same tabs replaces the old id, which would otherwise undo it.
        let key = ObjectIdentifier(context)
        splitPanes[key] = splitPanes[key]?.filter { $0.value != Set(panes) }
        splitPanes[key, default: [:]][lastSplitID] = Set(panes)
        return lastSplitID
    }

    /// The tab's own colour, else the extension's, else nil: Vane's white on its accent.
    func badgeTextColor(_ context: WKWebExtensionContext, tab: Tab.ID?) -> [Int]? {
        badgeTextColors[Key(context: ObjectIdentifier(context), tab: tab)] ?? badgeTextColors[Key(context: ObjectIdentifier(context), tab: nil)]
    }

    func color(_ context: WKWebExtensionContext, tab: Tab.ID?) -> Color? {
        badgeTextColor(context, tab: tab).map { Color(.sRGB, red: Double($0[0]) / 255, green: Double($0[1]) / 255,
                                                     blue: Double($0[2]) / 255, opacity: Double($0[3]) / 255) }
    }

    func setBadgeTextColor(_ color: [Int], _ context: WKWebExtensionContext, tab: Tab.ID?) {
        badgeTextColors[Key(context: ObjectIdentifier(context), tab: tab)] = color
    }

    /// The origin a URL's request belongs to: a request lapses when the tab leaves it.
    nonisolated static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host() else { return nil }
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    func addRequest(_ context: WKWebExtensionContext, tab: Tab, pattern: String?) throws {
        guard let url = tab.currentURL, let origin = Self.origin(url) else {
            throw ExtensionHost.Failure("Vane cannot show a host access request on this page.")
        }
        let parsed = try pattern.map { pattern in
            do { return try WKWebExtension.MatchPattern(string: pattern) }
            catch { throw ExtensionHost.Failure("Invalid pattern: \(pattern).") }
        }
        let ext = context.webExtension
        guard ext.allRequestedMatchPatterns.union(ext.optionalPermissionMatchPatterns).contains(where: { $0.matches(url) }) else {
            throw ExtensionHost.Failure("Extension cannot add a host access request for a host it cannot request access to.")
        }
        guard !context.hasAccess(to: url) else {
            throw ExtensionHost.Failure("Extension cannot add a host access request for a host it already has access to.")
        }
        requests[Key(context: ObjectIdentifier(context), tab: tab.id)] = AccessRequest(origin: origin, pattern: parsed)
    }

    func removeRequest(_ context: WKWebExtensionContext, tab: Tab, pattern: String?) throws {
        let key = Key(context: ObjectIdentifier(context), tab: tab.id)
        guard let request = requests[key], pattern == nil || request.pattern?.string == pattern else {
            throw ExtensionHost.Failure("Extension cannot remove a host access request that doesn't exist.")
        }
        requests[key] = nil
    }

    /// Whether Site Control shows the extension asking for this tab's site.
    func requestsAccess(_ context: WKWebExtensionContext, tab: Tab) -> Bool {
        let key = Key(context: ObjectIdentifier(context), tab: tab.id)
        guard let request = requests[key] else { return false }
        let url = tab.currentURL
        guard Self.origin(url) == request.origin else { requests[key] = nil; return false }
        return url.map { !context.hasAccess(to: $0) && (request.pattern?.matches($0) ?? true) } ?? false
    }

    func forget(_ context: WKWebExtensionContext) {
        let id = ObjectIdentifier(context)
        badgeTextColors = badgeTextColors.filter { $0.key.context != id }
        requests = requests.filter { $0.key.context != id }
        updateChecks[id] = nil
        splitPanes[id] = nil
    }
}

extension ExtensionHost {
    package func extrasAnswer(_ operation: String, _ arguments: [String: Any], for context: WKWebExtensionContext, tab shim: ExtTab?) async throws -> Any {
        // A tab the extension named: WebKit already refused one it does not know or may not see.
        func named() throws -> Tab {
            guard let tab = shim?.tab, shim?.store?.profileID == profileID else { throw Failure("No tab with that id.") }
            return tab
        }
        switch operation {
        case "tabs.discard":
            let tab = try named()
            let active = TabStore.all.contains { $0.current == tab.id }
            if arguments["probe"] as? Bool == true {
                return active || tab.suspended || tab.existingWeb == nil ? NSNull() : tab.lastActive.timeIntervalSince1970
            }
            guard !active, !tab.suspended, tab.existingWeb != nil else { return false }
            tab.suspend()
            sync()
            return tab.suspended
        case "tabs.splitToken":
            return try tabGroups.resolve(shim, for: context).tab.id.uuidString
        case "tabs.createSplit":
            let (first, store) = try tabGroups.resolve(shim, for: context)
            // The second tab, by the token WebKit resolved for it in `tabs.splitToken`.
            guard let token = (arguments["with"] as? String).flatMap(UUID.init(uuidString:)),
                  let second = store.tabs.first(where: { $0.id == token }) else {
                throw Failure("Tabs must be in the same window.")
            }
            _ = try tabGroups.resolve(ExtTab(second, in: store), for: context)
            guard !store.isTabLocked(first.id), !store.isTabLocked(second.id) else { throw Failure("No tab with that id.") }
            guard !store.isLittle else { throw Failure("A Little Vane window has no room for Split View.") }
            guard first.kind == second.kind else { throw Failure("Tabs must be in the same window and have the same pinned and group state.") }
            guard !store.splits.contains(where: { $0.contains(first.id) || $0.contains(second.id) }) else {
                throw Failure("Tabs must not already be in a split view.")
            }
            // In the strip's order, as Chrome draws them, without moving focus.
            let ordered = store.tabs.filter { $0.id == first.id || $0.id == second.id }.map(\.id)
            guard var made = Split(tabs: ordered, vertical: Prefs.stackSplits) else { throw Failure("A tab cannot be split with itself.") }
            if let here = store.current, made.contains(here) { made = made.focusing(here) }
            store.splits.append(made)
            sync()
            return extras.splitID(context, panes: made.tabs)
        case "tabs.unsplit":
            let id = arguments["id"] as? Int ?? -1, key = ObjectIdentifier(context)
            let panes = extras.splitPanes[key]?[id] ?? []
            // Every pane must still be one the extension may see, as when it made the split.
            func visible(_ split: Split, in store: TabStore) -> Bool {
                split.tabs.allSatisfy { id in
                    guard let tab = store.tabs.first(where: { $0.id == id }), !store.isTabLocked(id) else { return false }
                    return (try? tabGroups.resolve(ExtTab(tab, in: store), for: context)) != nil
                }
            }
            var found: (TabStore, Split)?
            for store in TabStore.all where store.profileID == profileID {
                if let split = store.splits.first(where: { Set($0.tabs) == panes }), visible(split, in: store) { found = (store, split) }
            }
            // Kept on a miss: a split in a Space the window has left comes back with it.
            guard let (store, split) = found else { throw Failure("No split view with id: \(id).") }
            extras.splitPanes[key]?[id] = nil
            store.separateSplit(split)
            sync()
            return NSNull()
        case "action.badgeTextColor":
            let tab = shim == nil ? nil : try named().id
            if let color = arguments["color"] as? [Int] {
                guard color.count == 4, color.allSatisfy({ (0...255).contains($0) }) else {
                    throw Failure("The color specification could not be parsed.")
                }
                extras.setBadgeTextColor(color, context, tab: tab)
                objectWillChange.send()
                return NSNull()
            }
            return extras.badgeTextColor(context, tab: tab) ?? [255, 255, 255, 255]
        case "permissions.addHostAccessRequest":
            try extras.addRequest(context, tab: try named(), pattern: arguments["pattern"] as? String)
            objectWillChange.send()
            return NSNull()
        case "permissions.removeHostAccessRequest":
            try extras.removeRequest(context, tab: try named(), pattern: arguments["pattern"] as? String)
            objectWillChange.send()
            return NSNull()
        case "runtime.requestUpdateCheck":
            // Vane updates store extensions from the store; it has nowhere to look for others.
            guard let path = path(of: context), let source = storeSource(for: path) else { return ["status": "no_update"] }
            let id = ObjectIdentifier(context)
            if let last = extras.updateChecks[id], Date.now.timeIntervalSince(last) < 60 { return ["status": "throttled"] }
            extras.updateChecks[id] = .now
            // ponytail: an update installs at once and restarts the extension, so its answer
            // reaches no one; one that needs the user's review waits on the Extensions page.
            let version = context.webExtension.version
            guard try await installStore(source, automatic: true, review: { _ in false }) else { return ["status": "no_update"] }
            return ["status": "update_available", "version": entries.first { $0.path == path }?.version ?? version ?? ""]
        default:
            throw Failure("Vane does not answer \(operation).")
        }
    }
}
