import PDFKit
import SwiftUI
import WebKit

// MARK: - The conversation

/// Arc's ⌘F → Ask: free-form questions about the page in front of you, answered from its
/// text. One conversation per window, held by the find session; it is cleared when the bar
/// closes, the window switches tabs, or a new document commits in the asked-about tab.
///
/// Page text comes from `Reader.extract`, the summarizer's extraction, and where there is no
/// article to speak of (a dashboard, a listing, a results page) from the page as it reads.
@MainActor package final class AskOnPage: ObservableObject {
    package struct Turn: Identifiable, Equatable {
        package let id = UUID()
        package let question: String
        package var answer = ""
        package var pending = true
        package var failed = false
        /// Why, when the AI provider said so.
        package var reason: String?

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
        let turn = Turn(question: question), id = turn.id
        turns.append(turn)
        let isPrivate = tab.isPrivate
        task = Task { [weak self] in
            var answer = ""
            let text = await Self.text(of: web)
            if !text.isEmpty {
                let failed: @MainActor (String) -> Void = { [weak self] reason in
                    guard let self, let at = self.turns.firstIndex(where: { $0.id == id }) else { return }
                    self.turns[at].reason = reason
                }
                for await element in AIHooks.askStream(text, question, history, isPrivate, failed) {
                    guard let self, !Task.isCancelled else { return }
                    answer = element.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.update { $0.answer = answer }
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.update { $0.pending = false; $0.failed = answer.isEmpty }
            axAnnounce(answer.isEmpty ? self.turns.last?.reason ?? "No answer" : answer)
        }
        return true
    }

    /// The article where there is one, else everything the page shows, a PDF's text included.
    static func text(of web: WKWebView) async -> String {
        let article = await ReaderHooks.extract(web)
        let read = article.map { $0.title + "\n\n" + Reader.plainText($0.nodes) } ?? ""
        let text = read.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Reader.isEnough(words: article?.words ?? 0) else { return text }
        // The model is given less than this of it (`AppleAI.inputBudget`).
        let js = "const t = document.body?.innerText ?? ''; return t.trim() && (document.title + '\\n\\n' + t).slice(0, \(textLimit))"
        var shown = (try? await web.callAsyncJavaScript(js, contentWorld: .vane)) as? String ?? ""
        if shown.isEmpty { shown = await pdfText(of: web) ?? "" }
        return shown.count > text.count ? shown : text
    }
    package nonisolated static let textLimit = 20_000

    /// WebKit draws a PDF without putting its words in the page, so they come from the file.
    /// ponytail: no OCR; a scan or one that needs its password has no text here. At most `most`
    /// characters, from one page for every 400 of them (the first 50 pages by default).
    package static func pdfText(of web: WKWebView, most: Int = textLimit) async -> String? {
        let itself = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")   // as `PageSaving`
        guard web.responds(to: itself) else { return nil }
        let bytes: Data? = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let reply: @convention(block) (NSData?, NSError?) -> Void = { data, _ in
                continuation.resume(returning: data.map { $0 as Data })
            }
            web.perform(itself, with: unsafeBitCast(reply, to: AnyObject.self))
        }
        guard let bytes else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> String? in Self.pdfText(bytes, most: most) }.value
    }

    nonisolated static func pdfText(_ bytes: Data, most: Int = textLimit) -> String? {
        guard bytes.prefix(1_024).range(of: Data("%PDF-".utf8)) != nil,
              let document = PDFDocument(data: bytes), !document.isLocked else { return nil }
        var text = ""
        for index in 0..<min(document.pageCount, most / 400) where text.count < most {
            text += (document.page(at: index)?.string ?? "") + "\n"
        }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(most))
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
