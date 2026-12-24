import Foundation
import CryptoKit
import WebKit

/// Static uBlock list compatibility, owned by one accepted installation. The
/// built-in blocker remains independent; these lists never attach to private pages.
@MainActor package final class ExtensionFilterBridge: NSObject {
    private static let active = NSHashTable<ExtensionFilterBridge>.weakObjects()
    private static let controllers = NSMapTable<WKUserContentController, Attachment>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private final class Attachment {
        let profileID: UUID
        let lists: [WKContentRuleList]
        init(_ profileID: UUID, _ lists: [WKContentRuleList]) { self.profileID = profileID; self.lists = lists }
    }

    static func recognizes(_ ext: WKWebExtension) -> Bool {
        ext.manifestVersion == 2 && ext.displayName == "uBlock Origin"
            && ext.requestedPermissions.contains(WKWebExtension.Permission(rawValue: "webRequest"))
            // The display name is spoofable; native blocking also needs the manifest to ask
            // for blocking, not just request observation.
            && (ext.manifest["permissions"] as? [String] ?? []).contains("webRequestBlocking")
    }

    static func apply(to controller: WKUserContentController, profileID: UUID) {
        if let previous = controllers.object(forKey: controller) { previous.lists.forEach(controller.remove) }
        let lists = profileID == Profile.incognito.id ? [] : active.allObjects.filter { $0.profileID == profileID && $0.canApply }.flatMap(\.lists)
        if profileID != Profile.incognito.id {
            for bridge in active.allObjects where bridge.profileID == profileID && !bridge.invalidated {
                if let context = bridge.context, context.isLoaded {
                    ExtensionMV2Compatibility.configureContentWorld(controller, context: context)
                }
            }
        }
        lists.forEach(controller.add)
        controllers.setObject(Attachment(profileID, lists), forKey: controller)
    }

    package static func refreshControllers(profileID: UUID) {
        for controller in controllers.keyEnumerator().allObjects.compactMap({ $0 as? WKUserContentController }) {
            if controllers.object(forKey: controller)?.profileID == profileID { apply(to: controller, profileID: profileID) }
        }
    }

    package let profileID: UUID
    package weak var context: WKWebExtensionContext?
    package weak var background: WKWebView?
    private let changed: () -> Void
    private var timer: Timer?
    private var task: Task<Void, Never>?
    /// A change notice arrived while a refresh was running; refresh once more after it.
    private var rerun = false
    package var watchTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    package var retryDelay: TimeInterval = 5
    package private(set) var invalidated = false
    package var digest = ""
    /// A snapshot that failed to build; it is not retried until uBlock's filters change.
    package var failedDigest = ""
    package var lists: [WKContentRuleList] = []
    package var ruleStore: WKContentRuleListStore?
    package let cachePrefix: String
    package private(set) var status = "Static filter compatibility is preparing."

    init(profileID: UUID, context: WKWebExtensionContext, background: WKWebView?, changed: @escaping () -> Void) {
        self.profileID = profileID; self.context = context; self.background = background; self.changed = changed
        cachePrefix = "vane-mv2-" + profileID.uuidString.lowercased() + "-"
            + SHA256.hash(data: Data(context.uniqueIdentifier.utf8)).map { String(format: "%02x", $0) }.joined() + "-"
        super.init()
        Self.active.add(self)
        // uBlock's background page reports filter changes (see watch()); this slow poll is
        // only a safety net for a missed notice or uBlock internals that differ.
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.schedule() }
        }
        timer?.tolerance = 60
        schedule()
        ExtensionContentHooks.watchFilters(self)
    }

    package var canApply: Bool {
        guard !invalidated, profileID != Profile.incognito.id, let context, context.isLoaded,
              context.hasAccessToAllHosts,
              context.hasPermission(WKWebExtension.Permission(rawValue: "storage")),
              context.hasPermission(WKWebExtension.Permission(rawValue: "webRequest")) else { return false }
        let patterns = Set(context.grantedPermissionMatchPatterns.filter { $0.value > Date() }.keys.map(\.string))
        guard patterns.contains("<all_urls>") || patterns.contains("*://*/*")
            || patterns.isSuperset(of: ["http://*/*", "https://*/*"]) else { return false }
        return offSites != nil
    }

    /// The hosts the user turned the extension off on, which the lists then leave alone like
    /// uBlock's own trusted sites. nil: access is refused in a way a compiled list cannot follow.
    package var offSites: [String]? {
        var hosts: [String] = []
        for (pattern, until) in context?.deniedPermissionMatchPatterns ?? [:]
        // Turned off on a page of its own, say: the lists never apply there.
        where until > Date() && ["*", "http", "https"].contains(pattern.scheme ?? "*") {
            guard until == .distantFuture, pattern.scheme == "*", pattern.path == "/*",
                  let host = pattern.host, host.hasPrefix("*."), host.count > 2 else { return nil }
            hosts.append(String(host.dropFirst(2)))
        }
        return hosts.sorted()
    }
    /// What `offSites` was when the last refresh started.
    package var madeFor: [String] = []

    func permissionsChanged() {
        // A refresh for other sites is no use; the one after it makes the lists for these.
        // A site just turned off is free of the old lists at once, for its next reload.
        if let offSites, offSites != madeFor {
            task?.cancel()
            if !Set(offSites).isSubset(of: madeFor) {
                clear(); failedDigest = ""; setStatus("Static filter compatibility is preparing.")
            }
        }
        if !canApply {
            task?.cancel()
            failedDigest = ""
            clear(); setStatus("Static filter compatibility is paused until all website access is allowed.")
        }
        schedule()
    }

    func backgroundChanged(_ web: WKWebView) {
        background = web
        task?.cancel()
        digest = ""; failedDigest = ""
        schedule()
        ExtensionContentHooks.watchFilters(self)
    }

    func invalidate() {
        invalidated = true
        timer?.invalidate(); timer = nil
        task?.cancel(); watchTask?.cancel(); retryTask?.cancel()
        clear()
        UserDefaults.vane.removeObject(forKey: savedKey)
        Self.active.remove(self)
    }

    package func schedule() {
        guard !invalidated else { return }
        guard task == nil else { rerun = true; return }
        rerun = false
        task = Task { [weak self] in
            guard let self else { return }
            await ExtensionContentHooks.refreshFilters(self)
            task = nil
            if rerun { schedule() }
        }
    }

    package func scheduleRetry() {
        retryTask?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 600)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.schedule()
        }
    }

    package func setStatus(_ message: String) {
        guard status != message else { return }
        status = message; changed()
    }

    package func clear() {
        let previous = lists
        lists = []; digest = ""
        Self.refreshControllers(profileID: profileID)
        if let ruleStore { Task { for list in previous { try? await ruleStore.removeContentRuleList(forIdentifier: list.identifier) } } }
    }

    /// The last published policy, so a launch with unchanged filters reuses its compiled lists.
    package var savedKey: String { "extensionFilterBridge." + cachePrefix }
}
