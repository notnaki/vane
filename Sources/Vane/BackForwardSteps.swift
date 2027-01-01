import WebKit

/// Which entries Back and Forward pass over: Chrome's rule (`NavigationControllerImpl`,
/// "history manipulation intervention"), not WebKit's. A page nobody clicked or typed in that
/// opens another is passed over, so a site can't trap Back; input in a document clears every
/// entry of it. WebKit wants input in the ten seconds before each entry instead, and then
/// passes over the page the entry came from as well.
///
/// WebKit also leaves those entries out of `backForwardList`, so this keeps the whole list,
/// from what WebKit says it added and removed.
@MainActor package final class BackForwardSteps {
    private struct Entry {
        let item: WKBackForwardListItem
        var document: UUID
        var skipped = false
    }
    private var entries: [Entry] = []
    private var document = UUID()
    private var used = false
    /// Vane's own load (the address bar, a bookmark), which says nothing about the page it leaves.
    var ownLoad = false
    private weak var added: WKBackForwardListItem?
    /// The load under way reloads its entry or returns to one, which keeps its document. Any
    /// other that adds no entry put a new page in this one's place (`location.replace`).
    var returning = false
    /// A swipe WebKit is about to take to the wrong entry, and the right one.
    private var swipe: (wrong: WKBackForwardListItem, right: WKBackForwardListItem)?

    /// Where the page on screen is in `entries`. A restored list arrives without a word.
    private func position(in list: WKBackForwardList) -> Int? {
        guard let current = list.currentItem else { return nil }
        if let index = entries.firstIndex(where: { $0.item === current }) { return index }
        entries = list.backList.map { Entry(item: $0, document: UUID()) } + [Entry(item: current, document: document)]
            + list.forwardList.map { Entry(item: $0, document: UUID()) }
        return list.backList.count
    }

    /// Every entry behind or ahead, in the order of `backList` and `forwardList`.
    func all(back: Bool, in list: WKBackForwardList) -> [WKBackForwardListItem] {
        position(in: list).map { (back ? entries[..<$0] : entries[($0 + 1)...]).map(\.item) } ?? []
    }

    package func target(back: Bool, in list: WKBackForwardList) -> WKBackForwardListItem? {
        guard let here = position(in: list) else { return nil }
        return (back ? entries[..<here].last { !$0.skipped } : entries[(here + 1)...].first { !$0.skipped })?.item
    }

    private func mark(_ skipped: Bool) {
        for index in entries.indices where entries[index].document == document { entries[index].skipped = skipped }
    }

    /// A click or a key reached the page.
    package func input() {
        used = true
        mark(false)
    }

    /// The page on screen opened `item`, in itself or as a page about to commit.
    func opened(_ item: WKBackForwardListItem, removed: [WKBackForwardListItem], in list: WKBackForwardList) {
        entries.removeAll { entry in entry.item === item || removed.contains { $0 === entry.item } }
        if entries.isEmpty {
            entries = list.backList.map { Entry(item: $0, document: UUID()) }
            if let last = entries.indices.last { entries[last].document = document }
        }
        if !used, !ownLoad { mark(true) }
        entries.append(Entry(item: item, document: document))
        added = item
        ownLoad = false
    }

    /// A load began, so what the page on screen opened in itself is not what commits.
    func started() { added = nil }

    func committed(in list: WKBackForwardList) {
        defer { added = nil }
        defer { returning = false }
        used = false; ownLoad = false
        guard let here = position(in: list) else { document = UUID(); return }
        if entries[here].item === added || !returning { entries[here] = Entry(item: entries[here].item, document: UUID()) }
        document = entries[here].document
    }

    /// The user is going to `item`. Within the document, its earlier input no longer counts.
    func going(to item: WKBackForwardListItem) {
        swipe = nil
        if entries.contains(where: { $0.item === item && $0.document == document }) { used = false }
    }

    /// WebKit picks a swipe's entry by its own rule. True when it picked the right one, and
    /// when there is none: refused with nothing in its place, WebKit's url would stay on the
    /// page it never went to.
    func swiping(to item: WKBackForwardListItem, in list: WKBackForwardList) -> Bool {
        let right = target(back: all(back: true, in: list).contains { $0 === item }, in: list)
        guard let right, right !== item else { going(to: item); return true }
        swipe = (item, right)
        return false
    }

    /// Whether WebKit may go to `item`; when not, `instead` is where the swipe should go.
    func allows(_ item: WKBackForwardListItem) -> (allowed: Bool, instead: WKBackForwardListItem?) {
        guard let swipe, swipe.wrong === item else { return (true, nil) }
        self.swipe = nil
        return (false, swipe.right)
    }
}

