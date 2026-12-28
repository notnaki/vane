import AppKit
import SwiftUI
import WebKit

// MARK: - The search

/// ⌘F, and everything it needs to say "3 of 12".
///
/// WebKit owns the search itself — `Tab.find` wraps `WKWebView.find`, which scrolls to a
/// match and selects it — but it answers only "was there a match". Arc's bar says which
/// match, out of how many, so the count is ours: one pass over the page's text nodes, and
/// a position we walk ourselves as the user goes next and previous.
///
/// The total is WebKit's own (`FindMatchCounter`), so it covers exactly what next and previous
/// visit. The position is ours, since WebKit can only number its steps, not the selection.
/// ponytail: the position script reads the main frame's text nodes only. Ceiling: when text
/// split across elements ("<b>Git</b>Hub"), in an iframe or in a shadow root makes its total
/// differ from WebKit's, the position is stepped from the last one instead of measured.
@MainActor package final class Find: ObservableObject {
    package init() {}

    /// What is typed in the bar. Survives closing it, so ⌘G can pick the search back up.
    @Published var query = ""
    @Published package private(set) var focusRequest = 0

    func requestFocus() { focusRequest &+= 1 }
    /// ⌘E while the bar is up: the field takes `query` and searches for it.
    @Published private(set) var taken = 0
    /// The bar shows Ask on Page instead of find. Reset whenever the bar closes.
    @Published var asking = false
    /// The question Ask opens with: the find query, when the bar's Ask pill was used.
    package var askDraft = ""
    let ask = AskOnPage()
    /// ⌘G is opening the bar and searches itself; the field filling in must not start over.
    var stepping = false
    /// The last query WebKit searched and found nothing for. A count of 0 can also mean "not
    /// searched yet" (a reopened bar, a tab switch), so only this says Ask may be offered.
    /// Keyed to the document it was searched in: a navigation leaves it behind.
    @Published private(set) var missed: (query: String, document: UUID)?
    /// Total matches on the page, 0 when there are none (or nothing typed).
    @Published package private(set) var count = 0
    /// Which match is showing, 1-based. 0 means "none" — nothing typed, or no match.
    @Published package private(set) var index = 0
    /// The page went on to another document, so `count` and `index` say nothing until the next search.
    @Published private(set) var stale = false
    func pageChanged() { stale = true }
    /// `tab` shows another document, or the same one's article in Reader.
    package static func pageChanged(in tab: Tab) {
        for store in TabStore.all where store.findOpen && store.active === tab { store.findSession.pageChanged() }
    }

    /// Typing "banana" starts six searches, and each one awaits WebKit twice. They can
    /// finish in any order, so without this the count on screen is whichever search
    /// happened to land last — "1 of 2", from the "b" nobody meant to search for. Every run
    /// takes a ticket, and a run whose ticket has been superseded writes nothing.
    private var generation = 0
    /// A search has moved the page's selection since the last `clearHighlight`.
    private var searched = false
    private let counter = FindMatchCounter()

    // MARK: Sessions

    /// One session per window: two windows each searching for something different is the
    /// normal case, and a shared query would fight over the count.
    package static func session(for store: TabStore) -> Find { store.findSession }

    // MARK: Pure

    /// The count, in the words the bar draws. Nothing typed says nothing — an empty field
    /// with "No results" under it reads as a failure the user did not cause.
    static func label(index: Int, count: Int, query: String) -> String {
        guard !query.isEmpty else { return "" }
        guard count > 0 else { return "No results" }
        return "\(max(1, index)) of \(count)"
    }

    /// The same thing said out loud, since a count nobody can see is not a count.
    static func spoken(index: Int, count: Int, query: String) -> String {
        guard !query.isEmpty else { return "" }
        guard count > 0 else { return "No results for \(query)" }
        return "Match \(max(1, index)) of \(count)"
    }

    /// Where next (or previous) lands, wrapping the way WebKit's own search wraps. 0 in,
    /// 0 out: with no matches there is nowhere to go.
    static func step(index: Int, count: Int, forward: Bool) -> Int {
        guard count > 0 else { return 0 }
        guard index > 0 else { return forward ? 1 : count }
        let next = forward ? index + 1 : index - 1
        if next > count { return 1 }
        if next < 1 { return count }
        return next
    }

    /// The needle, as a JavaScript string literal. A page's find is the one place a user's
    /// own typing is handed to `evaluateJavaScript`, so quoting it is not optional.
    static func quote(_ text: String) -> String {
        var out = "\""
        for c in text.unicodeScalars {
            switch c {
            case "\"":  out += "\\\""
            case "\\":  out += "\\\\"
            case "\n":  out += "\\n"
            case "\r":  out += "\\r"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:    out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }

    /// Counts the matches on the page **and** which one the selection is sitting on, in one
    /// walk over the text nodes — so the two numbers can never disagree with each other.
    /// Returns `[total, position]`, position being 1-based, or 0 when nothing is selected.
    ///
    /// Measuring rather than counting steps is the whole point: WebKit searches from the
    /// current selection, and a reload, an Escape, or a click on the page drops that
    /// selection. A position we incremented ourselves would then be confidently wrong.
    static func measureScript(_ text: String) -> String {
        """
        (function (q) {
          if (!q || !document.body) { return [0, 0]; }
          // What WebKit treats as the same text: any case, accents (unless the query has
          // some), curly quotes, no-break and repeated spaces. `at` maps back to the node.
          var accented = /\\p{M}/u.test(q.normalize('NFD'));
          var plain = function (s) {
            s = s.replace(/\\s+/g, ' ').replace(/[\\u2018\\u2019]/g, "'").replace(/[\\u201C\\u201D]/g, '"');
            return (accented ? s : s.normalize('NFD').replace(/\\p{M}/gu, '')).toLowerCase();
          };
          var map = function (s) {
            var text = '', at = [], from = 0;
            for (var c of s) {
              var f = plain(c);
              if (f === ' ' && text.endsWith(' ')) { f = ''; }
              for (var i = 0; i < f.length; i++) { at.push(from); }
              text += f;
              from += c.length;
            }
            return { text: text, at: at };
          };
          var needle = plain(q);
          if (!needle) { return [0, 0]; }
          var sel = window.getSelection();
          var mark = (sel && sel.rangeCount) ? sel.getRangeAt(0) : null;
          var walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
            acceptNode: function (n) {
              var p = n.parentNode, tag = p ? p.nodeName : '';
              if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') {
                return NodeFilter.FILTER_REJECT;
              }
              return NodeFilter.FILTER_ACCEPT;
            }
          });
          var node, total = 0, upTo = 0;
          var here = mark ? document.createRange() : null;
          while ((node = walk.nextNode())) {
            // Everything past this line is only for text that matches.
            if (!plain(node.nodeValue).includes(needle)) { continue; }
            // WebKit never lands on what isn't drawn.
            if (!node.parentElement || !node.parentElement.checkVisibility({ visibilityProperty: true })) { continue; }
            var hay = map(node.nodeValue);
            for (var at = hay.text.indexOf(needle); at !== -1; at = hay.text.indexOf(needle, at + needle.length)) {
              total++;
              if (mark) {
                here.setStart(node, hay.at[at]);
                here.setEnd(node, hay.at[at]);
                // Every match that starts at or before the selection, the current one
                // included: that count is the position of the current one.
                if (here.compareBoundaryPoints(Range.START_TO_START, mark) <= 0) { upTo++; }
              }
            }
          }
          return [total, upTo];
        })(\(quote(text)));
        """
    }

    // MARK: Running a search

    /// A fresh search: the query changed, so recount and land on the first match after the
    /// caret. Anything else is a step through what was already counted.
    @discardableResult
    package func run(_ text: String, in tab: Tab, forward: Bool = true, fresh: Bool = false) async -> Bool {
        guard !Task.isCancelled else { return false }
        generation += 1
        let ticket = generation
        query = text
        guard !text.isEmpty else {
            count = 0
            index = 0
            clearHighlight(in: tab)
            return true
        }
        // Only a web page is searched: an Easel or a Vane page has no WKWebView, and asking
        // `tab.web` for one would build a page nothing shows.
        guard Self.searchable(tab), let web = tab.existingWeb else {
            count = 0
            index = 0
            return true
        }
        let document = tab.readingDocumentGeneration
        if stale { index = 0 }
        // Let a burst of typing supersede obsolete searches before entering WebKit.
        // Stepping remains immediate, with no debounce timer or retained page task.
        if fresh { await Task.yield() }
        func current() -> Bool {
            !Task.isCancelled && ticket == generation && tab.existingWeb === web
                && tab.readingDocumentGeneration == document
        }
        guard current() else { return false }
        searched = true
        let hit = await tab.find(text, forward: forward)
        guard current() else { return false }
        guard hit else {
            // WebKit found nothing, so whatever the counter said, there is nothing to be on.
            count = 0
            index = 0
            missed = (text, document)
            return true
        }
        missed = nil
        let measured = await Self.measure(text, in: web)
        let total = await counter.count(text, in: web)
        guard current() else { return false }
        stale = false
        (index, count) = Self.position(measured: measured, total: total, index: index, count: count,
                                       forward: forward, fresh: fresh)
        return true
    }

    /// Which match, of how many. WebKit's total wins; our measured position is trusted while
    /// the script saw the same matches. A page it cannot read the way WebKit does (a PDF, a
    /// shadow root, an iframe) still has a highlighted match, so that steps the position
    /// from the last one rather than saying "0 matches".
    static func position(measured: (count: Int, index: Int)?, total: Int?, index: Int, count: Int,
                         forward: Bool, fresh: Bool) -> (index: Int, count: Int) {
        let seen = measured ?? (count: 0, index: 0)
        let all = max(1, total ?? (seen.count > 0 ? seen.count : count))
        if seen.index > 0, fresh || seen.count == all { return (min(seen.index, all), all) }
        return (fresh ? 1 : step(index: index, count: all, forward: forward), all)
    }

    package static func searchable(_ tab: Tab?) -> Bool {
        guard let tab else { return false }
        return tab.easelID == nil && tab.vanePage == nil
    }

    /// `[total, position]` off the page, or nil when the page cannot answer.
    static func measure(_ text: String, in web: WKWebView) async -> (count: Int, index: Int)? {
        // The page's prototypes must never see text typed into the native Find bar.
        return await withCheckedContinuation { continuation in
            web.evaluateJavaScript(Self.measureScript(text), in: nil, in: .defaultClient) { result in
                guard let pair = (try? result.get()) as? [Any], pair.count == 2 else {
                    continuation.resume(returning: nil); return
                }
                func number(_ any: Any) -> Int? { (any as? Int) ?? (any as? NSNumber)?.intValue }
                guard let total = number(pair[0]), let at = number(pair[1]) else {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: (count: total, index: at))
            }
        }
    }

    /// Dismiss WebKit's find markers as well as its DOM selection. On newer WebKit,
    /// clearing the selection alone leaves the active text-match marker painted.
    func clearHighlight(in tab: Tab?) {
        generation += 1
        missed = nil
        count = 0
        index = 0
        // Nothing searched for has marked nothing: what is selected there is the user's own, and
        // without its caret an editor such as Gmail's takes no more typing.
        guard searched else { return }
        searched = false
        guard let web = tab?.existingWeb else { return }
        let hideFindUI = NSSelectorFromString("_hideFindUI")
        if web.responds(to: hideFindUI) { web.perform(hideFindUI) }
        // The selected match may belong to a cross-origin child frame. Clear it through
        // WebKit's editor, since JavaScript in the main frame cannot reach that selection.
        let edit = NSSelectorFromString("_executeEditCommand:argument:completion:")
        if web.responds(to: edit) {
            typealias EditCommand = @convention(c) (AnyObject, Selector, NSString, NSString, AnyObject?) -> Void
            let execute = unsafeBitCast(web.method(for: edit), to: EditCommand.self)
            execute(web, edit, "Unselect", "", nil)
        }
        web.evaluateJavaScript(
            "if (window.getSelection) { window.getSelection().removeAllRanges(); }", in: nil, in: .vane)
    }

    /// ⌘G and ⇧⌘G, from the menu or the key. With the bar closed but a query remembered
    /// they bring it back rather than doing nothing, which is what every other browser does.
    package static func advance(forward: Bool) {
        guard let store = Windows.current, let tab = store.active else { return }
        let session = session(for: store)
        // Like ⌘F, ⌘G goes back to find: stepping matches behind the Ask panel shows nothing.
        session.asking = false
        guard !session.query.isEmpty else {
            store.openFind()
            return
        }
        let text = session.query
        if !store.findOpen {
            // The bar fills its field as it opens, which would start a second search of its own.
            session.stepping = true
            store.openFind()
        }
        Task {
            guard store.findOpen else { session.stepping = false; return }
            guard await session.run(text, in: tab, forward: forward), store.findOpen else { return }
            axAnnounce(spoken(index: session.index, count: session.count, query: text))
        }
    }

    /// ⌘E: what is selected, in a field or on the page, is what ⌘F shows and ⌘G finds next.
    /// ponytail: a selection inside an iframe is not seen; ask the focused frame if that matters.
    static func useSelection() {
        guard let store = Windows.current else { return }
        let session = session(for: store)
        func take(_ text: String?) {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return NSSound.beep() }
            session.query = text
            session.taken &+= 1
        }
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            guard !(editor.delegate is NSSecureTextField) else { return NSSound.beep() }
            return take((editor.string as NSString).substring(with: editor.selectedRange()))
        }
        guard let web = store.active?.existingWeb else { return NSSound.beep() }
        web.evaluateJavaScript(selectionScript, in: nil, in: .vane) { take((try? $0.get()) as? String) }
    }

    /// `getSelection()` leaves out what is selected inside a form field. Never a password.
    static let selectionScript = """
    (function () {
      var el = document.activeElement;
      while (el && el.shadowRoot && el.shadowRoot.activeElement) { el = el.shadowRoot.activeElement; }
      if (el && el.type === "password") { return ""; }
      if (el && typeof el.value === "string" && typeof el.selectionStart === "number") {
        return el.value.slice(el.selectionStart, el.selectionEnd);
      }
      return String(window.getSelection());
    })()
    """

    // MARK: Offline check
}

