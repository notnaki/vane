// Hooks into VaneAI (AI providers), filled by `AIHooks.install()` there. See docs/agents/modules.md.
import SwiftUI

@MainActor package enum AIHooks {
    package static var enabled: () -> Bool = { false }
    package static var askOnPage: () -> Bool = { false }
    package static var enabledBinding: () -> Binding<Bool> = { .constant(false) }
    package static var ready: (AIFeature) -> Bool = { _ in false }
    package static var unavailableReason: (AIFeature) -> String? = { _ in "AI is unavailable." }
    package static var connection: (AIFeature) -> AIConnection? = { _ in nil }
    package static var settingsChanged: () -> Void = {}
    package static var shortTitle: @MainActor @Sendable (_ title: String, _ url: URL, _ isCurrent: @escaping @MainActor () -> Bool, _ vary: Bool) async -> String? = { _, _, _, _ in nil }
    package static var filename: @MainActor @Sendable (_ suggested: String, _ pageTitle: String?, _ sourceURL: URL, _ isPrivate: Bool, _ content: String?) async -> String? = { _, _, _, _, _ in nil }
    package static var group: @MainActor @Sendable (_ tabs: [(id: String, title: String, host: String)], _ isPrivate: Bool) async -> [(name: String, ids: [String])]? = { _, _ in nil }
    package static var summarizeStream: (_ text: String, _ sentences: Int, _ isPrivate: Bool) -> AsyncStream<String> = { _, _, _ in AsyncStream { $0.finish() } }
    package static var askStream: (_ page: String, _ question: String, _ history: [(question: String, answer: String)], _ isPrivate: Bool, _ failed: @escaping @MainActor (String) -> Void) -> AsyncStream<String> = { _, _, _, _, _ in AsyncStream { $0.finish() } }
    package static var truncate: (_ text: String, _ limit: Int) -> String = { text, limit in String(text.prefix(limit)) }
    package static var isOpaque: (String) -> Bool = { _ in false }
    package static var sanitize: (String) -> String = { $0 }
    package static var check: () -> [(String, Bool)] = { [] }
    package static var providerSettings: () -> AnyView = { AnyView(EmptyView()) }
    /// Ask on Page's panel (Sources/VaneAI/AskPanel.swift), drawn while the find bar is in Ask mode.
    package static var askPanel: (_ session: Find, _ ask: AskOnPage, _ tab: Tab) -> AnyView = { _, _, _ in AnyView(EmptyView()) }
}
