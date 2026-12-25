import SwiftUI
import vane

extension AIHooks {
    /// Connects `vane`'s AI hooks to the providers here. Called by `installFeatures()`.
    package static func install() {
        enabled = { BrowserAI.enabled }
        askOnPage = { BrowserAI.askOnPage }
        enabledBinding = { BrowserAI.enabledBinding }
        ready = { BrowserAI.ready(for: $0) }
        unavailableReason = { BrowserAI.unavailableReason(for: $0) }
        connection = { BrowserAI.state.connection(for: $0) }
        settingsChanged = { BrowserAI.settingsChanged() }
        shortTitle = { await BrowserAI.shortTitle(for: $0, url: $1, vary: $3, isCurrent: $2) }
        filename = { await BrowserAI.filename(for: $0, pageTitle: $1, sourceURL: $2, isPrivate: $3, content: $4) }
        group = { await BrowserAI.group($0, isPrivate: $1) }
        summarizeStream = { BrowserAI.summarizeStream($0, sentences: $1, isPrivate: $2) }
        askStream = { BrowserAI.askStream(page: $0, question: $1, history: $2, isPrivate: $3, failed: $4) }
        truncate = { AppleAI.truncate($0, limit: $1) }
        isOpaque = { AppleAI.isOpaque($0) }
        sanitize = { AppleAI.sanitize($0) }
        check = { AppleAI.check() }
        providerSettings = { AnyView(AIProviderSettings()) }
        askPanel = { AnyView(AskPanel(session: $0, ask: $1, tab: $2)) }
    }
}
