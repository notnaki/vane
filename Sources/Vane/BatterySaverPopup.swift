import SwiftUI

/// A temporary browser notice, inside the page's top-right corner. The separate
/// setting pill and lightning glyph match the battery-saver reference.
struct BatterySaverPopup: View {
    let notice: BatterySaver.Notice
    @ObservedObject var saver: BatterySaver
    @State private var host = UUID()

    private let buttonGreen = Color(red: 0.18, green: 0.43, blue: 0.19)

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            NoticePill(text: notice.text, symbol: "bolt.fill")

            Button {
                saver.dismissNotice(notice.id)
                SettingsWindow.show(tab: "advanced")
            } label: {
                HStack(spacing: 6) {
                    Text("Edit this setting")
                    Image(systemName: "arrow.up.right")
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(buttonGreen, in: .capsule)
                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                .contentShape(.capsule)
            }
            .buttonStyle(TactileButtonStyle(scales: false))
            .padding(.trailing, 12)
            .accessibilityHint("Open Battery Saver in Advanced settings")
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 320, alignment: .trailing)
        .vaneMotionPolicy()
        .onHover { saver.holdNotice($0, by: host) }
        .onDisappear { saver.holdNotice(false, by: host) }
    }
}

/// The green top-right notice itself: Battery Saver's, and Split View's "Cannot Add New Pane".
struct NoticePill: View {
    let text: String
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(red: 0.13, green: 0.30, blue: 0.13), in: .rect(cornerRadius: 12))
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
    }
}
