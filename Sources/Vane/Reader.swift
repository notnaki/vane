import AppKit
import WebKit
import SwiftUI

/// Which tabs are currently showing the stripped page. Reader state is per-tab — two tabs
/// on two articles are independent — and lives here rather than as a flag on `Tab` so the
/// whole feature stays in one file.
/// ponytail: a Set of ids keyed off nothing that cleans itself up. A closed tab leaves a
/// UUID behind; 16 bytes per tab you ever opened, freed at quit. Ceiling: move it onto Tab
/// the day something else needs to observe it.
@MainActor package final class ReaderState: ObservableObject {
    package static let shared = ReaderState()
    @Published package var tabs: Set<UUID> = []
    @Published package var preferenceRevision = 0
}

/// Reader mode: throw away the page's chrome and show the article.
///
/// The split is deliberate. The DOM walk has to happen in JavaScript — it needs the live
/// tree, computed link text, `naturalWidth` on images. Everything *after* that (escaping,
/// url resolution, the tag whitelist, the "is this enough text?" decision, the document
/// itself) is plain Swift, so it can be asserted in `check()` with no browser in the room.
/// The JS therefore returns a node tree as JSON, not HTML: markup built in the page's own
/// world is markup a hostile page can shape.
@MainActor package enum Reader {
    /// Page scripts can replace JavaScript builtins and DOM prototypes in their own
    /// world. Keep extraction and its document identity in a separate wrapper world.
    package static let world = WKContentWorld.world(name: "vane-reader")
    /// Posted when the site has put another page of its own in the article's place.
    package static let messageName = "vaneReaderOver"

    // MARK: - State

    package static func isOn(_ tab: Tab) -> Bool { ReaderState.shared.tabs.contains(tab.id) }
    /// Whether Save for Offline can take this page. The pill's menu reads it while it draws,
    /// so it stays here rather than behind a hook (VaneReader's `ReadingQueueCapture.canSave`).
    package static func canSaveForOffline(tab: Tab?, in store: TabStore?) -> Bool {
        guard let tab, let store, !store.isPrivate, !store.isParked, !tab.isPrivate, !tab.loading,
              tab.easelID == nil, tab.profileID == store.profileID,
              let url = tab.existingWeb?.url else { return false }
        return ReadingArticleCodec.webURL(url.absoluteString) != nil
    }

    /// Cleared when the tab navigates anywhere, since the reader document goes with it.
    package static var watch: [UUID: NSKeyValueObservation] = [:]
    package static var entering: [UUID: UUID] = [:]
    package static var retained: [UUID: Extraction] = [:]
    package static func savedExtraction(for tab: Tab) -> Extraction? {
        isOn(tab) ? retained[tab.id] : nil
    }
    static func navigationCommitted(_ tab: Tab) { forget(tab: tab) }
    static func forget(tab: Tab) {
        watch[tab.id] = nil; retained[tab.id] = nil; entering[tab.id] = nil
        ReaderState.shared.tabs.remove(tab.id)
    }

    // MARK: - Preferences

    /// Applied on entry and live-adjustable afterwards through a CSS custom property, which
    /// is the only knob still reachable once the original DOM is gone.
    package static var fontSize: Int {
        get {
            let v = UserDefaults.vane.integer(forKey: "readerFontSize")
            return v == 0 ? 19 : clampSize(v)
        }
        set { UserDefaults.vane.set(clampSize(newValue), forKey: "readerFontSize") }
    }

    /// Serif by default — this is a reading view, and the point of it is to not look like a
    /// web page.
    package static var serif: Bool {
        get { UserDefaults.vane.object(forKey: "readerSerif") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "readerSerif") }
    }

    package static var lineSpacing: Double {
        get {
            let value = UserDefaults.vane.object(forKey: "readerLineSpacing") as? Double ?? 1.65
            return value.isFinite ? min(max(value, 1.35), 2.1) : 1.65
        }
        set { UserDefaults.vane.set(newValue.isFinite ? min(max(newValue, 1.35), 2.1) : 1.65, forKey: "readerLineSpacing") }
    }

    package static var readingWidth: Int {
        get { min(max(UserDefaults.vane.object(forKey: "readerWidth") as? Int ?? 68, 44), 90) }
        set { UserDefaults.vane.set(min(max(newValue, 44), 90), forKey: "readerWidth") }
    }

    package static let spacingChoices: [(String, Double)] = [("Compact", 1.4), ("Standard", 1.65), ("Relaxed", 1.9)]
    package static let widthChoices: [(String, Int)] = [("Narrow", 52), ("Standard", 68), ("Wide", 82)]

    package static func setLineSpacing(_ value: Double, in tab: Tab?) {
        lineSpacing = value; applyPreferences(in: tab)
    }

    package static func setReadingWidth(_ value: Int, in tab: Tab?) {
        readingWidth = value; applyPreferences(in: tab)
    }

    /// Only trusted values reach the live document. Native controls share these setters.
    static func applyPreferences(in tab: Tab?) {
        ReaderState.shared.preferenceRevision += 1
        // They are every article's: one open in another tab or window follows too.
        let open: [Tab] = TabStore.all.flatMap { $0.everyTab } + [tab].compactMap { $0 }
        for id in ReaderState.shared.tabs {
            let web = open.first(where: { $0.id == id })?.existingWeb
            web?.evaluateJavaScript(preferenceScript, in: nil, in: world) { _ in }
        }
    }

    /// Shared by live and saved readers. Updating trusted CSS variables keeps the
    /// article DOM, selection and scroll container in place, without rendering its text.
    package static var preferenceScript: String {
        """
        (() => {
            // What is at the top of the window stays there while the text around it grows or shrinks.
            const anchor = window.scrollY > 0 ? [...document.querySelectorAll('article :is(p,li,pre,h1,h2,h3,h4,h5,h6,img,tr,dt,dd)')]
                .find(e => e.getBoundingClientRect().bottom > 0) : null;
            const was = anchor?.getBoundingClientRect(), part = was?.top < 0 ? -was.top / was.height : 0;
            document.body.style.transition = '\(Motion.reduced ? "none" : "font-size 120ms ease-out, line-height 120ms ease-out, max-width 120ms ease-out")';
            document.documentElement.style.setProperty('--r-size','\(fontSize)px');
            document.documentElement.style.setProperty('--r-font',\(jsString(serif ? serifStack : sansStack)));
            document.documentElement.style.setProperty('--r-spacing','\(lineSpacing)');
            document.documentElement.style.setProperty('--r-width','\(readingWidth)ch');
            if (!anchor) return;
            const until = performance.now() + 200;  // past the transition
            (function hold() {
                const now = anchor.getBoundingClientRect();
                window.scrollBy({ top: now.top + part * now.height - Math.max(was.top, 0), behavior: 'instant' });
                if (performance.now() < until) requestAnimationFrame(hold);
            })();
        })();
        """
    }

    static func clampSize(_ v: Int) -> Int { min(max(v, 13), 32) }

    package static let serifStack =
        #""Iowan Old Style", "Palatino Linotype", Palatino, Georgia, "Times New Roman", serif"#
    package static let sansStack =
        #"-apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif"#

    package static func adjustFontSize(_ delta: Int, in tab: Tab?) {
        fontSize = fontSize + delta
        applyPreferences(in: tab)
    }

    package static func setSerif(_ on: Bool, in tab: Tab?) {
        serif = on
        applyPreferences(in: tab)
    }

    // MARK: - Entry points

    /// Entering extracts the article, in VaneReader (`Reader.enter`).
    package static func toggle(_ tab: Tab) { isOn(tab) ? exit(tab) : ReaderHooks.enter(tab) }

    /// `enter` set the page's own nodes aside; they go back as they were, scripts, typed text
    /// and scrolling included. A page that lost them is loaded again: entering pushed no
    /// history entry, so the tab is still on the item it was on.
    package static func exit(_ tab: Tab) {
        guard ReaderState.shared.tabs.remove(tab.id) != nil else { return }
        watch[tab.id] = nil
        retained[tab.id] = nil
        Find.pageChanged(in: tab)
        let document = tab.readingDocumentGeneration
        // Without one, the site has just put another of its pages there itself.
        tab.web.evaluateJavaScript("window.__vaneReaderBack?.(); true", in: nil, in: world) { [weak tab] result in
            if case .success = result { return }
            guard let tab, let web = tab.existingWeb, tab.readingDocumentGeneration == document,
                  !web.isLoading, !isOn(tab) else { return }
            web.reload()
        }
    }

    // MARK: - The extraction contract

    /// One node of the tree the page hands back. Exactly one of `x` (text) and `e` (element
    /// tag) is set; `e == ""` is a wrapper whose children survive but which itself does not.
    package struct Node: Decodable {
        package var x: String?
        package var e: String?
        package var a: [String: String]?
        package var c: [Node]?
        package init(x: String? = nil, e: String? = nil, a: [String: String]? = nil, c: [Node]? = nil) {
            self.x = x; self.e = e; self.a = a; self.c = c
        }
    }

    package struct Payload: Decodable {
        package var title: String?
        package var byline: String?
        package var lead: String?
        package var nodes: [Node]?
        package init(title: String? = nil, byline: String? = nil, lead: String? = nil, nodes: [Node]? = nil) {
            self.title = title; self.byline = byline; self.lead = lead; self.nodes = nodes
        }
    }

    package struct Extraction {
        package var title = ""
        package var byline = ""
        package var lead = ""
        package var nodes: [Node] = []
        package var words = 0
        package init(title: String = "", byline: String = "", lead: String = "", nodes: [Node] = [], words: Int = 0) {
            self.title = title; self.byline = byline; self.lead = lead; self.nodes = nodes; self.words = words
        }
    }

    /// The guard rail: how much text the extraction has to have yielded before reader mode
    /// is worth offering. 140 words is roughly three short paragraphs — below it you are on
    /// a listing, a login wall, a product page or a stub, and a reader view of that is worse
    /// than the page. A real article is 400–1500. Deliberately measured in words rather than
    /// bytes, because one long unbroken nav blob would clear a byte threshold.
    ///
    /// ponytail: one number, not a model. A second signal — "at least three real <p>
    /// elements" — was tried and thrown out on real pages: it correctly wanted to reject
    /// apple.com/macbook-pro, except that page has 90 <p> while paulgraham.com, a 12,000
    /// word essay laid out in <table> and <font>, has none. The false positives left over
    /// are wordy marketing pages, and reader mode on one of those is merely useless.
    package static let minimumWords = 140
    package static func isEnough(words: Int) -> Bool { words >= minimumWords }

    /// Word counting and headline de-duplication both need the text without the markup.
    package static func plainText(_ nodes: [Node]) -> String {
        var out = ""
        for n in nodes {
            if let t = n.x { out += t }
            if let kids = n.c { out += plainText(kids) }
            if ["p", "br", "li", "pre", "td", "th", "h1", "h2", "h3", "h4", "h5", "h6"].contains(n.e ?? "") { out += " " }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A JS string literal for `s`, via the one encoder already in the stdlib.
    package static func jsString(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s]) else { return "\"\"" }
        var out = String(decoding: d, as: UTF8.self)
        out.removeFirst()      // [
        out.removeLast()       // ]
        return out
    }
}

