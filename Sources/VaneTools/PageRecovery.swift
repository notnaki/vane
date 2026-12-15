import SwiftUI
import vane

/// Native chrome remains available even when the content process cannot render HTML.
struct PageRecoveryView: View {
    @ObservedObject var tab: Tab

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.clockwise.circle").font(.system(size: 32))
                .accessibilityHidden(true)
            Text("This page is paused").font(.title2.weight(.semibold))
            Text("Vane or this page stopped unexpectedly. Open the page when you’re ready. Unsaved form input may be lost.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Text(tab.currentURL?.absoluteString ?? tab.address)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                .textSelection(.enabled)
            Button("Open Page") {
                guard let url = tab.currentURL else { return }
                Motion.list { tab.navigate(to: url) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(tab.currentURL == nil)
            Text("Opens a fresh page without resubmitting a saved form.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(32).frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
    }
}
