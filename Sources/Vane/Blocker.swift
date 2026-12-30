import AppKit
import WebKit
import Combine
import VaneCore

/// Ad and tracker blocking through `WKContentRuleListStore` — WebKit's own declarative
/// blocker. The rules are compiled to bytecode once and evaluated inside the network
/// process, so there is no injected JavaScript, nothing to run per page, and a blocked
/// request never leaves the machine.
///
/// ponytail: this converts a documented *subset* of EasyList syntax, not all of it.
/// WebKit's trigger vocabulary genuinely cannot express the rest (no `$redirect`
/// or procedural selectors), so anything outside
/// the subset is counted and dropped rather than half-translated into a rule that quietly
/// blocks the wrong thing. Upgrade path the day that stops being enough: vendor AdGuard's
/// SafariConverter instead of growing this file.
@MainActor package enum Blocker: BlockerRuleConverting {
    private static var incognitoEnabled = true

    // MARK: - Public API

    /// Per profile: one profile can browse with the blocker off without turning it off for
    /// the others. The default profile keeps the un-suffixed key, so an existing preference
    /// carries over.
    package static func enabled(for profileID: UUID) -> Bool {
        if profileID == Profile.incognito.id { return incognitoEnabled }
        return UserDefaults.vane.object(forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) as? Bool ?? true
    }

    package static func setEnabled(_ on: Bool, for profileID: UUID) {
        if profileID == Profile.incognito.id { incognitoEnabled = on }
        else { UserDefaults.vane.set(on, forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) }
        // The lists already compiled are enough for the switch itself, so a reload right after
        // it shows the difference. Reading every source again can take seconds, and only
        // turning blocking on can need it: the sources may have changed while it was off.
        reattachAll()
        if on { refresh() } else { SiteChanges.shared.bump() }
    }

    private static var privateSiteExceptions: [String] = []

    package static func siteExceptions(for profileID: UUID) -> [String] {
        if profileID == Profile.incognito.id { return privateSiteExceptions }
        return UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey("blockerSiteExceptions", profileID)) ?? []
    }

    package static func enabled(for profileID: UUID, url: URL?) -> Bool {
        enabled(for: profileID) && !siteExceptions(for: profileID).contains(url?.host?.lowercased() ?? "")
    }

    package static func setSiteException(_ host: String, allowed: Bool, profileID: UUID, recompile: Bool = true) {
        let host = host.lowercased()
        guard !host.isEmpty else { return }
        var hosts = Set(siteExceptions(for: profileID))
        if allowed { hosts.insert(host) } else { hosts.remove(host) }
        if profileID == Profile.incognito.id { privateSiteExceptions = hosts.sorted() }
        else { UserDefaults.vane.set(hosts.sorted(), forKey: ProfileManager.defaultsKey("blockerSiteExceptions", profileID)) }
        SiteChanges.shared.bump()
        BlockerStatus.shared.revision &+= 1
        if recompile { refresh() }
    }

    package static func exceptionKey(_ profileID: UUID, hosts: [String]) -> String {
        profileID.uuidString + ":" + hash(hosts.sorted().joined(separator: "\n"))
    }

    private static func list(for profileID: UUID) -> [WKContentRuleList]? {
        let hosts = siteExceptions(for: profileID)
        if hosts.isEmpty { return compiled }
        return profileLists[exceptionKey(profileID, hosts: hosts)]
            ?? profileLists.first { $0.key.hasPrefix(profileID.uuidString + ":") }?.value ?? compiled
    }

    /// Attach the compiled list to a web view that is about to be created. Synchronous and
    /// cheap; if the first compile has not finished yet this does nothing and `refresh()`
    /// picks the tab up when it lands.
    package static func apply(to configuration: WKWebViewConfiguration,
                      profileID: UUID = ProfileManager.shared.active.id) {
        apply(to: configuration.userContentController, profileID: profileID)
    }

    /// The same, for a caller that is building the controller rather than the configuration
    /// around it — a popup's, which arrives sharing the opener's and is given one of its own.
    /// See `Tab.contentController`.
    static func apply(to controller: WKUserContentController,
                      profileID: UUID = ProfileManager.shared.active.id) {
        controllers.object(forKey: controller)?.list?.forEach(controller.remove)
        let previous = controllers.object(forKey: controller)
        let on = enabled(for: profileID) && !paused.contains(controller)
        let next = on ? list(for: profileID) : nil
        next?.forEach(controller.add)
        let script = on ? scriptletScript(for: profileID) : nil
        if script !== previous?.script {
            // The scriptlets go last so Vane's own page-world scripts start with unpatched globals.
            if let old = previous?.script { controller.removeScripts([old]) }
            if let script { controller.addUserScript(script) }
        }
        controllers.setObject(Attachment(profileID: profileID, list: next, script: script), forKey: controller)
        ExtensionFilterBridge.apply(to: controller, profileID: profileID)
    }

    /// Controllers of tabs with ads allowed once. No rules at all, rather than rules with an
    /// exception: that needs no compile, and the tab gets them back before it leaves the site.
    private static let paused = NSHashTable<WKUserContentController>.weakObjects()

    static func setPaused(_ on: Bool, for controller: WKUserContentController, profileID: UUID) {
        guard paused.contains(controller) != on else { return }
        if on { paused.add(controller) } else { paused.remove(controller) }
        apply(to: controller, profileID: profileID)
    }

    /// Recompile from the current sources and reattach to every live web view. Cheap after
    /// the first run — the identifier is a hash of the generated JSON, so an unchanged
    /// filter set is a store lookup rather than a compile. Call it at startup. The work is
    /// VaneBlocker's (`BlockerHooks.refresh`).
    package static func refresh(completion: (() -> Void)? = nil) {
        BlockerHooks.refresh(completion)
    }

    /// Add a filter list from disk. Anything in EasyList syntax works — uBlock/AdGuard
    /// subscription files, a hand-written list, whatever the user already has.
    package static func chooseAndAddList() {
        BlockerHooks.chooseAndAddList()
    }

    /// Reattach the current lists to every live web view after a refresh. Includes hover
    /// previews and Easel live views, which are not browser tabs. Weak keys do not keep
    /// those temporary renderers alive.
    package static func reattachAll() {
        for controller in controllers.keyEnumerator().allObjects.compactMap({ $0 as? WKUserContentController }) {
            guard let attachment = controllers.object(forKey: controller) else { continue }
            apply(to: controller, profileID: attachment.profileID)
        }
    }

    // MARK: - Compiled state

    /// Written by VaneBlocker's compile; read here by the synchronous `apply`.
    package static var refreshState = BlockerRefreshState<[WKContentRuleList]>()
    package static var compiled: [WKContentRuleList]? { refreshState.current }
    package static var profileLists: [String: [WKContentRuleList]] = [:]
    static func closePrivateRules() { BlockerHooks.closePrivateRules() }
    /// Private per-site and on/off choices end with the session, and so does the compiled
    /// list that names those sites on disk.
    static func endPrivateSession() {
        guard !privateSiteExceptions.isEmpty || !incognitoEnabled || BlockerHooks.hasPrivateRules() else { return }
        privateSiteExceptions = []
        incognitoEnabled = true
        // A new private window may have made choices of its own by the time this lands.
        refresh { if privateSiteExceptions.isEmpty { closePrivateRules() } }
    }
    package static func hasCurrentExceptionVariant(for profile: UUID) -> Bool {
        profileLists[exceptionKey(profile, hosts: siteExceptions(for: profile))] != nil
    }
    private final class Attachment {
        let profileID: UUID
        let list: [WKContentRuleList]?
        let script: WKUserScript?
        init(profileID: UUID, list: [WKContentRuleList]?, script: WKUserScript?) {
            self.profileID = profileID; self.list = list; self.script = script
        }
    }

    /// Scriptlet table from the last good compile, and one script per site-exception set.
    private static var scriptletTable = ""
    private static var scriptletScripts: [[String]: WKUserScript] = [:]
    package static func setScriptletTable(_ table: String) {
        if scriptletTable != table { scriptletTable = table; scriptletScripts = [:] }
    }
    private static func scriptletScript(for profileID: UUID) -> WKUserScript? {
        let hosts = siteExceptions(for: profileID).sorted()
        if let cached = scriptletScripts[hosts] { return cached }
        // Drop sets no profile has any more, such as before a site exception was added.
        let inUse = Set((ProfileManager.shared.profiles.map(\.id) + [Profile.incognito.id]).map { siteExceptions(for: $0).sorted() })
        scriptletScripts = scriptletScripts.filter { inUse.contains($0.key) }
        guard let source = Scriptlets.source(table: scriptletTable, siteExceptions: hosts) else { return nil }
        // Page world, every frame, document start: before the page's own first script.
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        scriptletScripts[hosts] = script
        return script
    }
    private static let controllers = NSMapTable<WKUserContentController, Attachment>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    package nonisolated static var importedDirectory: URL { Store.directory.appendingPathComponent("FilterLists", isDirectory: true) }

    package nonisolated static func excluding(_ hosts: [String], from json: String) throws -> String {
        // `convert` wrote this array with the same encoder, so the exception goes on its end as
        // text: reading and writing every rule again gives the same bytes, seconds later.
        guard json.first == "[", json.last == "]" else { throw BlockerFiles.Failure("The filter rules are damaged.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let added = String(decoding: try encoder.encode(siteExceptionRules(hosts)), as: UTF8.self)
        if json == "[]" { return added }
        return added == "[]" ? json : json.dropLast() + "," + added.dropFirst()
    }
}

/// Vane owns only identifiers with its prefix. The protected set is captured after a new
/// last-good identifier is published, so cleanup can never remove the recovery target.
package enum BlockerCache {
    package static func stale(_ available: [String], keeping protected: Set<String>) -> [String] {
        available.filter { $0.hasPrefix("vane-") && !protected.contains($0) }
    }
}

/// Serializes WebKit list-store operations across their suspension points. A refresh may
/// begin while an old cleanup is awaiting WebKit, but it cannot publish its identifier until
/// that cleanup releases the gate; if the old task removed the wanted identifier, the newer
/// build recompiles it before publishing.
package final class BlockerAsyncGate: @unchecked Sendable {
    private let stateLock = NSLock()
    private var held: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    package init(held: Bool = false) { self.held = held }

    package func acquire() async {
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if held {
                waiters.append(continuation)
                stateLock.unlock()
            } else {
                held = true
                stateLock.unlock()
                continuation.resume()
            }
        }
    }

    package func release() {
        stateLock.lock()
        let next = waiters.isEmpty ? nil : waiters.removeFirst()
        if next == nil { held = false }
        stateLock.unlock()
        next?.resume()
    }
}

/// Only the newest refresh may publish. Failed candidates leave the current value intact.
package struct BlockerRefreshState<Value> {
    package private(set) var current: Value?
    private var generation: UInt64 = 0
    package init() {}
    package mutating func begin() -> UInt64 { generation &+= 1; return generation }
    package func isCurrent(_ candidate: UInt64) -> Bool { candidate == generation }
    @discardableResult
    package mutating func finish(_ result: Result<Value, Error>, generation candidate: UInt64) -> Bool {
        guard isCurrent(candidate) else { return false }
        if case let .success(value) = result { current = value }
        return true
    }
}
