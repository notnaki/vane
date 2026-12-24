import Foundation
import NaturalLanguage
import Translation
import WebKit

/// The platform-neutral half of Translate Page, compiled by both the Mac app
/// (`PageTranslation`) and the iPhone app (`PageTranslator`): the page scripts that collect,
/// rewrite and restore a page's text nodes, the language guesses, and the batched run
/// through a `TranslationSession`. Each app supplies its own state and UI around it.
public protocol PageTranslating {}

/// Stored, not made per call: a world WebKit no longer sees held is dropped with its globals,
/// and the collected node list lives in this one's.
@MainActor private let pageTranslationWorld = WKContentWorld.world(name: "vane-translate")

extension PageTranslating {
    /// Page scripts can replace builtins in their own world; the walk lives in another.
    @MainActor public static var world: WKContentWorld { pageTranslationWorld }
    public static var batchSize: Int { 50 }

    /// The index ranges sent to the session one request at a time. Pure.
    public static func batches(_ count: Int, size: Int = batchSize) -> [Range<Int>] {
        stride(from: 0, to: count, by: size).map { $0..<min($0 + size, count) }
    }

    /// Translates `texts` batch by batch, handing each batch (index → translation) to `apply`
    /// as it comes, so a long page fills in from the top. Stops early when `apply` returns
    /// false. The session never leaves this function: it is not `Sendable`, so only plain
    /// strings cross to the main actor. `first` is the index of the first text.
    public static func translate(_ texts: [String], from first: Int = 0, in session: TranslationSession,
                          apply: ([String: String]) async -> Bool) async throws {
        for range in batches(texts.count) {
            try Task.checkCancellation()
            let requests = range.map { TranslationSession.Request(sourceText: texts[$0], clientIdentifier: String(first + $0)) }
            var out: [String: String] = [:]
            for r in try await session.translations(from: requests) {
                if let id = r.clientIdentifier { out[id] = r.targetText }
            }
            guard await apply(out) else { return }
        }
    }

    /// What `web`'s page has added to the translation tagged `id` (`addedJS`), once there is
    /// some; nil once that translation is over, or the caller is cancelled. Asks every second
    /// that the page is on screen. (A script left waiting in the page instead would keep WebKit
    /// from ever resting it in the background.) `onScreen` is nil once nobody wants it.
    @MainActor public static func added(to web: WKWebView, id: UUID, every pause: Duration = .seconds(1),
                                        onScreen: () -> Bool?) async -> (first: Int, texts: [String])? {
        while (try? await Task.sleep(for: pause, tolerance: pause / 2)) != nil, let showing = onScreen() {
            guard showing else { continue }
            let result = try? await web.callAsyncJavaScript(addedJS, arguments: ["id": id.uuidString], contentWorld: world) as? [String: Any]
            guard let first = result?["first"] as? Int, let texts = result?["texts"] as? [String] else { return nil }
            if !texts.isEmpty { return (first, texts) }
        }
        web.evaluateJavaScript(stopAddingJS(id), in: nil, in: world) { _ in }
        return nil
    }

    // MARK: - Languages

    public static func preferredLanguage() -> Locale.Language {
        Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
    }

