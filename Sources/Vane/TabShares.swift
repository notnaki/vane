// How `vane` reaches tab sharing in VaneMedia; see docs/agents/modules.md.
import AppKit
import SwiftUI
import WebKit

/// Tab sharing (Chrome's "Share this tab" for `getDisplayMedia`): which tabs are being
/// shared, with whom, and the controls for them. The capture itself — the page scripts,
/// the picker, the video and audio pipes — is `TabShareService` in VaneMedia; this is the
/// part the page card, the sidebar and the suspension rules have to read, so it lives here.
@MainActor package final class TabShares: ObservableObject {
    package static let shared = TabShares()

    /// One `getDisplayMedia` call answered with a tab.
    package final class Session: Identifiable {
        package let id = UUID()
        /// The tab being shown to the site. "Share this tab instead" changes it, and the
        /// site's track carries on, as in Chrome.
        package fileprivate(set) weak var source: Tab?
        /// The tab whose page asked, and holds the track.
        package private(set) weak var requester: Tab?
        /// The requester's host, as the bar names it.
        package let site: String
        package let audio: Bool
        package init(source: Tab, requester: Tab, site: String, audio: Bool) {
            self.source = source; self.requester = requester; self.site = site; self.audio = audio
        }
    }

    @Published package private(set) var sessions: [Session] = []
    /// Bars the user put away with Hide, per session and tab.
    @Published private var hidden: Set<String> = []

    /// Set by `TabShareService.install()`.
    package static var stop: (Session) -> Void = { _ in }
    package static var shareInstead: (Session, Tab) -> Void = { _, _ in }

    package func add(_ session: Session) {
        sessions.append(session)
        session.source?.existingWeb.map(WebHost.refreshConcealment)
    }

    package func remove(_ session: Session) {
        guard sessions.contains(where: { $0 === session }) else { return }
        sessions.removeAll { $0 === session }
        hidden = hidden.filter { !$0.hasPrefix(session.id.uuidString) }
        session.source?.existingWeb.map(WebHost.refreshConcealment)
    }

    /// Point a live session at another tab. The old page goes back to being an ordinary
    /// hidden page; the new one keeps drawing while it is out of sight.
    package func retarget(_ session: Session, to tab: Tab) {
        let old = session.source?.existingWeb
        objectWillChange.send()
        session.source = tab
        old.map(WebHost.refreshConcealment)
        tab.existingWeb.map(WebHost.refreshConcealment)
    }

    /// Being shared or holding a share: never suspended, and kept in the window.
    package func busy(_ tabID: UUID) -> Bool {
        sessions.contains { $0.source?.id == tabID || $0.requester?.id == tabID }
    }

    package func sharing(_ tabID: UUID) -> Session? {
        sessions.last { $0.source?.id == tabID }
    }

    /// Whether this page must keep drawing while it is out of sight. An `isHidden` page
    /// stops painting (WebKit treats it as not visible, measured), so a shared tab in the
    /// background is concealed instead: see `WebHost.conceal`.
    package func paints(_ web: WKWebView) -> Bool {
        sessions.contains { $0.source?.existingWeb === web }
    }

    fileprivate func isHidden(_ session: Session, on tab: UUID) -> Bool {
        hidden.contains("\(session.id.uuidString)/\(tab.uuidString)")
    }

    fileprivate func hide(_ session: Session, on tab: UUID) {
        hidden.insert("\(session.id.uuidString)/\(tab.uuidString)")
    }
}

/// Filled by `TabShareService.install()`. Page loads, tab lifecycle and user actions only.
@MainActor package enum TabShareHooks {
    /// Adds the page scripts to a new web view configuration.
    package static var install: (WKUserContentController) -> Void = { _ in }
    /// Points the bridges at `web` for this tab.
    package static var attach: (Tab, WKWebView) -> Void = { _, _ in }
    /// The tab's document is gone: a commit, a suspension or a close.
    package static var documentEnded: (Tab) -> Void = { _ in }
    /// The tab let go of its page: a suspension or a close.
    package static var released: (Tab) -> Void = { _ in }
}

extension WKWebView {
    /// Out of the user's sight: hidden, or concealed because it is being shared (see
    /// `WebHost.conceal`). Every "is this page on screen" question in Vane asks this rather
    /// than `isHiddenOrHasHiddenAncestor`, so a shared background page cannot put up a
    /// dialog, a chooser or a sheet over the tab you are actually looking at.
    package var isOutOfSight: Bool {
        isHiddenOrHasHiddenAncestor || (self as? LinkContextWebView)?.concealed == true
    }
}