/// Native menus keep controls outside the untrusted page and reuse the existing setters.
package struct ReaderPreferencesMenu: View {
    var tab: Tab? = nil
    var onChange: () -> Void = {}
    @ObservedObject private var state = ReaderState.shared
    package init(tab: Tab? = nil, onChange: @escaping () -> Void = {}) { self.tab = tab; self.onChange = onChange }
    package var body: some View {
        Menu("Reading Preferences") {
            Button("Larger Text (\(Reader.fontSize) pt)") { Reader.adjustFontSize(1, in: tab); onChange() }
                .disabled(Reader.fontSize >= 32)
            Button("Smaller Text") { Reader.adjustFontSize(-1, in: tab); onChange() }.disabled(Reader.fontSize <= 13)
            Toggle("Serif Typeface", isOn: Binding(get: { Reader.serif }, set: { Reader.setSerif($0, in: tab); onChange() }))
            Picker("Line Spacing", selection: Binding(get: { Reader.lineSpacing }, set: { Reader.setLineSpacing($0, in: tab); onChange() })) {
                ForEach(Reader.spacingChoices, id: \.1) { Text($0.0).tag($0.1) }
            }
            Picker("Reading Width", selection: Binding(get: { Reader.readingWidth }, set: { Reader.setReadingWidth($0, in: tab); onChange() })) {
                ForEach(Reader.widthChoices, id: \.1) { Text($0.0).tag($0.1) }
            }
        }
    }
}
