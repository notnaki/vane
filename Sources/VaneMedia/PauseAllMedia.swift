import WebKit
import vane

/// Pause All Media: the before-a-meeting button. Pause only — `pauseAll` pauses every
/// running element in a frame and presses the page's own pause, and never plays, so
/// pressing it again on something already paused does nothing. It talks to each playing
/// frame where it already is: no tab is selected, no window is raised, and a sleeping tab
/// (no web view) is never woken. Picture in Picture is paused through its page like any
/// other player and stays open. Live calls are left alone: a Meet tab is skipped, and the
/// page script skips any element fed by a `MediaStream`.
///
/// ponytail: Web Audio with no media element cannot be paused from here; the toast counts
/// it as still playing rather than pretending. Add a TabAudio-level pause when someone
/// hits that.
@MainActor package enum PauseAllMedia {
    nonisolated static let command = MediaTray.Command.pauseAll
    /// A page's pause handler is page code and may never settle; the toast does not wait on it.
    static let patience: Duration = .seconds(1)

    private final class Run {
        var left: Int
        var paused = Set<UUID>()
        var done = false
        init(_ left: Int) { self.left = left }
    }

    package static func run() {
        let media = MediaState.shared
        let calls = Set(Suspension.allTabs.filter(\.inMeetCall).map(\.id))
        let frames = media.playingFrames.filter { $0.frame.webView != nil && !calls.contains($0.tab) }
        let state = Run(frames.count)
        func finish() {
            guard !state.done else { return }
            state.done = true
            Toasts.show(summary(paused: state.paused, still: stillPlaying().subtracting(calls)), icon: .symbol("pause.circle"))
        }
        guard !frames.isEmpty else { finish(); return }
        for (tab, frame) in frames {
            frame.webView?.callAsyncJavaScript("return await \(MediaTray.command(command));", arguments: [:],
                                               in: frame, in: .page) { result in
                switch result {
                case .success(let reply) where ["element", "session"].contains(reply as? String ?? ""):
                    state.paused.insert(tab)
                case .success: break  // 'none': nothing to pause, the frame's report stays
                case .failure: media.drop(frame, of: tab)  // the frame is gone
                }
                state.left -= 1
                if state.left == 0 { finish() }
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: patience)
            finish()
        }
    }

    /// Recounted after the replies: tabs whose frames still report playing, plus tabs WebKit
    /// says are audible with no reporting frame at all (Web Audio, or a page the script can't see).
    private static func stillPlaying() -> Set<UUID> {
        let media = MediaState.shared
        return Set(media.playingFrames.filter { $0.frame.webView != nil }.map(\.tab))
            .union(TabAudio.playingIDs.filter { media.info(for: $0) == nil })
    }

    nonisolated static func summary(paused: Set<UUID>, still: Set<UUID>) -> String {
        func tabs(_ n: Int) -> String { "\(n) tab\(n == 1 ? "" : "s")" }
        let done = paused.subtracting(still).count
        switch (done, still.count) {
        case (0, 0): return "Nothing is playing"
        case (_, 0): return "Paused \(tabs(done))"
        case (0, let s): return "\(tabs(s)) still playing"
        case (let d, let s): return "Paused \(tabs(d)) · \(tabs(s)) still playing"
        }
    }
}
