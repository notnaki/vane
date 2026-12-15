import SwiftUI

/// Arc's "Quit Arc?": a card over the window with the app's icon, the question, and three
/// answers — Quit (⏎), Cancel (⎋), and Quit without being asked again. It replaces the
/// hold-⌘Q toast, which asked for a gesture nobody could see and quit on a clock nobody
/// could trust; a question with a default button is answered by the same ⌘Q-then-⏎ people
/// already do, and cannot be missed.
///
/// The dark glass card sits *in* the window that asked, on a scrim that dims and blurs the
/// page, so the question reads as part of the window rather than a
/// second one floating over it. No sheet: a sheet hangs off a title bar and Vane's windows
/// have none to hang it from. When open windows are minimized and there is no key window,
/// or the window has a sheet of its own up, a plain borderless panel stands in.
///
/// ponytail: `runModal(for:)` on the host window, so the answer comes back as a value and
/// `applicationShouldTerminate` stays a straight line. The scrim swallows every click and
/// key that is not one of the three answers.
@MainActor package enum QuitDialog {
    package enum Answer { case quit, quitForever, cancel }

    /// Whether the question is on screen right now. `applicationShouldTerminate` asks this
    /// before anything else, because every other way out of it ends in a terminate — see
    /// `QuitAsk.refuses`.
    private(set) static var isUp = false

    static func ask(over host: NSWindow?) -> Answer {
        isUp = true
        Feel02PressMonitor.quitDialogDidOpen()
        defer { isUp = false }
        // The card itself is VaneTools' (`QuitPrompt`).
        return ToolsHooks.quitDialog(host)
    }
}

extension CIContext {
    /// Shared by the captures taken on the main thread as a window question opens. A fresh
    /// context sets up its GPU pipeline each time: 15–60 ms before the first frame of the
    /// dialog, against effectively nothing for a reused one. Core Image contexts are
    /// thread-safe and meant to be kept.
    package static let vane = CIContext()
}
