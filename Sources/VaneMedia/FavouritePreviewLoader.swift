import AppKit
import WebKit
import vane

@MainActor final class FavouriteIdentityProbe {
    private var continuation: CheckedContinuation<String?, Never>?
    private var timeout: Task<Void, Never>?
    private func finish(_ value: String?) {
        guard let continuation else { return }
        self.continuation = nil; timeout?.cancel(); timeout = nil
        continuation.resume(returning: value?.isEmpty == false ? value : nil)
    }
    static func extraction(_ web: WKWebView, service: FavouritePreviewService) async -> FavouritePreviewResult {
        let adapter = DOMFavouritePreviewAdapter(service: service)
        guard let raw = await read(web, script: "JSON.stringify(\(adapter.script), (k, x) => typeof x === 'string' ? x.toWellFormed() : x)"),
              let value = try? JSONDecoder().decode(FavouritePreviewExtraction.self, from: Data(raw.utf8)) else { return .unavailable }
        return adapter.parse(value)
    }
    static func read(_ web: WKWebView, script: String) async -> String? {
        let probe = FavouriteIdentityProbe()
        return await withCheckedContinuation { continuation in
            probe.continuation = continuation
            // A limit must not wait its turn behind the work it limits, so it keeps its own priority.
            probe.timeout = Task(priority: .userInitiated) { @MainActor in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                probe.finish(nil)
            }
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                switch result { case .success(let value): probe.finish(value as? String); case .failure: probe.finish(nil) }
            }
        }
    }
}

@MainActor final class FavouriteWebLoader: NSObject, FavouritePreviewLoading, WKNavigationDelegate, WKUIDelegate {
    private var web: WKWebView?
    private var host: PreviewHostWindow?
    private var context: FavouritePreviewContext?
    private var continuation: CheckedContinuation<FavouritePreviewResult, Never>?
    private var deadline: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var generation = 0
    private var reads = 0
    private var finished = false
    private var polling = false
    private var previous: FavouritePreviewResult?
    /// The hidden page only reads DOM text, so skip images, fonts and media to cut its bandwidth.
    /// ponytail: compiled once on first use; that first preview loads unblocked rather than waiting.
    private static var lean: WKContentRuleList?
    private static let leanRules: Void = {
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "vane.favouritePreview.lean",
            encodedContentRuleList: #"[{"trigger":{"url-filter":".*","resource-type":["image","media","font"]},"action":{"type":"block"}}]"#
        ) { list, _ in Task { @MainActor in FavouriteWebLoader.lean = list } }
    }()

    func load(_ context: FavouritePreviewContext) async -> FavouritePreviewResult {
        cancel()
        self.context = context
        let cfg = Tab.configuration(isPrivate: false, profileID: context.profileID)
        cfg.webExtensionController = nil
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        _ = Self.leanRules
        if let lean = Self.lean { cfg.userContentController.add(lean) }
        let web = WKWebView(frame: NSRect(origin: .zero, size: Previews.viewport), configuration: cfg)
        web.customUserAgent = ActAsChrome.userAgent(for: context.entryURL, profileID: context.profileID, isPrivate: false)
        web.navigationDelegate = self; web.uiDelegate = self
        self.web = web; host = PreviewHostWindow(content: web)
        let ticket = generation
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                deadline = Task(priority: .userInitiated) { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    guard let self, self.generation == ticket else { return }
                    self.finish(.unavailable)
                }
                web.load(URLRequest(url: context.entryURL))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.generation == ticket else { return }
                self.cancel()
            }
        }
    }
    func cancel() { finish(.unavailable) }
    private func finish(_ result: FavouritePreviewResult) {
        generation += 1
        deadline?.cancel(); deadline = nil; retry?.cancel(); retry = nil
        web?.stopLoading(); web?.navigationDelegate = nil; web?.uiDelegate = nil
        // Retire the page, including timers/media, instead of leaving a hidden service polling.
        web?.load(URLRequest(url: URL(string: "about:blank")!))
        host?.orderOut(nil); host?.contentView = nil; host?.close(); host = nil; web = nil
        context = nil; reads = 0; finished = false; polling = false; previous = nil
        let pending = continuation; continuation = nil; pending?.resume(returning: result)
    }
    // Read as soon as the document is parsed instead of waiting for every subresource.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { if webView === web, !polling { extract() } }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        // After the full load, unrecognised pages give up after ~2.4 s rather than the 8 s deadline.
        finished = true; reads = 0
        if !polling { extract() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if webView === web { finish(.unavailable) } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if webView === web { finish(.unavailable) } }
    private func extract() {
        guard let web, let context, continuation != nil, !finished || reads < 48 else { finish(.unavailable); return }
        reads += 1; polling = true
        let ticket = generation, adapter = DOMFavouritePreviewAdapter(service: context.service)
        // Well-formed strings, as in `extraction`: a lone surrogate (a snippet cut mid-emoji)
        // makes the whole result unreadable.
        web.evaluateJavaScript("JSON.stringify(\(adapter.script), (k, x) => typeof x === 'string' ? x.toWellFormed() : x)",
                               in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.generation == ticket else { return }
            var parsed = FavouritePreviewResult.unavailable
            if case .success(let value) = result, let raw = value as? String,
               let extraction = try? JSONDecoder().decode(FavouritePreviewExtraction.self, from: Data(raw.utf8)) {
                parsed = adapter.parse(extraction)
            }
            // Google's apps render after parsing and may fill lists in batches or draw the account
            // header late: before the full load, only a list seen twice in a row and never a sign-out counts.
            if context.service != .github, !self.finished {
                if parsed == .signedOut || (parsed != .unavailable && parsed != self.previous) {
                    self.previous = parsed; parsed = .unavailable
                }
            }
            if parsed != .unavailable { self.finish(parsed); return }
            self.retry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, self.generation == ticket else { return }
                self.extract()
            }
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let context else { decisionHandler(.cancel); return }
        guard url.scheme == "https" else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame != false {
            if url.host == "accounts.google.com" || (context.service == .github && url.host == "github.com" && url.path == "/login") {
                decisionHandler(.cancel); finish(.signedOut); return
            }
            guard url.host == context.service.host, action.targetFrame != nil,
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
                decisionHandler(.cancel); finish(.unavailable); return
            }
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        guard Self.acceptsResponse(isMainFrame: response.isForMainFrame,
                                   canShowMIMEType: response.canShowMIMEType,
                                   statusCode: (response.response as? HTTPURLResponse)?.statusCode) else {
            decisionHandler(.cancel); finish(.unavailable); return
        }
        decisionHandler(.allow)
    }
    static func acceptsResponse(isMainFrame: Bool, canShowMIMEType: Bool, statusCode: Int?) -> Bool {
        // Auxiliary frames (including Google's cookie rotation page) can fail while
        // the main service document remains readable. Only that document owns the load.
        !isMainFrame || (canShowMIMEType && (statusCode.map { (200..<400).contains($0) } ?? true))
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) { completionHandler() }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) { completionHandler(false) }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) { completionHandler(nil) }
    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    #endif
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}
