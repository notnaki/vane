import WebKit

/// WKUserContentController retains its handlers, and the handler here is the Tab that owns
/// the web view that owns the controller. Break the cycle.
package final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    package init(_ target: WKScriptMessageHandler) { self.target = target }
    package func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}
