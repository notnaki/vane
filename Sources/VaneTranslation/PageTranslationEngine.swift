import Foundation
import NaturalLanguage
import SwiftUI
import Translation
import WebKit
import VaneCore
import vane

/// Translate Page's engine: collecting the page's text, running the Translation session,
/// writing batches back, and the offer. `PageTranslation`'s state and the views that read
/// it (the offer card, the session host) stay in vane, which calls this through
/// `TranslationHooks`.
@MainActor extension PageTranslation {
    /// `automatic` is a later page of a site the user chose to translate: it never toasts
    /// "nothing to translate" or "already in", and offers instead of taking a window's
    /// session from another tab.
    static func toggleTranslation(_ tab: Tab?, in store: TabStore?, automatic: Bool = false) {
        guard let tab, tab.easelID == nil, let web = tab.existingWeb else { return }
        shared.offers[tab.id] = nil
        if isOn(tab) {
            shared.tabs[tab.id] = nil
            if let s = site(of: tab) { shared.answered[tab.id] = (s, false) }
            // An article Reader took from the translated page (it says so, `Reader.enter`) has no
            // original of its own: Reader reads the page again once that has its text back.
            web.evaluateJavaScript(restoreJS + "\ndocument.body?.translate === false", in: nil, in: world) { [weak tab] result in
                guard let tab, (try? result.get()) as? Bool == true, Reader.isOn(tab), !isOn(tab) else { return }
                Reader.exit(tab)
                Reader.toggle(tab)
            }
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
                if !automatic { Toasts.show("Nothing to translate", kind: .info, in: store) }
                return
            }
            let target = preferredLanguage()
            let source = sourceLanguage(lang: result["lang"] as? String, sample: texts)
            if let source, sameLanguage(source, target) {
                if !automatic { Toasts.show("This page is already in \(name(of: target))", kind: .info, in: store) }
                return
            }
            if let source, await LanguageAvailability().status(from: source, to: target) == .unsupported {
                if !automatic { Toasts.show("Translation from \(name(of: source)) isn't available", kind: .error, in: store) }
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

    /// Another tab's job is waiting for, or running in, the window's one session.
    private static func busy(_ window: ObjectIdentifier, besides tab: Tab) -> Bool {
        if let job = shared.pending[window], job.tab !== tab { return true }
        guard let id = shared.running[window] else { return false }
        return shared.tabs.contains { $0.key != tab.id && $0.value == id }
    }

    /// Runs inside `.translationTask` for `window`; `translate` sends batches back to the
    /// page as they come.
    nonisolated static func runSession(_ session: TranslationSession, window: ObjectIdentifier) async {
        guard let job = await begin(window) else { return }
        do {
            try await translate(job.texts, in: session) { await apply($0, job) }
        } catch {
            await stopped(job, window: window, cancelled: Task.isCancelled)
        }
        await finished(job, window: window)
        // A feed goes on, a menu opens: what the page adds is translated as it comes, for as
        // long as the page stays translated.
        // ponytail: a window has one session, so this ends when another of its tabs translates;
        // a queue feeding the one session from every translated tab if that is ever missed.
        while let more = await added(job) {
            do { try await translate(more.texts, from: more.first, in: session) { await apply($0, job) } }
            catch { return }
        }
    }

    private static func added(_ job: Job) async -> (first: Int, texts: [String])? {
        guard shared.tabs[job.tab.id] == job.id, let web = job.tab.existingWeb else { return nil }
        return await added(to: web, id: job.id) {
            shared.tabs[job.tab.id] == job.id
                ? !web.isOutOfSight && web.window?.occlusionState.contains(.visible) == true : nil
        }
    }

    /// The session is free again; a translation left on screen does not keep it busy.
    private static func finished(_ job: Job, window: ObjectIdentifier) {
        if shared.running[window] == job.id { shared.running[window] = nil }
    }

    /// `forget` drops a job whose document was replaced before it began.
    private static func begin(_ window: ObjectIdentifier) -> Job? {
        guard let job = shared.pending.removeValue(forKey: window), job.tab.existingWeb != nil else { return nil }
        shared.tabs[job.tab.id] = job.id
        shared.offers[job.tab.id] = nil
        shared.running[window] = job.id
        SiteChanges.shared.bump()
        return job
    }

    /// False once a new document committed, Show Original was pressed, or a newer job took
    /// the tab while a batch was out. A provisional load alone (a download, a 204) is not.
    private static func apply(_ batch: [String: String], _ job: Job) async -> Bool {
        guard shared.tabs[job.tab.id] == job.id, let web = job.tab.existingWeb else { return false }
        _ = try? await web.callAsyncJavaScript(applyJS, arguments: ["batch": batch, "id": job.id.uuidString],
                                         contentWorld: world)
        return true
    }

    /// A failed job, or one cancelled because another tab in the window asked for the
    /// window's one session: either way the page goes back to its own text, not half done.
    private static func stopped(_ job: Job, window: ObjectIdentifier, cancelled: Bool) {
        guard shared.tabs[job.tab.id] == job.id else { return }
        // An equal configuration restarts by `invalidate()`, which may end this session
        // with an error rather than a cancellation; a newer job waiting or begun says why.
        let cancelled = cancelled || shared.pending[window] != nil || shared.running[window] != job.id
        shared.tabs[job.tab.id] = nil
        // A failure (a dismissed download sheet, a session error) must not refire on every
        // later page of the site.
        if !cancelled { shared.answered[job.tab.id] = nil }
        job.tab.existingWeb?.evaluateJavaScript(restoreJS, in: nil, in: world) { _ in }
        SiteChanges.shared.bump()
        if cancelled {
            Toasts.show("Translation stopped", icon: .symbol("character.bubble"),
                        spoken: "Stopped translating \u{201C}\(job.tab.title)\u{201D}")
        } else {
            Toasts.show("Couldn't translate this page", kind: .error)
        }
    }

    // MARK: - The offer

    /// After a page finishes loading: offer once per load when its text is in a language
    /// the user does not read, the pair is supported, and the site is not on the never list
    /// or already answered in this tab — where Translate was the answer, translate instead.
    /// Never in private windows, on internal or blank pages, or on an Easel.
    static func offerTranslation(_ tab: Tab) {
        let here = site(of: tab)
        if let a = shared.answered[tab.id], a.site != here { shared.answered[tab.id] = nil }
        if shared.answered[tab.id]?.translate == false { return }
        guard !tab.isPrivate, tab.easelID == nil, !isOn(tab), shared.offers[tab.id] == nil,
              let web = tab.existingWeb, let url = web.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(), !host.isEmpty,
              !neverListed(host, in: neverTranslated(profileID: tab.profileID)) else { return }
        // Every language in the Mac's own list is one the user reads, as in Safari and Chrome. A
        // site they had translated all the same goes on being translated.
        let read: [Locale.Language] = shared.answered[tab.id]?.translate == true ? [preferredLanguage()]
            : Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
        let generation = tab.readingDocumentGeneration
        // The page's reply and the language check can outlive Close. Keep the tab weak
        // across them so this background offer cannot prolong a closed tab.
        Task { [weak tab] in
            guard let result = try? await web.callAsyncJavaScript(sampleJS, contentWorld: world) as? [String: Any],
                  let sample = result["text"] as? String,
                  let source = offerLanguage(lang: result["lang"] as? String, sample: sample, read: read),
                  await LanguageAvailability().status(from: source, to: preferredLanguage()) != .unsupported,
                  let tab, tab.readingDocumentGeneration == generation, tab.existingWeb === web, !isOn(tab),
                  !shared.pending.values.contains(where: { $0.tab === tab })
            else { return }
            // Read again: Show Original or Not now may have answered during the awaits.
            switch shared.answered[tab.id]?.translate {
            case false?: return
            case true?:
                // Only where the tab is on screen, so the job runs in that tab's window; a tab
                // in the background gets the offer for when the user comes back.
                if let store = TabStore.all.first(where: { $0.active === tab }) {
                    return toggleTranslation(tab, in: store, automatic: true)
                }
            case nil: break
            }
            shared.offers[tab.id] = Offer(host: host, language: name(of: source))
        }
    }

    /// The language worth offering a translation from, or nil: too little text to judge,
    /// or already one the user reads. Pure.
    nonisolated static func offerLanguage(lang: String?, sample: String, read: [Locale.Language]) -> Locale.Language? {
        guard sample.unicodeScalars.filter(CharacterSet.letters.contains).count >= 40,
              let source = sourceLanguage(lang: lang, sample: [sample]),
              !read.contains(where: { sameLanguage(source, $0) }) else { return nil }
        return source
    }

    static func answerOffer(_ offer: Offer, _ answer: Answer, tab: Tab, in store: TabStore?) {
        guard shared.offers[tab.id] == offer else { return }
        shared.offers[tab.id] = nil
        switch answer {
        case .translate: toggleTranslation(tab, in: store)
        case .notNow: shared.answered[tab.id] = (site(offer.host), false)
        case .never:
            setOffers(false, host: offer.host, tab: tab)
            axAnnounce("Vane will not offer to translate \(site(offer.host)).")
        }
    }
}
