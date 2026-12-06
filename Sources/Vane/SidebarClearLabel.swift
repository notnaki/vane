import SwiftUI

/// Shared by the live sidebar and the incoming Space preview.
struct SidebarClearLabel: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.down")
                .imageScale(.small)
                .accessibilityHidden(true)
            Text("Clear")
        }
    }
}