/// WebKit's own count of a page's matches, which its public find never says.
@MainActor final class FindMatchCounter: NSObject {
    private static let limit = 10_000
    private var waiting: (text: String, done: CheckedContinuation<Int?, Never>)?

    /// Nil when WebKit cannot say: the SPI is gone, the page's process died, or a newer
    /// count replaced this one.
    func count(_ text: String, in web: WKWebView) async -> Int? {
        let ask = NSSelectorFromString("_countStringMatches:options:maxCount:")
        let listen = NSSelectorFromString("_setFindDelegate:")
        guard web.responds(to: ask), web.responds(to: listen) else { return nil }
        answer(nil)
        web.perform(listen, with: self)     // weak
        let timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            self?.answer(nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { done in
            waiting = (text, done)
            typealias Count = @convention(c) (AnyObject, Selector, NSString, UInt, UInt) -> Void
            let caseInsensitive: UInt = 1
            unsafeBitCast(web.method(for: ask), to: Count.self)(web, ask, text as NSString, caseInsensitive, UInt(Self.limit))
        }
    }

    private func answer(_ count: Int?) {
        let done = waiting?.done
        waiting = nil
        done?.resume(returning: count)
    }

    /// Past the limit WebKit answers with a sentinel larger than it.
    @objc(_webView:didCountMatches:forString:)
    private func counted(_ web: WKWebView, _ matches: UInt, _ text: String) {
        guard waiting?.text == text else { return }
        answer(Int(min(matches, UInt(Self.limit))))
    }
}

// MARK: - The bar

/// Arc's find bar: the field, the count beside it, previous and next, and a close button.
/// It floats at the top-right of the page card; `store.findOpen` is what puts it there.
///
/// The field is `CommandField` — the same AppKit field the command bar uses — because
/// Return, ⇧Return and Esc all have to be seen before the field editor decides what they
/// mean, and because focus has to stay in the field while the page scrolls under it.
struct FindBar: View {
    @EnvironmentObject var store: TabStore
    @ObservedObject var tab: Tab

