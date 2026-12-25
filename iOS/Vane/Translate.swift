import SwiftUI
import Translation

/// Translate Page on the iPhone: the Mac's page scripts and batching (`PageTranslating`,
/// shared from the Mac's PageTranslationScripts.swift) around one session for the app.
/// A tab's `translation` is the job showing in it; going to another page drops it, as Reader.
@MainActor @Observable final class PageTranslator: PageTranslating {
    static let shared = PageTranslator()
    /// What `.translationTask` runs with; setting or invalidating it starts the session, and
    /// iOS asks to download the languages first when they aren't on the phone yet.
    var config: TranslationSession.Configuration?
    /// Why the last Translate didn't happen, for an alert.
    var problem: String?
    private var pending: Job?

    struct Job: Sendable { let tab: Tab; let id: UUID; let texts: [String] }

    func toggle(_ tab: Tab) {
        // It changes the page itself, so Reader steps aside.
        tab.reading = nil
        let web = tab.webView
        if tab.translation != nil {
            tab.translation = nil
            web.evaluateJavaScript(Self.restoreJS, in: nil, in: Self.world) { _ in }
            return
        }
        let url = tab.url, id = UUID()
        Task {
            let result = try? await web.callAsyncJavaScript(Self.collectJS, arguments: ["id": id.uuidString],
                                                            contentWorld: Self.world) as? [String: Any]
            // Another page or tab is up by now: the alerts below would be about that one.
            guard tab.url == url, web.window != nil else { return }
            guard let texts = result?["texts"] as? [String], !texts.isEmpty else {
                problem = "Nothing on this page to translate"; return
            }
            let target = Self.preferredLanguage()
            let source = Self.sourceLanguage(lang: result?["lang"] as? String, sample: texts)
            if let source, Self.sameLanguage(source, target) {
                problem = "This page is already in \(Self.name(of: target))"; return
            }
            if let source, await LanguageAvailability().status(from: source, to: target) == .unsupported {
                problem = "Translation from \(Self.name(of: source)) isn't available"; return
            }
            // Closed (or put away) while the languages were checked: its page must not live on for this.
            guard tab.url == url, web.window != nil else { return }
            pending = Job(tab: tab, id: id, texts: texts)
            let next = TranslationSession.Configuration(source: source, target: target)
            // An equal configuration would not restart the task; invalidating it does.
            if config == next { config?.invalidate() } else { config = next }
        }
    }

    /// Runs inside `.translationTask`.
    nonisolated static func run(_ session: TranslationSession) async {
        guard let job = await shared.begin() else { return }
        do {
            try await translate(job.texts, in: session) { await shared.apply($0, job) }
        } catch {
            await shared.failed(job, cancelled: Task.isCancelled)
        }
        // What the page adds later, until it goes or another tab takes the session.
        while let more = await shared.added(job) {
            do { try await translate(more.texts, from: more.first, in: session) { await shared.apply($0, job) } }
            catch { return }
        }
    }

    private func added(_ job: Job) async -> (first: Int, texts: [String])? {
        guard job.tab.translation == job.id else { return nil }
        let web = job.tab.webView
        return await Self.added(to: web, id: job.id) { job.tab.translation == job.id ? web.window != nil : nil }
    }

    private func begin() -> Job? {
        guard let job = pending else { return nil }
        pending = nil
        job.tab.translation = job.id
        return job
    }

    /// False once the tab left the page or showed the original.
    private func apply(_ batch: [String: String], _ job: Job) async -> Bool {
        guard job.tab.translation == job.id else { return false }
        _ = try? await job.tab.webView.callAsyncJavaScript(Self.applyJS, arguments: ["batch": batch, "id": job.id.uuidString],
                                                           contentWorld: Self.world)
        return true
    }

    /// A dismissed download or a session error: the page goes back to its own text, not half done.
    /// Cancelled: a translation in another tab took the session, which is not an error.
    private func failed(_ job: Job, cancelled: Bool) {
        guard job.tab.translation == job.id else { return }
        job.tab.translation = nil
        job.tab.webView.evaluateJavaScript(Self.restoreJS, in: nil, in: Self.world) { _ in }
        // Said about the page on screen, as in `toggle`.
        if !cancelled, job.tab.webView.window != nil { problem = "Couldn't translate this page" }
    }
}

/// Hosts the app's one translation session; the framework only hands one out from a view.
struct PageTranslationHost: ViewModifier {
    @State private var translator = PageTranslator.shared

    func body(content: Content) -> some View {
        content
            .translationTask(translator.config, action: Self.action())
            .alert(translator.problem ?? "", isPresented: Binding(get: { translator.problem != nil },
                                                                  set: { if !$0 { translator.problem = nil } })) {}
    }

    /// Built outside the view's main-actor body, so the session stays off the main actor.
    private nonisolated static func action() -> (TranslationSession) async -> Void {
        { session in await PageTranslator.run(session) }
    }
}
