import AppKit
import SwiftUI
import WebKit

/// Per profile: what extensions asked of the toolbar and the user. Lost with the extension.
@MainActor package final class ExtensionExtrasState {
    package struct Key: Hashable { let context: ObjectIdentifier; let tab: Tab.ID? }
    struct AccessRequest { let origin: String; let pattern: WKWebExtension.MatchPattern? }
    private(set) var badgeTextColors: [Key: [Int]] = [:]
    private var requests: [Key: AccessRequest] = [:]
    package var updateChecks: [ObjectIdentifier: Date] = [:]
    /// Loaded contexts whose menu items and alarms have been made again, with how long the Mac had
    /// slept by then, and the version each replaced, when an update loaded it (`ExtensionStartup`).
    package var restored: [ObjectIdentifier: TimeInterval] = [:]
    package var replacedVersions: [ObjectIdentifier: String] = [:]
    /// Each extension's `tabs.createSplit` ids, naming the tabs it split. Vane's splits have no
    /// id of their own: the id names the split holding exactly those tabs, so one the user has
    /// since grown or remade with other tabs is not the extension's to undo.
    /// ponytail: an id outlives its split until `unsplit` asks for it, and tabs carry no
    /// `splitViewId`. Add both if an extension needs to find splits it didn't make.
    package var splitPanes: [ObjectIdentifier: [Int: Set<Tab.ID>]] = [:]
    private var lastSplitID = 0

    package func splitID(_ context: WKWebExtensionContext, panes: [Tab.ID]) -> Int {
        lastSplitID += 1
        // A newer split of the same tabs replaces the old id, which would otherwise undo it.
        let key = ObjectIdentifier(context)
        splitPanes[key] = splitPanes[key]?.filter { $0.value != Set(panes) }
        splitPanes[key, default: [:]][lastSplitID] = Set(panes)
        return lastSplitID
    }

    /// The tab's own colour, else the extension's, else nil: Vane's white on its accent.
    package func badgeTextColor(_ context: WKWebExtensionContext, tab: Tab.ID?) -> [Int]? {
        badgeTextColors[Key(context: ObjectIdentifier(context), tab: tab)] ?? badgeTextColors[Key(context: ObjectIdentifier(context), tab: nil)]
    }

    func color(_ context: WKWebExtensionContext, tab: Tab.ID?) -> Color? {
        badgeTextColor(context, tab: tab).map { Color(.sRGB, red: Double($0[0]) / 255, green: Double($0[1]) / 255,
                                                     blue: Double($0[2]) / 255, opacity: Double($0[3]) / 255) }
    }

    package func setBadgeTextColor(_ color: [Int], _ context: WKWebExtensionContext, tab: Tab.ID?) {
        badgeTextColors[Key(context: ObjectIdentifier(context), tab: tab)] = color
    }

    /// The origin a URL's request belongs to: a request lapses when the tab leaves it.
    nonisolated static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host() else { return nil }
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    package func addRequest(_ context: WKWebExtensionContext, tab: Tab, pattern: String?) throws {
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

    package func removeRequest(_ context: WKWebExtensionContext, tab: Tab, pattern: String?) throws {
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
        restored[id] = nil
        replacedVersions[id] = nil
    }
}
