import SwiftUI
import WebKit
import VisionKit
import QuickLook

/// Per-site page settings Safari keeps too: text size and desktop mode, by host.
enum SitePrefs {
    static let zoomSteps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 3]
    static func zoom(_ url: URL) -> CGFloat {
        (UserDefaults.standard.dictionary(forKey: "pageZoom")?[url.host() ?? ""] as? Double).map { CGFloat($0) } ?? 1
    }
    static func setZoom(_ zoom: CGFloat, for url: URL) {
        var all = UserDefaults.standard.dictionary(forKey: "pageZoom") ?? [:]
        all[url.host() ?? ""] = zoom == 1 ? nil : Double(zoom)
        UserDefaults.standard.set(all, forKey: "pageZoom")
    }
    /// Text only, as the aA menu promises: pages with a mobile viewport ignore `pageZoom`.
    @MainActor static func applyZoom(_ zoom: CGFloat, to web: WKWebView) {
        web.evaluateJavaScript("document.documentElement && (document.documentElement.style.webkitTextSizeAdjust = '\(Int((zoom * 100).rounded()))%')")
    }
    static func desktop(_ url: URL) -> Bool { UserDefaults.standard.stringArray(forKey: "desktopSites")?.contains(url.host() ?? "") == true }
    static func setDesktop(_ on: Bool, for url: URL) {
        guard let host = url.host() else { return }
        var all = Set(UserDefaults.standard.stringArray(forKey: "desktopSites") ?? [])
        if on { all.insert(host) } else { all.remove(host) }
        UserDefaults.standard.set(all.sorted(), forKey: "desktopSites")
    }
}

