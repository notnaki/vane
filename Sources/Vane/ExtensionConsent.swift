import AppKit
import SwiftUI
import WebKit

/// The reviewed manifest access, independently of WebKit's session/runtime grants.
/// Exact pattern comparisons deliberately err toward another review rather than silently
/// treating a wider host or path wildcard as already approved.
package struct ExtensionAccess: Codable, Equatable, Sendable {
    package let permissions: Set<String>
    package let sites: Set<String>

    /// Permissions Vane provides itself. WebKit's `requestedPermissions` never lists them, so the
    /// review, the upgrade of records from before Vane provided one, and diagnostics read this list.
    nonisolated static let vaneProvided: Set<String> = [
        "debugger", "management", "downloads", "downloads.open", "notifications", "tabGroups", "userScripts",
        "contentSettings", "privacy", "proxy", "fontSettings", "system.cpu", "system.memory", "system.storage",
        "system.display", "power", "idle", "tts", "ttsEngine",
        "bookmarks", "history", "topSites", "sessions", "browsingData", "search", "pageCapture"
    ]

    /// The required ones a manifest declares. The stand-ins are MV3-only; `debugger` was always listed.
    nonisolated static func vaneProvided(by manifest: [String: Any]) -> Set<String> {
        let required = Set(manifest["permissions"] as? [String] ?? []).intersection(vaneProvided)
        return manifest["manifest_version"] as? Int == 3 ? required : required.intersection([ExtensionDebuggerAPI.permission])
    }

    @MainActor package init(_ ext: WKWebExtension) {
        permissions = Set(ext.requestedPermissions.map(\.rawValue)).union(Self.vaneProvided(by: ext.manifest))
        sites = Set(ext.requestedPermissionMatchPatterns.union(ext.allRequestedMatchPatterns).map(\.string))
    }

    package init(permissions: Set<String>, sites: Set<String>) {
        self.permissions = permissions
        self.sites = sites
    }

    /// Permissions Vane answered before the review named them (main before the Chrome API
    /// bundle). An extension already using them gains nothing new, so they need no second review.
    nonisolated static let answeredBeforeReview: Set<String> = ["downloads", "downloads.open", "notifications", "tabGroups", "idle"]

    /// `previous` as if it had named what Vane already answered for the accepted manifest's
    /// `declared` permissions. Only those: an update that newly asks for one is still reviewed.
    static func grandfathered(_ previous: Self?, declared: Set<String>) -> Self? {
        previous.map { Self(permissions: $0.permissions.union(declared.intersection(answeredBeforeReview)), sites: $0.sites) }
    }

    func additions(over previous: Self) -> Self {
        Self(permissions: permissions.subtracting(previous.permissions),
             sites: sites.subtracting(previous.sites))
    }

    package var isEmpty: Bool { permissions.isEmpty && sites.isEmpty }

    /// The access as review rows, one section for capabilities and one for websites.
    func sections(capabilities: String = "Capabilities", websites: String = "Website access") -> [ExtensionReviewSection] {
        let none = [ExtensionReviewRow(title: "None requested", muted: true)]
        let capabilityRows = permissions.sorted().map(Self.row)
        let siteRows = sites.sorted().map {
            $0 == "<all_urls>" || $0 == "*://*/*" ? ExtensionReviewRow(symbol: "globe", title: "All websites", detail: $0)
                : $0.lowercased().hasPrefix("file:") ? ExtensionReviewRow(symbol: "folder", title: "Files you open on this Mac", detail: $0)
                : ExtensionReviewRow(symbol: "link", title: $0)
        }
        return [ExtensionReviewSection(title: capabilities, rows: capabilityRows.isEmpty ? none : capabilityRows),
                ExtensionReviewSection(title: websites, rows: siteRows.isEmpty ? none : siteRows)]
    }

    /// A capability's row: its plain phrase, and the manifest name when the phrase differs.
    static func row(_ permission: String) -> ExtensionReviewRow {
        let phrase = phrase(permission)
        return ExtensionReviewRow(symbol: symbol(permission), title: phrase, detail: phrase == permission ? nil : permission)
    }

    static func symbol(_ permission: String) -> String? {
        switch permission {
        case "activeTab": "cursorarrow.click"
        case "alarms": "alarm"
        case "clipboardWrite": "doc.on.clipboard"
        case "contentSettings": "switch.2"
        case "contextMenus", "menus": "contextualmenu.and.cursorarrow"
        case "bookmarks": "bookmark"
        case "browsingData": "trash"
        case "debugger": "ladybug"
        case "downloads": "arrow.down.circle"
        case "downloads.open": "arrow.up.forward.app"
        case "fontSettings": "textformat"
        case "history": "clock.arrow.circlepath"
        case "idle": "moon.zzz"
        case "notifications": "bell"
        case "pageCapture": "doc.richtext"
        case "power": "bolt"
        case "search": "magnifyingglass"
        case "sessions": "clock"
        case "system.cpu": "cpu"
        case "system.display": "display"
        case "system.memory": "memorychip"
        case "system.storage": "externaldrive.connected.to.line.below"
        case "tabGroups": "folder"
        case "topSites": "star"
        case "tts": "speaker.wave.2"
        case "userScripts": "curlybraces"
        case "management": "puzzlepiece.extension"
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess": "hand.raised"
        case "declarativeNetRequestFeedback": "list.bullet.rectangle"
        case "nativeMessaging": "app.connected.to.app.below.fill"
        case "privacy": "lock.shield"
        case "proxy": "point.3.connected.trianglepath.dotted"
        case "scripting": "chevron.left.forwardslash.chevron.right"
        case "storage": "internaldrive"
        case "tabs": "square.on.square"
        case "ttsEngine": "waveform"
        case "unlimitedStorage": "externaldrive"
        case "webNavigation": "arrow.triangle.turn.up.right.circle"
        case "webRequest": "network"
        default: nil
        }
    }

    package static func phrase(_ permission: String) -> String {
        switch permission {
        case "activeTab": "Access the active page when you use the extension"
        case "alarms": "Schedule extension tasks"
        case "clipboardWrite": "Write to your clipboard"
        case "contentSettings": "Decide which sites may use your camera, microphone, location, notifications and pop-ups"
        case "contextMenus", "menus": "Add items to page and tab menus"
        case "cookies": "Read and change website cookies"
        case "debugger": "Control pages you allow it on: read them, click, type and take screenshots"
        case "bookmarks": "Read and change your bookmarks"
        case "browsingData": "Clear your browsing history, cookies and other website data"
        case "downloads": "Manage your downloads"
        case "downloads.open": "Open downloaded files"
        case "fontSettings": "Change your font settings"
        case "history": "Read and change your browsing history"
        case "idle": "Detect when you are away from your Mac"
        case "pageCapture": "Save pages you allow as files"
        case "power": "Keep your Mac or display awake"
        case "search": "Search with your default search engine"
        case "sessions": "See and reopen tabs you recently closed"
        case "system.cpu": "Read processor information"
        case "system.display": "Read display information"
        case "system.memory": "Read memory information"
        case "system.storage": "Read storage device information"
        case "topSites": "Read the websites you visit most"
        case "tts": "Speak text aloud"
        case "userScripts": "Run its own scripts on websites, once you allow user scripts"
        case "management": "See, turn off and remove your other extensions"
        case "notifications": "Show notifications"
        case "tabGroups": "View and manage your tab groups"
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess": "Block or modify website requests"
        case "declarativeNetRequestFeedback": "Read information about filtered website requests"
        case "nativeMessaging": "Exchange messages with native apps"
        case "privacy": "Change your privacy settings"
        case "proxy": "Send your browsing through a proxy server, which can read and change it"
        case "scripting": "Run scripts on websites you allow"
        case "storage": "Store extension data locally"
        case "tabs": "Read tab titles and URLs"
        case "ttsEngine": "Read all text spoken with synthesized speech"
        case "unlimitedStorage": "Store extension data without the normal quota"
        case "webNavigation": "Observe browser navigation"
        case "webRequest": "Observe website requests"
        default: permission
        }
    }
}