    /// The text decides, and the page's `lang` only breaks a tie: plenty of templates ship
    /// `lang="en"` over pages in another language.
    public static func sourceLanguage(lang: String?, sample: [String]) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(languageSample(sample))
        if let detected = recognizer.dominantLanguage, detected != .undetermined {
            return Locale.Language(identifier: detected.rawValue)
        }
        guard let lang = lang?.trimmingCharacters(in: .whitespaces), !lang.isEmpty else { return nil }
        return Locale.Language(identifier: lang)
    }

    /// The first 4,000 characters of `texts`, one per line, without joining the rest. Pure.
    public static func languageSample(_ texts: [String], limit: Int = 4000) -> String {
        var out = "", left = limit
        for text in texts where left > 0 {
            let piece = text.prefix(left)
            out += piece
            left -= piece.count
            if left > 0 { out += "\n"; left -= 1 }
        }
        return out
    }

    /// Same language and, where both say, the same script: Simplified and Traditional
    /// Chinese are a translation apart; en-GB and en-US are not.
    public static func sameLanguage(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        guard let x = a.languageCode, x == b.languageCode else { return false }
        guard let s = a.script, let t = b.script else { return true }
        return s == t
    }

    public static func name(of language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    // MARK: - Page scripts

    /// The first ~1,000 characters of the page's visible text, for the offer's detector.
    /// Walks visible text nodes and stops there, rather than laying out the whole page for
    /// `innerText`. Empty for a page that asks not to be translated.
    public static var sampleJS: String {
        """
        const d = document, h = d.documentElement, b = d.body;
        const optOut = e => e && (e.getAttribute('translate')?.toLowerCase() === 'no' || e.classList.contains('notranslate'));
        if (optOut(h) || optOut(b) || [...d.querySelectorAll('meta[name="google" i]')]
            .some(m => /notranslate/i.test(m.content || ''))) return { lang: '', text: '' };
        const skip = 'script,style,noscript,textarea,code,pre,svg,math,template,[translate="no" i],.notranslate';
        const walker = d.createTreeWalker(b || h, NodeFilter.SHOW_TEXT, { acceptNode(n) {
          const p = n.parentElement;
          if (!p || !/\\p{L}/u.test(n.data) || p.closest(skip)) return NodeFilter.FILTER_REJECT;
          if (p.checkVisibility && !p.checkVisibility()) return NodeFilter.FILTER_REJECT;
          return NodeFilter.FILTER_ACCEPT;
        }});
        let text = '';
        for (let n; text.length < 1000 && (n = walker.nextNode());) text += n.data.trim() + ' ';
        return { lang: h.lang || '', text: text.slice(0, 1000) };
        """
    }

    /// Collects every rendered text node worth translating and remembers it in this world,
    /// tagged with the job's `id`, with its original text and surrounding whitespace, for
    /// `applyJS` and `restoreJS`. A node over 20,000 characters keeps its own text, and the
    /// walk stops at 5,000 nodes or 100,000 characters.
    /// Also puts the page's text back as it is hidden, so a back-forward-cache return (which
    /// commits, and so is untranslated as far as Vane knows) shows the page as it came.
    /// `more` walks again for `addedJS`: nodes not seen yet, and ones the page wrote over.
    public static var collectJS: String {
        """
        if (!globalThis.__vaneTranslationHide) {
          globalThis.__vaneTranslationHide = true;
          addEventListener('pagehide', () => {
            const t = globalThis.__vaneTranslation;
            if (!t) return;
            t.stop?.();
            t.nodes.forEach((n, i) => { if (n.data === t.done[i]) n.data = t.originals[i]; });
            delete globalThis.__vaneTranslation;
          });
        }
        const prior = globalThis.__vaneTranslation;
        prior?.stop?.();
        if (prior) prior.nodes.forEach((n, i) => { if (n.data === prior.done[i]) n.data = prior.originals[i]; });
        const skip = 'script,style,noscript,textarea,input,select,option,code,pre,kbd,samp,var,svg,math,template,' +
          '[contenteditable]:not([contenteditable="false"]),[translate="no" i],.notranslate';
        const nodes = [], originals = [], lead = [], trail = [], done = [];
        const seen = new WeakMap();  // node → its index, and how often it was taken
        const more = root => {
          const texts = [];
          let total = 0;
          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode(n) {
            const s = seen.get(n), p = n.parentElement;
            // A page that keeps writing one line (a counter, or its own text back) is let have it.
            if (s && (n.data === done[s.i] || s.times >= 5)) return NodeFilter.FILTER_REJECT;
            if (s && n.data === originals[s.i]) {
              if (done[s.i] !== originals[s.i]) { s.times++; n.data = done[s.i]; }
              return NodeFilter.FILTER_REJECT;
            }
            if (!p || !/\\p{L}/u.test(n.data) || p.closest(skip) || p.isContentEditable) return NodeFilter.FILTER_REJECT;
            if (p.checkVisibility && !p.checkVisibility()) return NodeFilter.FILTER_REJECT;
            return NodeFilter.FILTER_ACCEPT;
          }});
          let n = root.nodeType === 3 && walker.filter.acceptNode(root) === 1 ? root : walker.nextNode();
          // The list holds nodes the page has dropped too: a chat left open all day is let go.
          for (; n && texts.length < 5000 && nodes.length < 20000; n = walker.nextNode()) {
            const d = n.data, start = d.trimStart(), core = start.trimEnd();
            if (core.length > 20000) continue; // ponytail: long paragraphs still translate; only giant blobs are skipped
            if ((total += core.length) > 100000) break;
            seen.set(n, { i: nodes.length, times: (seen.get(n)?.times ?? 0) + 1 });
            nodes.push(n); originals.push(d); done.push(d); lead.push(d.slice(0, d.length - start.length));
            trail.push(start.slice(core.length)); texts.push(core);
          }
          if (n && nodes.length < 20000) texts.cut = true;
          return texts;
        };
        const texts = more(document.body || document.documentElement);
        globalThis.__vaneTranslation = { id, nodes, originals, lead, trail, done, more };
        return { lang: document.documentElement.lang || '', texts };
        """
    }

    /// The text the page has added, shown or rewritten since the walk, or since this last ran (a
    /// feed's next items, an opened comment, the next page of a site that never loads one):
    /// `{ first, texts }`, with the index of the first for `applyJS`. null when the original is
    /// shown again or another job has the page.
    public static var addedJS: String {
        """
        const t = globalThis.__vaneTranslation;
        if (!t || t.id !== id) return null;
        const page = () => document.body || document.documentElement;
        if (!t.stop) {
          t.changed = new Set([page()]);  // what came while the first texts were being translated
          const observer = new MutationObserver(records => {
            for (const r of records) {
              if (r.type === 'childList') r.addedNodes.forEach(n => t.changed.add(n)); else t.changed.add(r.target);
            }
            if (t.changed.size > 500) t.changed = new Set([page()]);  // nobody asks while it is out of sight
          });
          t.stop = () => observer.disconnect();
          observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true,
            attributes: true, attributeFilter: ['class', 'style', 'hidden', 'open'] });
        }
        const first = t.nodes.length, texts = [], began = performance.now();
        if (began < (t.rest || 0)) return { first, texts };
        const roots = t.changed;
        t.changed = new Set();
        for (const root of roots) {
          if (!root.isConnected) continue;
          const found = t.more(root);
          texts.push(...found);
          if (found.cut) t.changed.add(page());
        }
        t.rest = performance.now() + 20 * (performance.now() - began);  // a page that never stops moving
        return { first, texts };
        """
    }

    /// Stops watching the page for the translation tagged `id`. What is translated stays, and
    /// `restoreJS` still puts it back.
    public static func stopAddingJS(_ id: UUID) -> String {
        "(() => { const t = globalThis.__vaneTranslation; if (t?.id === '\(id.uuidString)') { t.id = null; t.stop?.(); } })();"
    }

    /// `batch` maps a node's index to its translation. A node the page rewrote meanwhile
    /// keeps the page's text; one it took out (or Reader set aside) may come back, and has its own.
    public static var applyJS: String {
        """
        const t = globalThis.__vaneTranslation;
        if (!t || t.id !== id) return;
        for (const [k, text] of Object.entries(batch)) {
          const i = Number(k), n = t.nodes[i];
          if (!n || n.data !== t.originals[i]) continue;
          n.data = t.lead[i] + text + t.trail[i];
          t.done[i] = n.data;
        }
        """
    }

    public static var restoreJS: String {
        """
        (() => {
          const t = globalThis.__vaneTranslation;
          if (!t) return;
          t.stop?.();
          t.nodes.forEach((n, i) => { if (n.data === t.done[i]) n.data = t.originals[i]; });
          delete globalThis.__vaneTranslation;
        })();
        """
    }
}
