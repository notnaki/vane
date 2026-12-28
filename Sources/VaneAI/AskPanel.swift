import SwiftUI
import vane

// Ask on Page's panel, shown in the find bar's slot (Sources/Vane/Find.swift, through
// `AIHooks.askPanel`). The conversation it observes, `AskOnPage`, stays in vane with the
// find session that owns it.

extension AskOnPage {
    /// What stops a question being asked at all, in the words the panel shows; nil when it
    /// can be asked. Same gates as page summaries: the master switch, the feature's route,
    /// and no cloud connection in a private window.
    static func blocker(isPrivate: Bool) -> String? {
        guard AIHooks.enabled() else { return "Turn on Max to ask questions about pages." }
        guard AIHooks.askOnPage() else { return "Turn on Ask on Page in Max to ask questions about pages." }
        if let reason = AIHooks.unavailableReason(.askOnPage) { return reason }
        if isPrivate, AIHooks.connection(.askOnPage) != nil {
            return "Cloud AI is never used in private windows. Choose Apple (On Device) for Ask on Page to use it here."
        }
        return nil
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
    @AppStorage("askOnPage", store: .vane) private var askOn = true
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
                                            Text(turn.reason ?? "No answer. The page may have too little text, or AI is busy. Try again.")
                                                .fixedSize(horizontal: false, vertical: true)
                                                .foregroundStyle(.secondary)
                                        } else if turn.answer.isEmpty {
                                            AskSkeleton()
                                        } else {
                                            Text(Self.rendered(turn.answer))
                                                .font(Look.Typography.secondary.font).lineSpacing(3)
                                                .foregroundStyle(.primary.opacity(0.85))
                                                .textSelection(.enabled)
                                                // Opens like a link on a page.
                                                .environment(\.openURL, OpenURLAction { url in
                                                    ExternalApps.openFromAnswer(url, tab: tab, in: store)
                                                    return .handled
                                                })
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
                .accessibilityHidden(true)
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
        // Mac style: Liquid Glass and label ink, like the find bar (vane's `BarInk` is
        // internal to it), following Light and Dark Mode.
        .buttonStyle(CompactControlStyle(bar: true)).font(Look.caption)
        .foregroundStyle(Look.mac ? Color(nsColor: .labelColor) : Look.barText)
        .floatingSurface(.rect(cornerRadius: Look.cardRadius)) {
            $0.floatingGround(.rect(cornerRadius: Look.cardRadius), fill: chromeTheme.barFill)
                .hairline(radius: Look.cardRadius)
        }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .transformEnvironment(\.colorScheme) { if !Look.mac { $0 = .dark } }
        .onAppear {
            blocker = AskOnPage.blocker(isPrivate: tab.isPrivate)
            // Arrived from the find bar's Ask pill: the query is the question.
            text = session.askDraft
            session.askDraft = ""
            ready = true
            if !text.isEmpty { submit() }
        }
        .onChange(of: revision) { blocker = AskOnPage.blocker(isPrivate: tab.isPrivate) }
        .onChange(of: [enabled, askOn]) { blocker = AskOnPage.blocker(isPrivate: tab.isPrivate) }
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

/// Arc's placeholder while an answer is on its way: a short grey bar that breathes.
private struct AskSkeleton: View {
    @State private var dim = false
    var body: some View {
        RoundedRectangle(cornerRadius: 3).fill(Look.mac ? Color(nsColor: .labelColor).opacity(0.1) : .white.opacity(0.14))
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