    /// The session belongs to the window, not to this view: it has to outlive the bar so
    /// that ⌘F reopens on the same query and ⌘G works while the bar is closed. Resolving it
    /// here and observing it below is what redraws the count as matches are stepped through.
    var body: some View { FindBarMode(session: Find.session(for: store), tab: tab) }
}

private struct FindBarMode: View {
    @ObservedObject var session: Find
    @ObservedObject var tab: Tab
    var body: some View {
        Group {
            if session.asking { AIHooks.askPanel(session, session.ask, tab).transition(.opacity) }
            else { FindBarBody(session: session, tab: tab).transition(.opacity) }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: session.asking)
    }
}

private struct FindBarBody: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject var store: TabStore
    @ObservedObject var session: Find
    @ObservedObject var tab: Tab
    @AppStorage("appleAI", store: .vane) private var maxOn = false
    @AppStorage("askOnPage", store: .vane) private var askOn = true
    @State private var text = ""
    /// Held back one frame, exactly like the command bar's: an NSTextField can only take
    /// first responder once it is in a window.
    @State private var ready = false

    var body: some View {
        HStack(spacing: Look.inset) {
            Image(systemName: "magnifyingglass").font(Look.caption).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ZStack {
                Color.clear
                if ready {
                    CommandField(text: $text, prompt: "Find on page", selectAll: true,
                                 label: "Find on Page",
                                 hint: "Return finds the next match, Shift-Return the previous "
                                     + "one, Escape closes the bar.",
                                 font: Look.Typography.secondary.native,
                                 focusRequest: session.focusRequest,
                                 onKey: key)
                        .foregroundStyle(miss ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                }
            }
            .frame(width: Look.findFieldWidth, height: Look.control)
            // "3 of 12". Fixed width so stepping through matches does not shuffle the
            // buttons beside it a pixel at a time.
            if offersAsk {
                // Arc's ⌘F → Ask: only once the page has no match for what was typed does
                // the bar offer to ask about it instead. Same width as what it replaces.
                AskPill(enabled: true) { askAboutQuery() }
                    .frame(width: Look.findCountWidth + 2 * Look.control + 2 * Look.inset, alignment: .trailing)
                    .transition(.opacity)
            } else {
                Text(settled ? Find.label(index: session.index, count: session.count, query: text) : "")
                    .font(Look.caption).monospacedDigit()
                    .foregroundStyle(miss ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .frame(width: Look.findCountWidth, alignment: .trailing)
                    .accessibilityHidden(true)
                Button { search(forward: false) } label: { Image(systemName: "chevron.up") }
                    .help("Previous Match (\(Keybindings.binding(for: .findPrevious).display))")
                    .accessibilityLabel("Previous Match")
                    .disabled(session.count == 0)
                Button { search(forward: true) } label: { Image(systemName: "chevron.down") }
                    .help("Next Match (\(Keybindings.binding(for: .findNext).display))")
                    .accessibilityLabel("Next Match")
                    .disabled(session.count == 0)
            }
            Button { close() } label: { Image(systemName: "xmark") }
                .help("Close Find Bar").accessibilityLabel("Close Find Bar")
        }
        .buttonStyle(CompactControlStyle(bar: true)).font(Look.caption).foregroundStyle(BarInk.text)
        .padding(.horizontal, Look.rowTrailingInset).padding(.vertical, Look.rowPadding)
        .floatingSurface(.rect(cornerRadius: Look.cardRadius)) {
            $0.floatingGround(.rect(cornerRadius: Look.cardRadius), fill: chromeTheme.barFill)
                .hairline(radius: Look.cardRadius)
        }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        // Dark in Arc style, like the command bar; Mac style follows the appearance.
        .barColorScheme()
        // ⌘F over a bar that is already up re-searches what is in it, so the query the
        // session remembers is what the field opens with — selected, ready to be replaced.
        // Not while you are writing on the page: a search would take the caret from there, for
        // words you may not be after. Return finds them.
        .onAppear {
            // ⌘G opened the bar with a search of its own (`advance`): that stays set.
            if !session.query.isEmpty, tab.editableFocused { session.stepping = true }
            text = session.query
            ready = true
        }
        .animation(Motion.reduced ? nil : Look.quick, value: offersAsk)
        // Live, like every other find bar: each keystroke searches from the top again.
        .onChange(of: text) {
            let stepping = session.stepping && text == session.query
            session.stepping = false
            if !stepping { search(forward: true, fresh: true) }
        }
        .onChange(of: session.taken) { text = session.query }
        .onExitCommand { close() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find on page")
        .accessibilityValue(settled
                            ? Find.spoken(index: session.index, count: session.count, query: text) : "")
        // Ahead of the page, behind a password prompt.
        .accessibilitySortPriority(1)
    }

    /// Whether the bar says so in red. Only on a confirmed miss: WebKit found nothing for this query, or for a start of it (a
    /// longer query cannot match where its prefix did not, so typing on keeps the bar steady).
    /// A count of 0 alone can also mean "not searched yet".
    private var miss: Bool {
        guard session.count == 0, let missed = session.missed, !missed.query.isEmpty,
              missed.document == tab.readingDocumentGeneration else { return false }
        return text.hasPrefix(missed.query)
    }
    /// There is something to say about the page on screen.
    private var settled: Bool { miss || (session.count > 0 && !session.stale) }
    /// Ask on Page is a Max feature with its own switch; with either off, Find is only Find.
    private var offersAsk: Bool {
        maxOn && askOn && miss && !text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The query typed so far becomes the question.
    private func askAboutQuery() {
        session.askDraft = text
        session.asking = true
    }

    private func key(_ k: CommandField.Key) -> Bool {
        switch k {
        case .enter:      if offersAsk { askAboutQuery() } else { search(forward: true) }
        case .shiftEnter: search(forward: false)
        case .escape:     close()
        // Typing is what changes the query; the arrows, Tab and ⌥⌘⌫ belong to the field.
        case .up, .down, .tab, .commandEnter, .forget, .backspace, .dismissCompletion: return false
        }
        return true
    }

    /// Every keystroke starts the search again from the top of the page, which is what
    /// makes ⌘F feel live; Return and the chevrons step through what it found.
    private func search(forward: Bool, fresh: Bool = false) {
        let query = text
        Task {
            guard store.findOpen else { return }
            // A search superseded by the next keystroke returns early; its count is not its own.
            guard await session.run(query, in: tab, forward: forward, fresh: fresh), store.findOpen else { return }
            axAnnounce(Find.spoken(index: session.index, count: session.count, query: query))
        }
    }

    /// Esc, and the × button: the bar goes, and so does the highlight it left on the page —
    /// and the keyboard goes back to the page the bar was searching. See `TabStore.focusPage`.
    private func close() {
        store.findOpen = false
        store.focusPage()
    }
}

// MARK: - Opening it

extension TabStore {
    /// ⌘F, and ⌘G with nothing found yet.
    ///
    /// The Library stands beside the page rather than over it, so find-in-page is still the
    /// answer whenever the keyboard is on the page — which is what makes ⌘F work with the
    /// Library open at all. It means the Library's *own* field only when the keyboard is
    /// already in the panel and that section has a field: on Spaces there is nothing to type
    /// into, and sending ⌘F there would be a dead key.
    package func openFind() {
        if librarySwipeMonitor.intendsOpen(in: self),
           (!libraryOpen || !keyboardOnPage), Library.shared.section.searchable {
            Library.focusSearch()
            return
        }
        guard Find.searchable(active) else { return }
        findOpen = true
        let session = Find.session(for: self)
        session.asking = false
        session.requestFocus()
    }

    /// Whether the first responder is the page rather than the chrome around it. Asked of
    /// AppKit rather than tracked, because every field in the window can take the keyboard
    /// and only one of them is the page.
    var keyboardOnPage: Bool {
        guard let web = active?.existingWeb, let responder = window?.firstResponder as? NSView
        else { return false }
        return responder === web || responder.isDescendant(of: web)
    }
}