/// WebKit's private word on its list (`WKNavigationDelegatePrivate`).
extension Tab {
    @objc(_webView:backForwardListItemAdded:removed:)
    func webView(_ web: WKWebView, backForwardListItemAdded item: WKBackForwardListItem?, removed: [WKBackForwardListItem]?) {
        // Without `item`, only removed: the whole list goes, and comes back by itself.
        guard web === existingWeb, let item else { return }
        (web as? LinkContextWebView)?.steps.opened(item, removed: removed ?? [], in: web.backForwardList)
        stepsChanged(in: web)
    }

    @objc(_webView:shouldGoToBackForwardListItem:inPageCache:completionHandler:)
    func webView(_ web: WKWebView, shouldGoTo item: WKBackForwardListItem, inPageCache: Bool,
                 completionHandler: @escaping (Bool) -> Void) {
        guard let view = web as? LinkContextWebView else { completionHandler(true); return }
        let answer = view.steps.allows(item)
        completionHandler(answer.allowed)
        guard let instead = answer.instead else { return }
        // Once WebKit has dropped its own step.
        DispatchQueue.main.async { [weak self] in
            guard let self, existingWeb === view else { return }
            _ = view.go(to: instead)
        }
    }

    /// WebKit announces its own `canGoBack`, which follows its own rule.
    func stepsChanged(in web: WKWebView) {
        guard web === existingWeb else { return }
        if canGoBack != web.canGoBack { canGoBack = web.canGoBack }
        if canGoForward != web.canGoForward { canGoForward = web.canGoForward }
    }
}

/// For what Vane asks a page by itself. `evaluateJavaScript` runs as a click of its own and
/// then clears the user's, so a check run between a click and what the page does about it
/// made WebKit call that the page's own doing: blocked pop-ups, and entries Back passed over.
extension WKWebView {
    package typealias QuietReply = @MainActor @Sendable (Result<Any, any Error>) -> Void

    package func evaluateQuietly(_ script: String, frame: WKFrameInfo? = nil, in world: WKContentWorld,
                                 completionHandler: @escaping QuietReply) {
        let quiet = NSSelectorFromString("_evaluateJavaScript:withSourceURL:inFrame:inContentWorld:withUserGesture:completionHandler:")
        guard responds(to: quiet), let method = method(for: quiet) else {
            evaluateJavaScript(script, in: frame, in: world, completionHandler: completionHandler)
            return
        }
        typealias Call = @convention(c) (WKWebView, Selector, NSString, NSURL?, WKFrameInfo?, WKContentWorld, Bool,
                                         @escaping @convention(block) (Any?, NSError?) -> Void) -> Void
        unsafeBitCast(method, to: Call.self)(self, quiet, script as NSString, nil, frame, world, false) {
            Self.reply($0, $1, to: completionHandler)
        }
    }

    package func callQuietly(_ body: String, arguments: [String: Any] = [:], frame: WKFrameInfo? = nil, in world: WKContentWorld,
                             completionHandler: @escaping QuietReply) {
        // Not `_callAsyncJavaScript:…withUserGesture:…`: macOS 26 has no such call, and the public one
        // used in its place cleared the click. This is what both end in, on 26 and 27.
        let quiet = NSSelectorFromString("_evaluateJavaScript:asAsyncFunction:withSourceURL:withArguments:forceUserGesture:inFrame:inWorld:completionHandler:")
        guard responds(to: quiet), let method = method(for: quiet) else {
            callAsyncJavaScript(body, arguments: arguments, in: frame, in: world, completionHandler: completionHandler)
            return
        }
        typealias Call = @convention(c) (WKWebView, Selector, NSString, Bool, NSURL?, NSDictionary, Bool, WKFrameInfo?, WKContentWorld,
                                         @escaping @convention(block) (Any?, NSError?) -> Void) -> Void
        unsafeBitCast(method, to: Call.self)(self, quiet, body as NSString, true, nil, arguments as NSDictionary, false, frame, world) {
            Self.reply($0, $1, to: completionHandler)
        }
    }

    package func evaluatedQuietly(_ script: String, in world: WKContentWorld) async -> Any? {
        await withCheckedContinuation { (waiting: CheckedContinuation<Any?, Never>) in
            evaluateQuietly(script, in: world) { Self.resume(waiting, $0) }
        }
    }

    package func calledQuietly(_ body: String, in world: WKContentWorld) async -> Any? {
        await withCheckedContinuation { (waiting: CheckedContinuation<Any?, Never>) in
            callQuietly(body, in: world) { Self.resume(waiting, $0) }
        }
    }

    private static func resume(_ waiting: CheckedContinuation<Any?, Never>, _ result: Result<Any, any Error>) {
        nonisolated(unsafe) let value = try? result.get()
        waiting.resume(returning: value)
    }

    private nonisolated static func reply(_ value: Any?, _ error: NSError?, to answer: @escaping QuietReply) {
        nonisolated(unsafe) let value = value
        MainActor.assumeIsolated {
            if let error { answer(.failure(error)) } else { answer(.success(value ?? NSNull())) }
        }
    }
}
