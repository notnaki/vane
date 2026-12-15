import AppKit
import WebKit

/// File ▸ Print… and the page menu's Print: the page's own print operation, not the
/// window's. Reached through `ToolsHooks.printPage`.
@MainActor enum PagePrinting {
    static func run(for web: WKWebView) {
        guard let window = web.window else { return }
        let op = operation(for: web, printInfo: .shared)
        op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    static func operation(for web: WKWebView, printInfo: NSPrintInfo) -> NSPrintOperation {
        let operation = web.printOperation(with: printInfo)
        // WebKit hands back a print view with no size; left alone it prints a blank sheet.
        operation.view?.frame = web.bounds
        return operation
    }
}
