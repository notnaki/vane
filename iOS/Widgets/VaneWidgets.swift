import AppIntents
import SwiftUI
import WidgetKit

@main struct VaneWidgets: WidgetBundle {
    var body: some Widget {
        SearchWidget()
        SearchControl()
    }
}

/// One static entry: the widgets never change.
struct StaticProvider: TimelineProvider {
    func placeholder(in context: Context) -> SimpleEntry { SimpleEntry() }
    func getSnapshot(in context: Context, completion: @escaping (SimpleEntry) -> Void) { completion(SimpleEntry()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SimpleEntry>) -> Void) {
        completion(Timeline(entries: [SimpleEntry()], policy: .never))
    }
}

struct SimpleEntry: TimelineEntry { let date = Date.now }

/// Vane's search field on the Home Screen, and a magnifying glass on the Lock Screen.
struct SearchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "search", provider: StaticProvider()) { _ in SearchWidgetView() }
            .configurationDisplayName("Search")
            .description("Start a new search in Vane.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular])
    }
}

struct SearchWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.dynamicTypeSize) private var type
    // The default Space's colours.
    private static let gradient = LinearGradient(
        colors: [Color(red: 0x8F / 255, green: 0xA6 / 255, blue: 0xDD / 255),
                 Color(red: 0xC5 / 255, green: 0xC6 / 255, blue: 0xE5 / 255),
                 Color(red: 0xF2 / 255, green: 0xA9 / 255, blue: 0xC4 / 255)],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        Group {
            if family == .accessoryCircular {
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "magnifyingglass").font(.title2.weight(.semibold))
                }
                .containerBackground(.clear, for: .widget)
            } else {
                // Tinted or clear, iOS paints everything one colour by its opacity and drops the
                // background: a solid field would hide the words on it.
                let plain = mode != .fullColor
                VStack(alignment: .leading) {
                    Text("Vane").font(.headline).foregroundStyle(plain ? .white : .black.opacity(0.6))
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        // The small one hasn't the width for both at the accessibility text sizes.
                        if family != .systemSmall || !type.isAccessibilitySize {
                            Image(systemName: "magnifyingglass").font(.subheadline.weight(.medium)).opacity(0.5)
                        }
                        Text("Search…").foregroundStyle(.secondary)
                            .lineLimit(type > .large ? 1 : nil).minimumScaleFactor(type > .large ? 0.5 : 1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).frame(height: 44)
                    .background(.white.opacity(plain ? 0.2 : 0.85), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(plain ? .white : .black)
                }
                .containerBackground(Self.gradient, for: .widget)
            }
        }
        // A widget keeps its size: past this the text no longer fits in it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        // One thing to press, not a name, a glyph and a field.
        .accessibilityElement(children: .ignore).accessibilityLabel("New Search in Vane").accessibilityAddTraits(.isButton)
        .widgetURL(VaneLink.search.url)
    }
}

/// Control Center, the Lock Screen's controls and the Action button.
struct SearchControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.github.notnaki.vane.iphone.widgets.search") {
            ControlWidgetButton(action: NewSearchIntent()) {
                Label("New Search", systemImage: "magnifyingglass")
            }
        }
        .displayName("New Search")
        .description("Start a new search in Vane.")
    }
}
