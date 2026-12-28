import SwiftUI
import vane
import VaneSettingsKit

/// The same controls in Settings and onboarding; one master opt-in gates inference.
struct AIFeatureSettings: View {
    @AppStorage("appleAI", store: .vane) private var enabled = false
    @AppStorage("tidyTabs", store: .vane) private var tabs = true
    @AppStorage("tidyPreview", store: .vane) private var preview = true
    @AppStorage("tidyDownloads", store: .vane) private var downloads = false
    @AppStorage("tidyTitles", store: .vane) private var titles = true
    @AppStorage("aiSettingsRevision", store: .vane) private var revision = 0

    /// Keychain-backed, so computed on appear and settings changes rather than per body.
    @State private var blocked: Set<AIFeature> = []
    /// Apple Intelligence is turned on in System Settings, or finishes downloading, while this window waits.
    @Environment(\.controlActiveState) private var activeState

    private func unavailable(_ feature: AIFeature) -> Bool {
        !enabled || blocked.contains(feature)
    }
    private func refreshBlocked() {
        blocked = Set(AIFeature.allCases.filter { AIHooks.unavailableReason($0) != nil })
    }

    var body: some View {
        SettingsCard {
            SettingsRow("AI features", icon: "sparkles", tint: .purple) {
                Toggle("AI features", isOn: AIHooks.enabledBinding()).labelsHidden()
            }
            SettingsRow("Group tabs by topic", icon: "square.stack.3d.up.fill", tint: .purple) {
                Toggle("Group tabs by topic", isOn: $tabs).labelsHidden().disabled(unavailable(.tabGroups))
            }
            SettingsRow("Preview before tidying", icon: "eye.fill", tint: .purple) {
                Toggle("Preview before tidying", isOn: $preview).labelsHidden()
            }
            Footnote("Turn off to apply Tidy groups immediately. You can undo the grouping afterward.")
            SettingsRow("Rename messy downloads", icon: "arrow.down.doc.fill", tint: .purple) {
                Toggle("Rename messy downloads", isOn: $downloads).labelsHidden().disabled(unavailable(.downloads))
            }
            SettingsRow("Rename favourite and pinned tab titles", icon: "textformat", tint: .purple) {
                Toggle("Rename favourite and pinned tab titles", isOn: $titles).labelsHidden().disabled(unavailable(.tabTitles))
            }
            Footnote(!enabled ? "AI is off. Browsing works without it."
                : "Each feature uses its selected AI connection. Grouping runs when you choose Tidy Tabs.")
        }
        .onAppear { refreshBlocked() }
        .onChange(of: revision) { refreshBlocked() }
        .onChange(of: activeState) { if activeState == .key { refreshBlocked() } }
    }
}

package struct OnboardingAIChoices: View {
    @AppStorage("appleAI", store: .vane) private var enabled = false
    package init() {}
    package var body: some View {
        VStack(spacing: 16) {
            AIFeatureSettings()
            if enabled {
                AIHooks.providerSettings()
                    .defaultAppStorage(.vane)
                Text("Apple Intelligence runs on this Mac. ChatGPT and API-key connections send task data to the service selected for each feature. Cloud page summaries and Ask on Page also send page text and what you ask.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding(16)
        .background(Color(white: 0.09), in: .rect(cornerRadius: 16))
        .environment(\.colorScheme, .dark)
        .foregroundStyle(Look.inkPrimary)
    }
}
