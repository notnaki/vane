import SwiftUI
import Combine

/// View-owned, single-entry memoization. Keeps derived lists out of hover, focus,
/// progress and secret-reveal redraws; the complete input key controls invalidation.
@MainActor package final class Feel06PresentationCache<Key: Equatable, Value> {
    private var stored: (key: Key, value: Value)?

    package init() {}
    package func value(for key: Key, build: () -> Value) -> Value {
        if let stored, stored.key == key { return stored.value }
        let value = build()
        stored = (key, value)
        return value
    }
}

/// Reserve a single status line so starting work doesn't move the controls below it.
package struct Feel06ActivityLine: View {
    let busy: Bool
    let text: String

    package init(busy: Bool, text: String) {
        self.busy = busy
        self.text = text
    }

    package var body: some View {
        HStack(spacing: Look.inset) {
            if busy { ProgressView().controlSize(.small) }
            Text(busy ? text : " ").font(Look.footnote).lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(busy ? text : "")
        .accessibilityHidden(!busy)
        .help(busy ? text : "")
    }
}