@MainActor package enum ExtensionConsent {
    package nonisolated static let baseKey = "extensionConsent.v1"

    package struct NativeMessagingErrorReview { let name: String }

    static func makeNativeMessagingErrorPrompt(_ review: NativeMessagingErrorReview) -> StyledAlert {
        let alert = StyledAlert()
        alert.symbol = "app.connected.to.app.below.fill"
        alert.messageText = "Enable error-only desktop compatibility for “\(review.name)”?"
        alert.informativeText = "The extension can receive errors when it requests desktop integration. Vane will not connect to desktop apps. Desktop-dependent features remain unavailable."
        alert.addButton(withTitle: "Enable Error-Only Mode")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }

    static func askNativeMessagingErrors(_ review: NativeMessagingErrorReview) -> Bool {
        makeNativeMessagingErrorPrompt(review).runModal() == .alertFirstButtonReturn
    }

    package struct Review {
        let name: String
        let requested: ExtensionAccess
        let previous: ExtensionAccess?
        let installing: Bool
        var limitations: [String] = []
        var newlySupportedCapabilities: Set<String> = []
        var updating = false
        var currentVersion: String? = nil
        var candidateVersion: String? = nil
        var verifiedSigner: String? = nil

        var needsApproval: Bool {
            installing || updating || !newlySupportedCapabilities.isEmpty || previous.map { !requested.additions(over: $0).isEmpty } ?? true
        }

        /// A capability Vane or WebKit lacks can break the extension's core features (issue #746).
        /// A saved line for a capability Vane has since gained support for is stale, not missing.
        var hasUnsupportedCapabilities: Bool { limitations.contains(where: isUnsupported) }

        func isUnsupported(_ limitation: String) -> Bool {
            ExtensionDiagnostics.isUnsupported(limitation)
                && !newlySupportedCapabilities.contains(String(limitation.prefix { $0 != ":" }))
        }
    }

    static func saved(for folder: URL, profileID: UUID,
                      in defaults: UserDefaults = .vane) -> ExtensionAccess? {
        let records = defaults.dictionary(forKey: ProfileManager.defaultsKey(baseKey, profileID))
        guard let data = records?[folder.resolvingSymlinksInPath().path] as? Data else { return nil }
        return try? JSONDecoder().decode(ExtensionAccess.self, from: data)
    }

    static func save(_ access: ExtensionAccess, for folder: URL, profileID: UUID,
                     in defaults: UserDefaults = .vane) throws {
        let data = try JSONEncoder().encode(access)
        let key = ProfileManager.defaultsKey(baseKey, profileID)
        var records = defaults.dictionary(forKey: key) ?? [:]
        records[folder.resolvingSymlinksInPath().path] = data
        defaults.set(records, forKey: key)
    }

    package static func remove(for folder: URL, profileID: UUID, in defaults: UserDefaults = .vane) {
        let key = ProfileManager.defaultsKey(baseKey, profileID)
        var records = defaults.dictionary(forKey: key) ?? [:]
        records.removeValue(forKey: folder.resolvingSymlinksInPath().path)
        if records.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(records, forKey: key) }
    }

    static let unsupportedWarning = "Some features of this extension may not work in Vane: it uses features Vane doesn’t support. See Compatibility limitations below."

    /// The orange note above the review list, once however many capabilities are missing.
    static func warning(for review: Review) -> String? {
        review.hasUnsupportedCapabilities ? unsupportedWarning : nil
    }

    /// Everything the review lists, in order, as plain rows (tests read these).
    static func sections(for review: Review) -> [ExtensionReviewSection] {
        var sections: [ExtensionReviewSection] = []
        if !review.newlySupportedCapabilities.isEmpty {
            sections.append(.init(title: "Newly available capabilities",
                                  note: "Vane previously marked these capabilities unavailable. Approving lets this version use them.",
                                  rows: review.newlySupportedCapabilities.sorted().map(ExtensionAccess.row)))
        }
        if review.updating {
            sections.append(.init(title: "Update",
                                  note: "Vane will replace its accepted copy. Source-folder edits apply only after a reviewed update. A disabled extension stays disabled.",
                                  rows: [.init(symbol: "arrow.up.circle", title: "Version " + (review.currentVersion ?? "Unknown")
                                               + " → " + (review.candidateVersion ?? "Unknown"))]))
        }
        if let previous = review.previous, !review.requested.additions(over: previous).isEmpty {
            sections += review.requested.additions(over: previous).sections(capabilities: "New capabilities", websites: "New website access")
            sections += review.requested.sections(capabilities: "All requested capabilities", websites: "All requested website access")
        } else {
            sections += review.requested.sections()
        }
        if !review.limitations.isEmpty {
            sections.append(.init(title: "Compatibility limitations", rows: review.limitations.map { line in
                let unsupported = review.isUnsupported(line)
                let parts = line.split(separator: ":", maxSplits: 1)
                let detail = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
                return ExtensionReviewRow(symbol: unsupported ? "exclamationmark.triangle.fill" : "minus.circle",
                                          title: parts.count > 1 ? String(parts[0]) : line, detail: detail, warning: unsupported)
            }, warning: review.hasUnsupportedCapabilities))
        }
        return sections
    }

    static func makePrompt(_ review: Review) -> StyledAlert {
        let alert = StyledAlert()
        alert.symbol = "puzzlepiece.extension"
        alert.width = 420
        alert.messageText = review.installing ? "Install “\(review.name)”?"
            : !review.newlySupportedCapabilities.isEmpty ? "Review new support for “\(review.name)”"
            : review.updating ? "Update “\(review.name)”?"
            : review.previous == nil ? "Review access for “\(review.name)”"
            : "“\(review.name)” wants more access"
        alert.informativeText = "Website access can let it read and change data on those pages. "
            + (review.installing ? "Cancel leaves it uninstalled."
               : "Don’t Allow keeps the previously accepted version, if available. No new access is granted.")
        if let signer = review.verifiedSigner {
            alert.informativeText = signer + "\n\n" + alert.informativeText
        }
        alert.accessory = AnyView(ExtensionReviewList(warning: warning(for: review), sections: sections(for: review)))
        alert.addButton(withTitle: review.installing ? "Install Extension" : review.updating ? "Update Extension" : "Allow and Enable").keyEquivalent = ""
        // A button holds one key equivalent: Escape denies, as macOS cancel buttons do.
        // Nothing answers Return, so the key can never grant access.
        alert.addButton(withTitle: review.installing ? "Cancel" : "Don’t Allow").keyEquivalent = "\u{1b}"
        return alert
    }

    package static func ask(_ review: Review) -> Bool {
        makePrompt(review).runModal() == .alertFirstButtonReturn
    }
}

