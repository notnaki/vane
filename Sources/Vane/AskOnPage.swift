import SwiftUI
import WebKit

// MARK: - The conversation

/// Arc's ⌘F → Ask: free-form questions about the page in front of you, answered from its
/// text. One conversation per window, held by the find session; it is cleared when the bar
/// closes, the window switches tabs, or a new document commits in the asked-about tab.
///
/// ponytail: page text comes from `Reader.extract`, the summarizer's extraction. Ceiling: a
/// page Reader reads poorly (a dashboard, a listing) gets a poor answer. Upgrade path is a
/// whole-body fallback when the extraction is thin.
@MainActor final class AskOnPage: ObservableObject {
    struct Turn: Identifiable, Equatable {
        let id = UUID()
        let question: String
        var answer = ""
        var pending = true
        var failed = false
    }

    @Published var turns: [Turn] = []
    private var page: String?
    private var task: Task<Void, Never>?
    /// The asked-about tab. A new document committing in it ends the conversation.
    private weak var watched: Tab?

    var busy: Bool { turns.last?.pending == true }

    /// What stops a question being asked at all, in the words the panel shows; nil when it
    /// can be asked. Same gates as page summaries: the master switch, the feature's route,
    /// and no cloud connection in a private window.
    static func blocker(isPrivate: Bool) -> String? {
        guard BrowserAI.enabled else { return "Turn on Max to ask questions about pages." }
        if let reason = BrowserAI.unavailableReason(for: .askOnPage) { return reason }
        if isPrivate, BrowserAI.state.connection(for: .askOnPage) != nil {
            return "Cloud AI is never used in private windows. Choose Apple (On Device) for Ask on Page to use it here."
        }
        return nil
    }

