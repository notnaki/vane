import WebKit

/// Ad and tracker blocking, as on the Mac: the Mac's built-in EasyList starter list and its
/// converter (Sources/VaneCore/BlockerRules.swift, compiled into this app unchanged), turned into
/// a WebKit content rule list once per launch and added to every tab's content controller.
/// WebKit caches the compiled list under the same `vane-<hash>` identifier the Mac uses, so a
/// relaunch is a store lookup rather than a compile.
@MainActor enum Blocker: BlockerRuleConverting {
    /// The Mac's setting name. On by default: a browser that ships a blocker and leaves it off ships nothing.
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "blockerEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "blockerEnabled"); controllers.allObjects.forEach(apply) }
    }

    private static var list: WKContentRuleList?
    private static var compiling = false
    /// Every tab's controller, Incognito ones included, so the list reaches tabs made before it
    /// was ready and leaves them all when blocking is turned off.
    private static let controllers = NSHashTable<WKUserContentController>.weakObjects()

    static func apply(to controller: WKUserContentController) {
        controllers.add(controller)
        start()
        guard let list else { return }
        controller.remove(list)
        if enabled { controller.add(list) }
    }

    /// Compile (or fetch from WebKit's cache) off the main thread. Called at launch and by each tab.
    static func start() {
        guard enabled, list == nil, !compiling else { return }
        compiling = true
        Task {
            defer { compiling = false }
            let json = await Task.detached(priority: .utility) { convert(builtin).json }.value
            let id = "vane-\(hash(json))"
            guard let store = WKContentRuleListStore.default() else { return }
            do {
                if let hit = try? await store.contentRuleList(forIdentifier: id) { list = hit }
                else { list = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) }
            } catch {
                NSLog("[vane] content blocker compile failed: %@", error.localizedDescription)
                return
            }
            controllers.allObjects.forEach(apply)
        }
    }
}
