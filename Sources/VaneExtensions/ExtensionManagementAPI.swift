import AppKit
import Combine
import WebKit
import vane

/// `chrome.management` for system WebKit, which has none, over Vane's own list of
/// installed extensions: the profile's, as the Extensions page shows them. Turning one on
/// may ask the user to review its access, as the page does, and removing another extension
/// always asks first. Vane has no apps, so the app calls fail as Chrome's do for an
/// extension. Without the permission only `getSelf`, `uninstallSelf` and
/// `getPermissionWarningsByManifest` are there, as in Chrome.
@MainActor enum ExtensionManagementAPI {
    nonisolated static let permission = "management"

    /// Whether `uninstall` asks the user first. Removing another extension always does, as in
    /// Chrome; an extension removing itself asks only when it passed `showConfirmDialog`.
    nonisolated static func confirmsUninstall(self selfUninstall: Bool, requested: Bool) -> Bool {
        !selfUninstall || requested
    }

    /// Required, MV3 only, as the other stand-ins.
    nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        manifest["manifest_version"] as? Int == 3 && (manifest["permissions"] as? [String])?.contains(permission) == true
    }

    /// Permissions Chrome installs without a warning.
    nonisolated static let silent: Set<String> = [
        "activeTab", "alarms", "contextMenus", "menus", "cookies", "declarativeNetRequestWithHostAccess", "idle",
        "offscreen", "scripting", "sidePanel", "storage", "unlimitedStorage", "userScripts", "webRequest"
    ]

    /// What Chrome would warn about before installing this manifest, in Vane's consent wording.
    nonisolated static func warnings(_ manifest: [String: Any]) -> [String] {
        let declared = manifest["permissions"] as? [String] ?? []
        let content = (manifest["content_scripts"] as? [[String: Any]] ?? []).flatMap { $0["matches"] as? [String] ?? [] }
        let sites = Set(declared.filter { $0.contains("://") || $0 == "<all_urls>" } + (manifest["host_permissions"] as? [String] ?? []) + content)
        let permissions = Set(declared).subtracting(sites).subtracting(silent)
            .map(ExtensionAccess.phrase).filter { !$0.isEmpty }
        let all = sites.contains { ["<all_urls>", "*://*/*", "http://*/*", "https://*/*"].contains($0) }
        let hosts = Set(sites.compactMap { pattern -> String? in
            guard let range = pattern.range(of: "://") else { return nil }
            let host = pattern[range.upperBound...].prefix { $0 != "/" }
            return host.isEmpty ? nil : String(host)
        })
        let site = all ? ["Read and change your data on all websites"]
            : hosts.sorted().map { "Read and change your data on " + ($0.hasPrefix("*.") ? "all " + $0.dropFirst(2) + " sites" : $0) }
        return Array(Set(permissions)).sorted() + site
    }

    // Requests travel over `ExtensionChromiumGaps`' `ask`, as `management.<op>`. Events come
    // from one call the host holds open until the list changes, as `downloads`' do.
    // ponytail: a listening context stays awake while it listens, as for downloads.
    /// Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `declared`,
    /// `define`, `namespace` and `manifest`.
    nonisolated static let script = #"""
        define(api, 'management', namespace());
        {
          const management = api.management, call = (op, args = {}) => ask('management.' + op, args);
          // Over the stand-in's own answers: it hands out an empty event for any `on…` key.
          const set = (key, value) => Object.defineProperty(management, key, {configurable: true, value});
          const done = promise => promise.then(() => {});
          set('uninstallSelf', (options, callback) => {
            if (typeof options === 'function') [options, callback] = [undefined, options];
            return answer(done(call('uninstall', {self: true, confirm: options?.showConfirmDialog === true})), callback);
          });
          set('getPermissionWarningsByManifest', (text, callback) => answer((async () => {
            let parsed;
            try { parsed = JSON.parse(String(text)); } catch { throw new Error('Failed to parse manifest.'); }
            if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('Failed to parse manifest.');
            return call('warnings', {manifest: parsed});
          })(), callback));
          if (manifest.replacement_web_app !== undefined)
            set('installReplacementWebApp', callback => answer(Promise.reject(new Error('Vane does not install web apps.')), callback));
          if (declared.has('management')) {
            set('getAll', callback => answer(call('all'), callback));
            set('get', (id, callback) => answer(call('get', {id: String(id)}), callback));
            set('setEnabled', (id, enabled, callback) => answer(done(call('setEnabled', {id: String(id), enabled: enabled === true})), callback));
            set('uninstall', (id, options, callback) => {
              if (typeof options === 'function') [options, callback] = [undefined, options];
              return answer(done(call('uninstall', {id: String(id), confirm: true})), callback);
            });
            set('getPermissionWarningsById', (id, callback) => answer(call('warnings', {id: String(id)}), callback));
            // Every installed item is an extension: Chrome's errors for an app that is not one.
            for (const key of ['launchApp', 'setLaunchType', 'createAppShortcut'])
              set(key, (id, ...rest) => answer(done(call('app', {id: String(id)})), typeof rest.at(-1) === 'function' ? rest.at(-1) : undefined));
            set('generateAppForLink', (url, title, callback) => answer(Promise.reject(new Error('Vane does not install web apps.')), callback));
            const listeners = {installed: new Set(), uninstalled: new Set(), enabled: new Set(), disabled: new Set()};
            const listening = () => Object.values(listeners).some(set => set.size > 0);
            const fire = (set, value) => { for (const listener of [...set]) try { listener(value); } catch (error) { console.error(error); } };
            let polling = false, stamp, known = new Map();
            const poll = async () => {
              if (polling || !listening()) return;
              polling = true;
              while (listening()) {
                try {
                  const reply = await call('watch', stamp === undefined ? {} : {after: stamp});
                  const next = new Map(reply.items.map(info => [info.id, info]));
                  if (stamp !== undefined) {
                    for (const [id, info] of next) {
                      const before = known.get(id);
                      // Chrome reports an update as an install.
                      if (!before || before.version !== info.version) fire(listeners.installed, info);
                      else if (before.enabled !== info.enabled) fire(info.enabled ? listeners.enabled : listeners.disabled, info);
                    }
                    for (const id of known.keys()) if (!next.has(id)) fire(listeners.uninstalled, id);
                  }
                  stamp = reply.stamp;
                  known = next;
                } catch (error) {
                  console.error(error);
                  await new Promise(resolve => setTimeout(resolve, 2000));
                }
              }
              polling = false;
            };
            for (const [key, listenersOf] of Object.entries(listeners)) set('on' + key[0].toUpperCase() + key.slice(1), Object.freeze({
              addListener(listener) { if (typeof listener !== 'function') throw new TypeError('Listener must be a function'); listenersOf.add(listener); poll(); },
              removeListener(listener) { listenersOf.delete(listener); },
              hasListener: listener => listenersOf.has(listener),
              hasListeners: () => listenersOf.size > 0
            }));
          }
        }
        """#
}

extension ExtensionHost {
    /// One installation as Chrome's `ExtensionInfo`.
    private func managementInfo(_ entry: Entry) -> [String: Any]? {
        guard let id = runtimeID(of: entry.path), let base = baseURL(of: entry.path) else { return nil }
        let manifest = acceptedManifest(of: entry.path) ?? [:]
        let ext = entry.context?.webExtension
        let store = storeSource(for: entry.path)
        func page(_ path: String?) -> String { path.map { base.appendingPathComponent($0).absoluteString } ?? "" }
        var info: [String: Any] = [
            "id": id, "name": ext?.displayName ?? entry.name, "shortName": ext?.displayShortName ?? entry.name,
            "description": ext?.displayDescription ?? entry.summary, "version": entry.version,
            "type": "extension", "isApp": false, "installType": installType(of: entry.path),
            "enabled": entry.enabled, "mayDisable": true, "offlineEnabled": manifest["offline_enabled"] as? Bool ?? false,
            "homepageUrl": manifest["homepage_url"] as? String ?? store?.listingURL.absoluteString ?? "",
            "optionsUrl": page((manifest["options_ui"] as? [String: Any])?["page"] as? String ?? manifest["options_page"] as? String),
            "permissions": (manifest["permissions"] as? [String] ?? []).filter { !$0.contains(":") && $0 != "<all_urls>" },
            "hostPermissions": manifest["host_permissions"] as? [String] ?? [],
            "icons": (manifest["icons"] as? [String: String] ?? [:]).compactMap { size, path in
                Int(size).map { ["size": $0, "url": page(path)] as [String: Any] }
            }.sorted { ($0["size"] as? Int ?? 0) < ($1["size"] as? Int ?? 0) }
        ]
        if let name = manifest["version_name"] as? String { info["versionName"] = name }
        if let update = store != nil ? "https://clients2.google.com/service/update2/crx" : manifest["update_url"] as? String { info["updateUrl"] = update }
        if !entry.enabled { info["disabledReason"] = "unknown"; info["mayEnable"] = true }
        return info
    }

    private func managementInfos() -> [[String: Any]] { entries.compactMap(managementInfo) }

    private func managementEntry(_ id: Any?) throws -> Entry {
        let id = id as? String ?? ""
        guard let entry = entries.first(where: { runtimeID(of: $0.path) == id }) else {
            throw Failure("Failed to find extension with id \(id).")
        }
        return entry
    }

    /// Wakes on the host's next change, or at `deadline`.
    func nextChange(before deadline: ContinuousClock.Instant) async {
        let (changes, continuation) = AsyncStream<Void>.makeStream()
        let subscription = objectWillChange.sink { _ in continuation.yield() }
        let timer = Task { try? await Task.sleep(until: deadline); continuation.finish() }
        for await _ in changes { break }
        timer.cancel()
        subscription.cancel()
    }

    func managementAnswer(_ operation: String, _ arguments: [String: Any], for context: WKWebExtensionContext) async throws -> Any {
        let manifest = context.webExtension.manifest
        if operation == "warnings", let given = arguments["manifest"] as? [String: Any] { return ExtensionManagementAPI.warnings(given) }
        let selfUninstall = operation == "uninstall" && arguments["self"] as? Bool == true
        guard selfUninstall || ExtensionManagementAPI.declared(manifest) else {
            throw Failure("This extension has not requested the management permission.")
        }
        switch operation {
        case "all":
            return managementInfos()
        case "get":
            return managementInfo(try managementEntry(arguments["id"])) ?? NSNull()
        case "warnings":
            let entry = try managementEntry(arguments["id"])
            return ExtensionManagementAPI.warnings(acceptedManifest(of: entry.path) ?? [:])
        case "app":
            let entry = try managementEntry(arguments["id"])
            throw Failure("Extension \(runtimeID(of: entry.path) ?? "") is not an App.")
        case "setEnabled":
            let entry = try managementEntry(arguments["id"])
            let enable = arguments["enabled"] as? Bool == true
            guard enable != entry.enabled else { return NSNull() }
            if !enable { try await setEnabled(false, for: entry.path); return NSNull() }
            // Turning one on may need its access reviewed, which Chrome asks only after a click.
            let gesture = hasOwnPageGesture(context)
            try await setEnabled(true, for: entry.path, review: gesture ? ExtensionConsent.ask : { _ in false })
            guard loaded.contains(where: { $0.path == entry.path }) else {
                throw Failure(gesture ? "The user did not accept the re-enable dialog."
                              : "Re-enabling an extension with increased permissions requires a user gesture")
            }
            return NSNull()
        case "uninstall":
            let entry: Entry
            if selfUninstall {
                guard let own = path(of: context), let found = entries.first(where: { $0.path == own }) else {
                    throw Failure("This extension is no longer installed.")
                }
                entry = found
            } else {
                entry = try managementEntry(arguments["id"])
                guard hasOwnPageGesture(context) else { throw Failure("chrome.management.uninstall requires a user gesture.") }
            }
            let id = runtimeID(of: entry.path) ?? ""
            if ExtensionManagementAPI.confirmsUninstall(self: selfUninstall, requested: arguments["confirm"] as? Bool == true) {
                let alert = StyledAlert()
                alert.symbol = "puzzlepiece.extension"
                alert.messageText = "Remove “\(entry.name)” from this profile?"
                alert.informativeText = selfUninstall ? "“\(entry.name)” asked to be removed."
                    : "“\(context.webExtension.displayName ?? "An extension")” wants to remove it."
                let remove = alert.addButton(withTitle: "Remove")
                remove.keyEquivalent = ""
                SitePermissionPrompt.hold(remove)
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else { throw Failure("Extension \(id) uninstall canceled by user.") }
            }
            try remove(folder: entry.path)
            return NSNull()
        case "watch":
            let after = arguments["after"] as? String, deadline = ContinuousClock.now + .seconds(25)
            while true {
                let items = managementInfos()
                let stamp = ExtensionSignal.stamp(items)
                if stamp != after || ContinuousClock.now >= deadline { return ["stamp": stamp, "items": items] }
                await nextChange(before: deadline)
            }
        default:
            throw Failure("Vane does not answer management.\(operation).")
        }
    }
}
