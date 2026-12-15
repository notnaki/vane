import Combine
import Foundation
import NaturalLanguage
import SwiftUI
import Translation
import WebKit
import VaneCore

/// Translate Page: the page's own text nodes rewritten in place by Apple's on-device
/// Translation framework, and put back by Show Original.
///
/// Only `Text.data` is ever written — no element is added, removed or restyled, and form
/// fields, code and anything marked `translate="no"` are skipped — so layout and inputs
/// are the page's own. The only thing persisted is the per-profile "Never translate this
/// site" list, and a private window neither offers nor writes it.
/// ponytail: text the page adds after the walk stays as it came (a long feed keeps its new
/// items in the original language) — upgrade path is a MutationObserver feeding the same
/// batches.
@MainActor package final class PageTranslation: ObservableObject, PageTranslating {
    package static let shared = PageTranslation()
    /// Tabs showing a translation, each with the job filling it in. Cleared when a new
    /// document commits (`forget`), so a link that turns into a download leaves it alone.
    @Published package var tabs: [UUID: UUID] = [:]
    /// "Translate this page?", per tab, until answered, five minutes pass, or the tab
    /// commits another document.
    @Published package var offers: [UUID: Offer] = [:] {
        didSet {
            for (tab, offer) in offers where oldValue[tab] != offer {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(300))
                    if self?.offers[tab] == offer { self?.offers[tab] = nil }
                }
            }
        }
    }
    /// Per tab, the site (`site(_:)`) the user last answered while in it: true after
    /// Translate, so later pages there translate themselves, false after Not now or Show
    /// Original, so they are not offered again. Dropped on a new site and on release.
    package var answered: [UUID: (site: String, translate: Bool)] = [:]
    /// The window whose `.translationTask` should run, and what it runs with. A
    /// configuration per window, so the one being asked is the one that shows the download
    /// sheet when a language is not installed yet.
    @Published package var configs: [ObjectIdentifier: TranslationSession.Configuration] = [:]
    package var pending: [ObjectIdentifier: Job] = [:]
    /// The job each window's session last began, so one it stopped for a newer job reads
    /// as cancelled even when the restart ended it with an error instead.
    package var running: [ObjectIdentifier: UUID] = [:]
    /// Tabs whose page is being collected: a second Translate meanwhile is ignored, so it
    /// cannot replace the node list the first one's texts are indexed against.
    package var collecting: Set<UUID> = []
    private var storesObservation: AnyCancellable?

    private init() {
        // A closed window's session, job and configuration go with it.
        storesObservation = TabStore.storesChanged.sink { [weak self] in
            guard let self else { return }
            let live = Set(TabStore.all.map(ObjectIdentifier.init))
            if configs.keys.contains(where: { !live.contains($0) }) { configs = configs.filter { live.contains($0.key) } }
            pending = pending.filter { live.contains($0.key) }
            running = running.filter { live.contains($0.key) }
        }
    }

    /// `id` also tags the page's collected node list, so a batch only lands on the list
    /// its texts came from.
    package struct Job: Sendable {
        package let tab: Tab; package let id: UUID; package let texts: [String]
        package init(tab: Tab, id: UUID, texts: [String]) { self.tab = tab; self.id = id; self.texts = texts }
    }
    package struct Offer: Equatable {
        package let id = UUID(); package let host: String; package let language: String
        package init(host: String, language: String) { self.host = host; self.language = language }
    }

    package static func isOn(_ tab: Tab?) -> Bool { tab.map { shared.tabs[$0.id] != nil } ?? false }
    static func title(for tab: Tab?) -> String { isOn(tab) ? "Show Original" : "Translate Page" }
    /// On main-frame commit and on release: the new document is untranslated and unoffered.
    /// Release also forgets the site answered in the tab.
    static func forget(tab: Tab, released: Bool = false) {
        if shared.tabs[tab.id] != nil { shared.tabs[tab.id] = nil }
        if shared.offers[tab.id] != nil { shared.offers[tab.id] = nil }
        shared.pending = shared.pending.filter { $0.value.tab !== tab }
        if released { shared.answered[tab.id] = nil }
    }

    /// The window showing `tab`, for callers (Site Controls) that are not that window.
    static func store(of tab: Tab) -> TabStore? {
        let window = tab.existingWeb?.window
        return TabStore.all.first { $0.window != nil && $0.window === window && $0.everyTab.contains { $0 === tab } }
    }

    package static func site(of tab: Tab) -> String? { tab.existingWeb?.url?.host().map(site) }

    /// `automatic` is a later page of a site the user chose to translate: it never toasts
    /// "nothing to translate" or "already in", and offers instead of taking a window's
    /// session from another tab. The work is VaneTranslation's (`TranslationHooks`).
    static func toggle(_ tab: Tab?, in store: TabStore? = Windows.current, automatic: Bool = false) {
        TranslationHooks.toggle(tab, store, automatic)
    /// session from another tab.
    package static func toggle(_ tab: Tab?, in store: TabStore? = Windows.current, automatic: Bool = false) {
        guard let tab, tab.easelID == nil, let web = tab.existingWeb else { return }
        shared.offers[tab.id] = nil
        if isOn(tab) {
            shared.tabs[tab.id] = nil
            if let s = site(of: tab) { shared.answered[tab.id] = (s, false) }
            web.evaluateJavaScript(restoreJS, in: nil, in: world) { _ in }
            SiteChanges.shared.bump()
            return
        }
        guard let store, !shared.collecting.contains(tab.id),
              !shared.pending.values.contains(where: { $0.tab === tab }) else { return }
        let generation = tab.readingDocumentGeneration
        let id = UUID()
        shared.collecting.insert(tab.id)
        Task {
            defer { shared.collecting.remove(tab.id) }
            let result = try? await web.callAsyncJavaScript(collectJS, arguments: ["id": id.uuidString],
                                                            contentWorld: world) as? [String: Any]
            // A download or a 204 that began meanwhile is not "nothing to translate".
            guard tab.readingDocumentGeneration == generation else { return }
            guard let result, let texts = result["texts"] as? [String], !texts.isEmpty else {
                if !automatic { Toasts.show("Nothing on this page to translate", in: store) }
                return
            }
            let target = preferredLanguage()
            let source = sourceLanguage(lang: result["lang"] as? String, sample: texts)
            if let source, sameLanguage(source, target) {
                if !automatic { Toasts.show("This page is already in \(name(of: target))", in: store) }
                return
            }
            if let source, await LanguageAvailability().status(from: source, to: target) == .unsupported {
                if !automatic { Toasts.show("Translation from \(name(of: source)) isn't available", in: store) }
                return
            }
            // The awaits above can outlast a navigation; a job for the old text must not land.
            guard tab.readingDocumentGeneration == generation else { return }
            let window = ObjectIdentifier(store)
            if automatic, busy(window, besides: tab) {
                if let source, let host = web.url?.host() {
                    shared.offers[tab.id] = Offer(host: host, language: name(of: source))
                }
                return
            }
            // A job still running in this window is cancelled by the new configuration
            // below; `stopped` puts its page back and says so.
            shared.pending[window] = Job(tab: tab, id: id, texts: texts)
            if let s = site(of: tab) { shared.answered[tab.id] = (s, true) }
            let config = TranslationSession.Configuration(source: source, target: target)
            // An equal configuration would not restart the task; invalidating it does.
            if shared.configs[window] == config { shared.configs[window]?.invalidate() }
            else { shared.configs[window] = config }
        }
    }

    /// Runs inside `.translationTask` for `window`; VaneTranslation sends batches back to
    /// the page as they come.
    fileprivate nonisolated static func run(_ session: TranslationSession, window: ObjectIdentifier) async {
        await TranslationHooks.run(session, window)
    }

    // MARK: - The offer

    /// After a page finishes loading: maybe offer to translate it (VaneTranslation).
    static func offer(_ tab: Tab) { TranslationHooks.offer(tab) }

    package enum Answer { case translate, notNow, never }

    static func answer(_ offer: Offer, _ answer: Answer, tab: Tab, in store: TabStore?) {
        TranslationHooks.answer(offer, answer, tab, store)
    }

    // MARK: - Never translate this site

    private static func neverKey(_ profileID: UUID) -> String {
        ProfileManager.defaultsKey("translateNever", profileID)
    }

    /// Sites, without `www.`; one entry covers its subdomains, as `google.com` in Arc's did.
    package static func neverTranslated(profileID: UUID) -> [String] {
        UserDefaults.vane.stringArray(forKey: neverKey(profileID)) ?? []
    }

    package nonisolated static func site(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    package nonisolated static func neverListed(_ host: String, in list: [String]) -> Bool {
        let h = site(host)
        return list.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// Off from the offer's Never; back on from Site Controls' "Offer to Translate", which
    /// also clears any parent entry covering the host. Never writes for a private tab.
    package static func setOffers(_ on: Bool, host: String, tab: Tab) {
        guard !tab.isPrivate else { return }
        setOffers(on, host: host, profileID: tab.profileID)
    }

    private static func setOffers(_ on: Bool, host: String, profileID: UUID) {
        var list = neverTranslated(profileID: profileID)
        if on { list.removeAll { neverListed(host, in: [$0]) } }
        else if !neverListed(host, in: list) { list.append(site(host)) }
        if list.isEmpty { UserDefaults.vane.removeObject(forKey: neverKey(profileID)) }
        else { UserDefaults.vane.set(list.sorted(), forKey: neverKey(profileID)) }
        SiteChanges.shared.bump()
    }
}

/// Hosts the Translation framework's session for one window. The framework only hands out
/// a session that can download a missing language from inside a SwiftUI view, and this is
/// that view's modifier.
struct PageTranslationHost: ViewModifier {
    let store: TabStore
    @ObservedObject private var translation = PageTranslation.shared

    func body(content: Content) -> some View {
        let window = ObjectIdentifier(store)
        content.translationTask(translation.configs[window], action: Self.action(window))
    }

    /// Built outside the view's main-actor body, so the session stays off the main actor.
    private nonisolated static func action(_ window: ObjectIdentifier) -> (TranslationSession) async -> Void {
        { session in await PageTranslation.run(session, window: window) }
    }
}

/// "Translate this page?" under the address pill, where the password offer goes, and
/// mounted beside it whether or not there is an offer — the card decides for itself.
struct TranslateOffer: View {
    let tab: Tab
    let store: TabStore
    @ObservedObject private var translation = PageTranslation.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        let offer = translation.offers[tab.id]
        Group {
            if let offer { card(offer).id(offer.id).transition(reduced ? .identity
                : .opacity.combined(with: .scale(scale: Look.appearScale, anchor: .topTrailing))) }
        }
        .animation(reduced ? nil : Look.appear, value: offer?.id)
    }

    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    private func card(_ offer: PageTranslation.Offer) -> some View {
        let answer = { (a: PageTranslation.Answer) in PageTranslation.answer(offer, a, tab: tab, in: store) }
        let title = "Translate this page?"
        return VStack(alignment: .leading, spacing: Look.cardInset) {
            HStack(spacing: Look.inset) {
                Image(systemName: "translate").font(Look.glyph).foregroundStyle(Look.inkSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(Look.heading).foregroundStyle(Look.inkPrimary)
                    Text("From \(offer.language), on this Mac").font(Look.caption).foregroundStyle(Look.inkSecondary)
                }
                Spacer(minLength: 0)
                Button { answer(.notNow) } label: {
                    Image(systemName: "xmark").font(Look.glyph)
                        .frame(width: Look.control, height: Look.control).contentShape(.rect)
                }
                .buttonStyle(.plain).foregroundStyle(Look.inkTertiary)
                .help("Not now").accessibilityLabel("Not now")
            }
            HStack(spacing: Look.inset) {
                Spacer(minLength: 0)
                Button("Never Translate This Site") { answer(.never) }.buttonStyle(.bordered)
                    .accessibilityLabel("Never translate \(PageTranslation.site(offer.host))")
                Button("Translate") { answer(.translate) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding(Look.cardInset)
        .frame(maxWidth: Look.offerWidth, alignment: .leading)
        .background(Look.panelFill, in: .rect(cornerRadius: Look.pillRadius))
        .hairline(radius: Look.pillRadius)
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .onAppear { axAnnounce(title) }
    }
}
