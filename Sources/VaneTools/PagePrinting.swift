import AppKit
import WebKit
import vane

/// File ▸ Print… and the page menu's Print: the page's own print operation, not the
/// window's. Reached through `ToolsHooks.printPage`.
@MainActor package enum PagePrinting {
    static func run(for web: WKWebView) {
        guard let window = web.window else { return }
        let op = operation(for: web, printInfo: .shared)
        op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    /// A page's own `print()`. The page stands still until the panel is answered, so `done`
    /// runs exactly once, at once where no panel can go up.
    static func run(for tab: Tab, web: WKWebView, frame: AnyObject, done: @escaping @MainActor () -> Void) {
        let selector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
        let memory = CertificateTrust.memory(for: tab)
        // A page printing in a loop would hold its window for good: the next panel takes a
        // click or a key press after the last one closed.
        guard tab.existingWeb === web, let window = web.window, window.isVisible, !web.isOutOfSight,
              window.attachedSheet == nil, !CertificateTrust.refused("print", memory: memory), web.responds(to: selector),
              let operation = web.perform(selector, with: NSPrintInfo.shared, with: frame)?
                  .takeUnretainedValue() as? NSPrintOperation else { done(); return }
        operation.view?.frame = web.bounds
        let ended = Ended {
            waiting.remove(tab.id)
            CertificateTrust.refuse("print", memory: memory)
            done()
        }
        waiting.insert(tab.id)
        operation.runModal(for: window, delegate: ended, didRun: #selector(Ended.printOperationDidRun(_:success:contextInfo:)),
                           contextInfo: Unmanaged.passRetained(ended).toOpaque())
    }

    /// The tabs whose page is waiting for its print panel.
    package private(set) static var waiting: Set<UUID> = []

    private final class Ended: NSObject {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        @MainActor @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
            run()
            // AppKit does not keep its delegate, so this one kept itself.
            if let contextInfo { Unmanaged<Ended>.fromOpaque(contextInfo).release() }
        }
    }

    static func operation(for web: WKWebView, printInfo: NSPrintInfo) -> NSPrintOperation {
        let operation = web.printOperation(with: printInfo)
        // WebKit hands back a print view with no size; left alone it prints a blank sheet.
        operation.view?.frame = web.bounds
        return operation
    }
}