/// The tab's navigation delegate: files become downloads, a site's desktop mode and text size apply.
@MainActor final class PageDelegate: NSObject, WKNavigationDelegate {
    weak var tab: Tab?
    /// Schemes the page itself loads; any other link (mailto:, tel:, App Store…) goes to its app.
    private static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "javascript", "file"]
    /// WebKit's "allow without trying app links", as Firefox for iOS uses: a tapped YouTube or
    /// Reddit link stays in Vane, as it did before the tab had a navigation delegate.
    private static let allowHere = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2)!

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.allow, preferences) }
        if !Self.webSchemes.contains(url.scheme?.lowercased() ?? "") {
            // A link the person followed opens its app; a page sending itself there (a redirect,
            // a script) has to ask first, as in Safari. Subframes never do.
            if [.linkActivated, .formSubmitted].contains(action.navigationType) {
                UIApplication.shared.open(url)
            } else if action.targetFrame?.isMainFrame != false {
                let ask = UIAlertController(title: "Open in another app?", message: "This page wants to open \(url.scheme ?? "a link") in another app.", preferredStyle: .alert)
                ask.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                ask.addAction(UIAlertAction(title: "Open", style: .default) { _ in UIApplication.shared.open(url) })
                MacBackupImport.present(ask)
            }
            return decisionHandler(.cancel, preferences)
        }
        if action.targetFrame?.isMainFrame != false {
            preferences.preferredContentMode = (tab?.desktop ?? SitePrefs.desktop(url)) ? .desktop : .recommended
        }
        decisionHandler(action.shouldPerformDownload ? .download : Self.allowHere, preferences)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let attachment = ((response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().hasPrefix("attachment")
        decisionHandler(response.isForMainFrame && (attachment || !response.canShowMIMEType) ? .download : .allow)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { began(download, in: webView) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { began(download, in: webView) }
    private func began(_ download: WKDownload, in webView: WKWebView) {
        Downloads.shared.start(download)
        // A tab opened straight onto a file has nothing to show: it goes, as in Safari.
        if webView.backForwardList.currentItem == nil, let tab { tab.onDownloadOnly() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        let zoom = tab?.zoom ?? SitePrefs.zoom(url)
        if zoom != 1 { SitePrefs.applyZoom(zoom, to: webView) }
    }
}

/// Files saved from pages, into Vane's folder in the Files app (On My iPhone › Vane › Downloads).
@MainActor @Observable final class Downloads {
    static let shared = Downloads()
    static let folder = URL.documentsDirectory.appending(path: "Downloads")
    struct Item: Identifiable { let id = UUID(); var name: String; var progress = 0.0; var file: URL?; var failed = false }
    /// The latest one, shown above the bar until it's opened or dismissed.
    var current: Item?
    @ObservationIgnored private var items: [ObjectIdentifier: UUID] = [:]
    @ObservationIgnored private var watches: [ObjectIdentifier: NSKeyValueObservation] = [:]
    @ObservationIgnored private lazy var delegate = DownloadDelegate(self)

    func start(_ download: WKDownload) {
        download.delegate = delegate
        let item = Item(name: download.originalRequest?.url?.lastPathComponent ?? "Download")
        items[ObjectIdentifier(download)] = item.id
        current = item
        watches[ObjectIdentifier(download)] = (download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let value = progress.fractionCompleted
            Task { @MainActor in if self?.current?.id == item.id { self?.current?.progress = value } }
        })
    }

    fileprivate func destination(_ download: WKDownload, suggestedFilename: String) -> URL {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let last = (suggestedFilename as NSString).lastPathComponent
        let name = last.isEmpty || last == "." || last == ".." ? "Download" : last
        var file = Self.folder.appending(path: name), n = 2
        while FileManager.default.fileExists(atPath: file.path) {
            let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            file = Self.folder.appending(path: "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1
        }
        update(download) { $0.name = file.lastPathComponent; $0.file = file }
        return file
    }
    /// Finished or failed: stop watching it.
    fileprivate func end(_ download: WKDownload) {
        watches[ObjectIdentifier(download)] = nil
        items[ObjectIdentifier(download)] = nil
    }
    fileprivate func isCurrent(_ download: WKDownload) -> Bool { items[ObjectIdentifier(download)].map { $0 == current?.id } ?? false }
    fileprivate func update(_ download: WKDownload, _ change: (inout Item) -> Void) {
        guard let id = items[ObjectIdentifier(download)], current?.id == id else { return }
        change(&current!)
    }
}

/// WebKit's download callbacks, kept apart so `Downloads` stays a plain observable model.
private final class DownloadDelegate: NSObject, WKDownloadDelegate {
    weak var downloads: Downloads?
    init(_ downloads: Downloads) { self.downloads = downloads }
    @MainActor func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        downloads?.destination(download, suggestedFilename: suggestedFilename)
    }
    @MainActor func downloadDidFinish(_ download: WKDownload) {
        if downloads?.isCurrent(download) == true { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        downloads?.update(download) { $0.progress = 1 }
        downloads?.end(download)
    }
    @MainActor func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloads?.update(download) { $0.failed = true; $0.file = nil }
        downloads?.end(download)
    }
}

/// The latest download above the bar: progress while it runs, then tap to open it.
struct DownloadPill: View {
    @State private var downloads = Downloads.shared
    @State private var preview: URL?
    var body: some View {
        ZStack { content }.animation(.smooth(duration: 0.3), value: downloads.current?.id)
    }
    @ViewBuilder private var content: some View {
        if let item = downloads.current {
            let done = item.progress >= 1 && item.file != nil
            HStack(spacing: 10) {
                Image(systemName: item.failed ? "exclamationmark.circle" : done ? "doc.fill" : "arrow.down.circle")
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(item.failed ? "Download failed" : done ? "Saved to Downloads · Open" : "Downloading… \(Int(item.progress * 100))%")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button { downloads.current = nil } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                    .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 14).frame(height: 52)
            .glassEffect(.regular, in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { if done { preview = item.file } }
            .quickLookPreview($preview)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Points the camera at a QR code; a link opens, anything else is searched.
struct QRScanner: UIViewControllerRepresentable {
    static var available: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(found: found) }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done, case .barcode(let code) = items.first, let text = code.payloadStringValue else { return }
            done = true
            scanner.stopScanning()
            found(text)
        }
    }
}

/// The page itself as well as its link: Print and Save as PDF from its print formatter, and
/// Add to Home Screen from the web view (iOS offers that only to default-browser apps).
@MainActor func shareItems(_ tab: Tab) -> [Any] { [tab.url, tab.webView.viewPrintFormatter(), tab.webView] }