struct ExtensionReviewRow: Equatable, Sendable {
    /// An SF Symbol; nil draws a dot.
    var symbol: String? = nil
    var title: String
    /// The manifest name or the reason, under the title.
    var detail: String? = nil
    /// An unsupported capability: drawn in orange.
    var warning = false
    /// "None requested".
    var muted = false
}

struct ExtensionReviewSection: Equatable, Sendable {
    var title: String
    var note: String? = nil
    var rows: [ExtensionReviewRow]
    var warning = false
}

/// The review's access and limitations as sectioned rows, scrolling past 260 points.
struct ExtensionReviewList: View {
    let warning: String?
    let sections: [ExtensionReviewSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let warning {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                    Text(warning).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(.orange.opacity(0.12), in: .rect(cornerRadius: 6))
            }
            StyledAlertScroll(maxHeight: 260) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                        VStack(alignment: .leading, spacing: 4) {
                            StyledAlertHeading(title: section.title, warning: section.warning)
                            if let note = section.note {
                                Text(note)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            VStack(spacing: 2) {
                                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                                    Self.row(row)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func row(_ row: ExtensionReviewRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if let symbol = row.symbol { Image(systemName: symbol) } else { Text("•") }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(row.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary.opacity(0.6)))
            .frame(width: 16)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.system(size: 13))
                    .foregroundStyle(row.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                if let detail = row.detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .styledAlertRow(warning: row.warning)
        .accessibilityElement(children: .combine)
    }
}
