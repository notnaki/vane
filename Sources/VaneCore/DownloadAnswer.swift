import Foundation
import ObjectiveC

/// The answer a file waits for when its page has to ask first, for Vane's tabs and installed
/// web apps alike. Kept on WebKit's own object: the decision, then the download.
///
/// WebKit keeps one decision open per frame and drops it when the page goes on, so of a row of
/// files only the last would outlive the question. They go ahead instead, and wait for the
/// answer before they get a place on disk.
@MainActor public final class DownloadAnswer {
    private var value: Bool?
    private var waiting: [@MainActor (Bool) -> Void] = []
    private static var key: UInt8 = 0

    private init() {}

    private func give(_ yes: Bool) {
        value = yes
        let all = waiting
        waiting = []
        all.forEach { $0(yes) }
    }

    /// Settles `decision` (a `WKNavigationAction` or `WKNavigationResponse`) through `done` at
    /// once: with the answer when `ask` has it by then, otherwise by letting it go ahead.
    public static func gate(_ decision: AnyObject, done: (Bool) -> Void,
                            ask: (_ answer: @escaping @MainActor (Bool) -> Void) -> Void) {
        let answer = DownloadAnswer()
        ask { answer.give($0) }
        if let now = answer.value { return done(now) }
        objc_setAssociatedObject(decision, &key, answer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        done(true)
    }

    public static func pass(from decision: AnyObject, to download: AnyObject) {
        guard let answer = objc_getAssociatedObject(decision, &key) as? DownloadAnswer else { return }
        objc_setAssociatedObject(download, &key, answer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Runs `go` at once, unless `download` still waits for its answer.
    public static func wait(_ download: AnyObject, then go: @escaping @MainActor (Bool) -> Void) {
        guard let answer = objc_getAssociatedObject(download, &key) as? DownloadAnswer else { return go(true) }
        if let value = answer.value { go(value) } else { answer.waiting.append(go) }
    }
}