    /// Whether the question was asked; false leaves it with the caller.
    @discardableResult func ask(_ raw: String, in tab: Tab) -> Bool {
        let question = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !busy, let web = tab.existingWeb else { return false }
        // The commit hook ends the conversation when a new document arrives; hash links,
        // pushState, replaceState and links that become downloads keep the page.
        let key = tab.id.uuidString + " " + String(describing: ObjectIdentifier(web))
        if page != key {
            reset(); page = key
            watched = tab
            tab.documentCommitHooks[ObjectIdentifier(self)] = { [weak self] in self?.reset() }
        }
        let history = turns.filter { !$0.failed && !$0.answer.isEmpty }.map { (question: $0.question, answer: $0.answer) }
        turns.append(Turn(question: question))
        let isPrivate = tab.isPrivate
        task = Task { [weak self] in
            var answer = ""
            if let e = await Reader.extract(from: web) {
                let text = (e.title + "\n\n" + Reader.plainText(e.nodes)).trimmingCharacters(in: .whitespacesAndNewlines)
                for await element in BrowserAI.askStream(page: text, question: question, history: history, isPrivate: isPrivate) {
                    guard let self, !Task.isCancelled else { return }
                    answer = element.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.update { $0.answer = answer }
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.update { $0.pending = false; $0.failed = answer.isEmpty }
            axAnnounce(answer.isEmpty ? "No answer" : answer)
        }
        return true
    }

    private func update(_ change: (inout Turn) -> Void) {
        guard !turns.isEmpty else { return }
        change(&turns[turns.count - 1])
    }

    func reset() {
        task?.cancel(); task = nil
        watched?.documentCommitHooks[ObjectIdentifier(self)] = nil; watched = nil
        turns = []; page = nil
    }
}

// MARK: - The panel

/// Ask on Page, in the find bar's floating slot: from the command bar, or from Find's Ask
/// pill once a query has no match. ⌘F goes back to Find. Return asks, Escape closes.
struct AskPanel: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject var store: TabStore
    @ObservedObject var session: Find
    @ObservedObject var ask: AskOnPage
    @ObservedObject var tab: Tab
    @AppStorage("aiSettingsRevision", store: .vane) private var revision = 0
    @AppStorage("appleAI", store: .vane) private var enabled = false
    @State private var text = ""
    @State private var ready = false
    /// Keychain-backed, so computed on appear and settings changes rather than per body —
    /// the body redraws on every streamed snapshot.
    @State private var blocker: String?
    /// The find row's width: the conversation above it wraps to this.
    @State private var rowWidth: CGFloat?
    private var hasBody: Bool { blocker != nil || !ask.turns.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Laid out once the row has been measured, so the text never wraps to a guess.
            if let rowWidth { Group {
                if let blocker {
                    VStack(alignment: .leading, spacing: Look.inset) {
                        Text(blocker).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Open Max Settings") { SettingsWindow.show(tab: "max") }
                            .buttonStyle(.link)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
                } else if !ask.turns.isEmpty {
                    // Arc's answer card: the question as its heading, the answer under it.
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                ForEach(ask.turns) { turn in
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(turn.question).fontWeight(.semibold).foregroundStyle(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if turn.failed {
                                            Text("No answer. The page may have too little text, or AI is busy. Try again.")
                                                .foregroundStyle(.secondary)
                                        } else if turn.answer.isEmpty {
                                            AskSkeleton()
                                        } else {
                                            Text(Self.rendered(turn.answer))
                                                .font(Look.Typography.secondary.font).lineSpacing(3)
                                                .foregroundStyle(.primary.opacity(0.85))
                                                .textSelection(.enabled)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(turn.id)
                                    .transition(.opacity)
                                }
                            }
                        }
                        .frame(maxHeight: 280)
                        .fixedSize(horizontal: false, vertical: true)
                        // Every streamed token lands here: follow it without animating the scroll.
                        .onChange(of: ask.turns) { Motion.instant { proxy.scrollTo(ask.turns.last?.id, anchor: .bottom) } }
                    }
                    .transition(.opacity)
                }
            }
            // Never wider than the find row below it, so the card is the find bar grown taller.
            .frame(width: rowWidth - 2 * Look.rowTrailingInset, alignment: .leading)
            .padding(.horizontal, Look.rowTrailingInset).padding(.top, hasBody ? 10 : 0) }
            // The find bar's own row, slot for slot: icon, field, the Ask pill where the count
            // and arrows sit, close. Same frames and padding, so swapping bars moves nothing.
            HStack(spacing: Look.inset) {
                ZStack {
                    Image(systemName: "magnifyingglass").hidden()
                    Image(systemName: "sparkles")
                }
                .font(Look.caption).foregroundStyle(.secondary)
                field
                askButton
                    .frame(width: Look.findCountWidth + 2 * Look.control + 2 * Look.inset, alignment: .trailing)
                closeButton
            }
            .padding(.horizontal, Look.rowTrailingInset).padding(.vertical, Look.rowPadding)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
        }
        .fixedSize()
        .animation(Motion.reduced ? nil : Look.quick, value: phases)
        .animation(Motion.reduced ? nil : Look.quick, value: blocker)
        .buttonStyle(CompactControlStyle(bar: true)).font(Look.caption).foregroundStyle(Look.barText)
        .background(chromeTheme.barFill, in: .rect(cornerRadius: Look.cardRadius))
        .background(Look.barMaterial, in: .rect(cornerRadius: Look.cardRadius))
        .hairline(radius: Look.cardRadius)
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .environment(\.colorScheme, .dark)
        .onAppear {
            blocker = AskOnPage.blocker(isPrivate: tab.isPrivate)
            // Arrived from the find bar's Ask pill: the query is the question.
            text = session.askDraft
            session.askDraft = ""
            ready = true
            if !text.isEmpty { submit() }
        }
        .onChange(of: revision) { blocker = AskOnPage.blocker(isPrivate: tab.isPrivate) }
        .onChange(of: enabled) { blocker = AskOnPage.blocker(isPrivate: tab.isPrivate) }
        .onExitCommand { close() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ask on Page")
        .accessibilitySortPriority(1)
    }

    private func key(_ k: CommandField.Key) -> Bool {
        switch k {
        case .enter, .shiftEnter, .commandEnter: submit()
        case .escape: close()
        case .up, .down, .tab, .forget, .backspace, .dismissCompletion: return false
        }
        return true
    }

    private func submit() {
        guard blocker == nil, !ask.busy else { return }
        let question = text
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if ask.ask(question, in: tab) { text = "" }
    }

    private var field: some View {
        ZStack {
            Color.clear
            if ready {
                CommandField(text: $text, prompt: "Ask a question…",
                             selectAll: true, label: "Ask on Page",
                             hint: "Return asks the question. Escape closes the bar.",
                             font: Look.Typography.secondary.native,
                             focusRequest: session.focusRequest, onKey: key)
            }
        }
        .frame(width: Look.findFieldWidth, height: Look.control)
    }

    private var askButton: some View {
        AskPill(enabled: blocker == nil && !ask.busy && !text.trimmingCharacters(in: .whitespaces).isEmpty) { submit() }
    }

    private var closeButton: some View {
        Button { close() } label: { Image(systemName: "xmark") }
            .help("Close").accessibilityLabel("Close Ask on Page")
    }

    /// Models answer in Markdown: bold, code and links render; block syntax stays as text.
    private static func rendered(_ answer: String) -> AttributedString {
        (try? AttributedString(markdown: answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(answer)
    }

    /// What the panel animates: turns arriving and settling, not each streamed token.
    private var phases: [Bool] { ask.turns.flatMap { [$0.pending, $0.failed] } }

    private func close() {
        store.findOpen = false
        store.focusPage()
    }
}

/// Arc's filled Ask pill: the one loud thing on the card, and in the find bar on a miss.
struct AskPill: View {
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("Ask").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(.white, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        // Arc's pill only shows when there is something to ask: a dimmed white block on the
        // dark bar reads as broken, not as disabled. Hidden, not removed, so nothing shifts.
        .opacity(enabled ? 1 : 0)
        .animation(Motion.reduced ? nil : Look.quick, value: enabled)
        .disabled(!enabled)
        .accessibilityHidden(!enabled)
        .help("Ask on Page").accessibilityLabel("Ask on Page")
    }
}

/// Arc's placeholder while an answer is on its way: a short grey bar that breathes.
private struct AskSkeleton: View {
    @State private var dim = false
    var body: some View {
        RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.14))
            .frame(width: 104, height: 8)
            .opacity(dim ? 0.45 : 1)
            .padding(.vertical, 4)
            .onAppear {
                guard !Motion.reduced else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever()) { dim = true }
            }
            .accessibilityLabel("Reading the page")
    }
}

extension TabStore {
    /// The command bar's "Ask on Page": the find bar, opened straight into Ask mode.
    func openAsk() {
        guard BrowserAI.askOnPage, Find.searchable(active) else { return }
        let session = Find.session(for: self)
        session.askDraft = ""
        session.asking = true
        findOpen = true
        session.requestFocus()
    }
}