// MARK: - Concealment

extension WebHost {
    /// Put a page out of sight. Normally that is `isHidden`; a page being shared instead
    /// stays unhidden at zero alpha and refuses the pointer, the keyboard and VoiceOver
    /// (`LinkContextWebView.concealed`). Measured on macOS 27: a hidden web view, or one in
    /// an ordered-out window, stops rendering altogether, while one at zero alpha under the
    /// page on screen keeps its full frame rate.
    static func conceal(_ page: WKWebView) {
        let paints = TabShares.shared.paints(page)
        (page as? LinkContextWebView)?.concealed = paints
        page.alphaValue = paints ? 0 : 1
        page.isHidden = !paints
    }

    /// Put a page on screen.
    static func reveal(_ page: WKWebView) {
        (page as? LinkContextWebView)?.concealed = false
        page.alphaValue = 1
        page.isHidden = false
    }

    /// A share started or stopped: bring the page's concealment up to date wherever it is.
    /// A page in no host at all is `OffscreenPages`' to mount.
    static func refreshConcealment(_ page: WKWebView) {
        guard let host = page.superview as? WebHost else { return }
        if host.offscreen { host.applyOffscreen() }
        else if host.web !== page { conceal(page) }
    }
}

// MARK: - The bar

/// Chrome's sharing bar, as a pill at the foot of the page like the debugger's: on the
/// shared tab "Sharing this tab to …", on the tab that asked "Sharing … with this tab", and
/// on every other tab "Share this tab instead". One per pane in a split.
struct TabShareBar: View {
    @ObservedObject var shares = TabShares.shared
    let tab: Tab
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Only tabs the share could have picked from: the same profile, private with private.
    private var session: TabShares.Session? {
        shares.sessions.last {
            $0.requester?.profileID == tab.profileID && $0.requester?.isPrivate == tab.isPrivate
                && $0.source != nil && !shares.isHidden($0, on: tab.id)
        }
    }

    var body: some View {
        let session = self.session
        ZStack {
            if let session, let source = session.source {
                let isSource = source === tab
                let isRequester = session.requester === tab
                HStack(spacing: Look.pillGlyphGap) {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(Look.caption).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(isSource ? "Sharing this tab to \(session.site)"
                         : isRequester ? "Sharing “\(source.title)” with this tab"
                         : "Sharing “\(source.title)” to \(session.site)")
                        .font(Look.caption).lineLimit(1).truncationMode(.middle)
                    if !isSource && !isRequester {
                        pillButton("Share this tab instead", help: "Show this tab to \(session.site) instead") {
                            TabShares.shareInstead(session, tab)
                        }
                    }
                    pillButton("Stop sharing", help: "Stop sharing with \(session.site)", strong: true) {
                        TabShares.stop(session)
                    }
                    pillButton("Hide", help: "Hide this bar") { shares.hide(session, on: tab.id) }
                }
                .padding(.leading, Look.rowInset).padding(.trailing, 5).padding(.vertical, 5)
                .background(Look.panelFill, in: .capsule)
                .overlay { Capsule().strokeBorder(Color(nsColor: .separatorColor)) }
                .padding(.bottom, Look.inset).padding(.horizontal, Look.inset)
                .accessibilityElement(children: .contain)
                .id(session.id)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session?.id)
    }

    private func pillButton(_ title: String, help: String, strong: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain).font(Look.caption.weight(strong ? .semibold : .regular))
            .padding(.horizontal, Look.pillGlyphGap).padding(.vertical, 3)
            .background(Color.primary.opacity(strong ? 0.1 : 0.05), in: .capsule)
            .contentShape(.capsule)
            .fixedSize()
            .help(help)
    }
}

/// The sidebar's word for it: a glyph on the row of a tab being shared, beside the speaker.
struct TabShareRowGlyph: View {
    @ObservedObject var shares = TabShares.shared
    /// A split's row speaks for every pane in it.
    let tabs: [Tab.ID]
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let session = tabs.lazy.compactMap { shares.sharing($0) }.first
        ZStack {
            if let session {
                Image(systemName: "rectangle.inset.filled.and.person.filled")
                    .font(Look.rowGlyph)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: Look.rowTarget, height: Look.rowTarget)
                    .vaneTooltip("Sharing this tab to \(session.site)")
                    .accessibilityLabel("Shared with \(session.site)")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session?.id)
    }
}
