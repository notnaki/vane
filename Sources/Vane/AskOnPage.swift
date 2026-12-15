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
@MainActor package final class AskOnPage: ObservableObject {
    package struct Turn: Identifiable, Equatable {
        package let id = UUID()
        package let question: String
        package var answer = ""
        package var pending = true
        package var failed = false

        package init(question: String, answer: String = "", pending: Bool = true, failed: Bool = false) {
            self.question = question
            self.answer = answer
            self.pending = pending
            self.failed = failed
        }
    }

    @Published package var turns: [Turn] = []
    private var page: String?
    private var task: Task<Void, Never>?
    /// The asked-about tab. A new document committing in it ends the conversation.
    private weak var watched: Tab?

    package var busy: Bool { turns.last?.pending == true }

    /// Whether the question was asked; false leaves it with the caller.
    @discardableResult package func ask(_ raw: String, in tab: Tab) -> Bool {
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
                for await element in AIHooks.askStream(text, question, history, isPrivate) {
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

/// Arc's filled Ask pill: the one loud thing on the card, and in the find bar on a miss.
package struct AskPill: View {
    let enabled: Bool
    let action: () -> Void

    package init(enabled: Bool, action: @escaping () -> Void) {
        self.enabled = enabled
        self.action = action
    }

    package var body: some View {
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

extension TabStore {
    /// The command bar's "Ask on Page": the find bar, opened straight into Ask mode.
    func openAsk() {
        guard AIHooks.askOnPage(), Find.searchable(active) else { return }
        let session = Find.session(for: self)
        session.askDraft = ""
        session.asking = true
        findOpen = true
        session.requestFocus()
    }
}
