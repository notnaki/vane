import AppKit
import Network
import WebKit
import XCTest
@testable import vane

@MainActor final class FileUploadTests: XCTestCase {
    private var tab: Tab!
    private var window: NSWindow!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        tab = Tab(isPrivate: true)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.makeKeyAndOrderFront(nil)
    }

    override func tearDown() async throws {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        tab.tearDown()
        window.close()
        tab = nil; window = nil
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the upload fixture", file: file, line: line)
        if !condition() { throw NSError(domain: "UploadFixtureTimeout", code: 1) }
    }

    private func loadInput(_ attributes: String = "") async throws {
        tab.web.loadHTMLString("<title>Upload fixture</title><input id='file' type='file' \(attributes)>",
                              baseURL: URL(string: "https://upload.example"))
        try await wait { self.tab.web.title == "Upload fixture" && !self.tab.web.isLoading }
    }

    private func openPicker() async throws -> NSOpenPanel {
        _ = try await tab.web.evaluateJavaScript("document.getElementById('file').click()")
        try await wait { self.window.attachedSheet != nil }
        return try XCTUnwrap(window.attachedSheet as? NSOpenPanel)
    }

    func testNavigationDismissesOldDocumentPicker() async throws {
        try await loadInput()
        _ = try await openPicker()
        tab.web.loadHTMLString("<title>Next document</title><input id='file' type='file'>", baseURL: nil)
        try await wait { self.window.attachedSheet == nil && self.tab.web.title == "Next document" }
        let panel = try await openPicker()
        panel.cancel(nil)
    }

    func testCommitDismissesPickerOpenedAfterProvisionalNavigation() async throws {
        let server = try SlowUploadServer()
        defer { server.stop() }
        try await wait { server.port != nil }
        let recorder = UploadRecorder(tab: tab)
        tab.web.uiDelegate = recorder
        try await loadInput()
        let port = try XCTUnwrap(server.port)
        let url = URL(string: "http://127.0.0.1:\(port)/next")!
        var navigationStages: [String] = []
        #if DEBUG
        let previousNavigationObserver = tab.navigationStageObserver
        tab.navigationStageObserver = { event in
            previousNavigationObserver?(event)
            guard navigationStages.count < 32 else { return }
            navigationStages.append("\(event.stage){\(event.detail.prefix(256))}")
        }
        defer { tab.navigationStageObserver = previousNavigationObserver }
        #endif
        let navigationReturned = tab.web.load(URLRequest(url: url)) != nil
        do {
            try await wait { self.tab.loading && server.request != nil }
        } catch {
            NativeFixtureDiagnostics.emit("upload held-navigation readiness failed: navigationReturned=\(navigationReturned), tabLoading=\(tab.loading), webLoading=\(tab.web.isLoading), oldDocumentTitleMatches=\(tab.web.title == "Upload fixture"), destinationURLMatches=\(tab.web.url == url), server={\(server.diagnosticSummary)}, navigationStages=\(navigationStages)")
            throw error
        }
        // The old document is still interactive while the HTTP response is held.
        let panel = try await openPicker()
        server.respond()
        try await wait { self.tab.web.title == "Next document" }
        try await wait { self.window.attachedSheet == nil }
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(recorder.results.count, 1)
        let result = try XCTUnwrap(recorder.results.first)
        XCTAssertNil(result)
    }

}

/// Hold the next page until the old document has opened its upload sheet.
@MainActor private final class SlowUploadServer {
    private let listener: NWListener
    private let queueProgress: DispatchSourceTimer
    private var connections: [NWConnection] = []
    private var stopped = false
    var port: UInt16?
    var request: NWConnection?
    private var listenerState = "setup"
    private(set) var acceptedConnections = 0
    private var connectionStateCallbacks = 0
    private var readyConnections = 0
    private var cancelledConnections = 0
    private var queueProgressTicks = 0
    private var lastQueueProgress = ProcessInfo.processInfo.systemUptime
    private var receiveCallbacks = 0
    private var receivedBytes = 0
    private var receiveCompleted = false
    private var receiveError = "none"

    var diagnosticSummary: String {
        let states = connections.prefix(16).map { String(describing: $0.state).prefix(160).description }
        let progressAge = Int(max(0, ProcessInfo.processInfo.systemUptime - lastQueueProgress) * 1_000)
        return "listener=\(listenerState), stopped=\(stopped), accepted=\(acceptedConnections), tracked=\(connections.count), connectionStates=\(states), stateCallbacks=\(connectionStateCallbacks), ready=\(readyConnections), cancelled=\(cancelledConnections), mainQueueTicks=\(queueProgressTicks), mainQueueProgressAgeMS=\(progressAge), receiveCallbacks=\(receiveCallbacks), receivedBytes=\(receivedBytes), receiveCompleted=\(receiveCompleted), receiveError=\(receiveError), requestRecorded=\(request != nil)"
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        queueProgress = DispatchSource.makeTimerSource(queue: .main)
        // Network callbacks use this same queue. A recent tick distinguishes a
        // ready socket with no delivered bytes from a queue that stopped progressing.
        queueProgress.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                self.queueProgressTicks += 1
                self.lastQueueProgress = ProcessInfo.processInfo.systemUptime
            }
        }
        queueProgress.schedule(deadline: .now(), repeating: .milliseconds(100))
        queueProgress.resume()
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.listenerState = String(describing: state).prefix(160).description
                if case .ready = state { self.port = self.listener.port?.rawValue }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped else {
                    connection.cancel()
                    return
                }
                // WebKit can preconnect without sending a request. Own the socket
                // before starting it, even if its receive callback never arrives.
                self.connections.append(connection)
                self.acceptedConnections += 1
                connection.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self else { return }
                        self.connectionStateCallbacks += 1
                        if case .ready = state { self.readyConnections += 1 }
                        if case .cancelled = state { self.cancelledConnections += 1 }
                    }
                }
                connection.start(queue: .main)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
                    let byteCount = data?.count ?? 0
                    let failure = error.map { String(describing: $0).prefix(160).description } ?? "none"
                    Task { @MainActor in
                        guard let self, !self.stopped else { return }
                        self.receiveCallbacks += 1
                        self.receivedBytes += byteCount
                        self.receiveCompleted = complete
                        self.receiveError = failure
                        self.request = connection
                    }
                }
            }
        }
        listener.start(queue: .main)
    }

    func respond() {
        guard !stopped else { return }
        let body = "<title>Next document</title><p>Navigation committed</p>"
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        request?.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        queueProgress.cancel()
        listener.cancel()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        request = nil
    }
}

/// Record actual WebKit answers while forwarding its real parameters and frame to Tab.
@MainActor private final class UploadRecorder: NSObject, WKUIDelegate {
    weak var tab: Tab?
    var parameters: WKOpenPanelParameters?
    var frame: WKFrameInfo?
    var results: [[URL]?] = []
    init(tab: Tab) { self.tab = tab }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        self.parameters = parameters; self.frame = frame
        tab!.webView(webView, runOpenPanelWith: parameters, initiatedByFrame: frame) { urls in
            self.results.append(urls)
            completionHandler(urls)
        }
    }
}
