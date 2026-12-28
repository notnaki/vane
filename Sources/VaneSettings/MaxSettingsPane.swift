import vane
import VaneCore
import SwiftUI
import VaneSettingsKit

/// Max's feature tour uses bundled captures of the real browser, never remote images.
struct MaxPane: View {
    @AppStorage("appleAI", store: .vane) private var enabled = false
    @AppStorage("tidyTabs", store: .vane) private var tabs = true
    @AppStorage("tidyPreview", store: .vane) private var review = true
    @AppStorage("tidyDownloads", store: .vane) private var downloads = false
    @AppStorage("tidyTitles", store: .vane) private var titles = true
    @AppStorage("askOnPage", store: .vane) private var ask = true
    @AppStorage("instantLinks", store: .vane) private var instant = true
    @AppStorage("linkPreviews", store: .vane) private var previews = true
    @AppStorage("aiSettingsRevision", store: .vane) private var revision = 0
    @AppStorage("aiAssistant", store: .vane) private var assistantID = AIChat.all[0].id
    @AppStorage(AIChat.enabledKey, store: .vane) private var addressBarAsk = true

    @State private var showsConnections = false
    /// Keychain-backed, so computed on appear and settings changes rather than per body.
    @State private var blocked: Set<AIFeature> = []
    /// Apple Intelligence is turned on in System Settings, or finishes downloading, while this window waits.
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        VStack(spacing: 0) {
            MaxBanner()
            VStack(alignment: .leading, spacing: 16) {
                Text("Let Vane do a little more, so you can do a little less. Meet Max: helpful tools for your tabs, links, and downloads.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                SettingsCard {
                    HStack(spacing: 10) {
                        Image(systemName: "command")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(MaxBanner.coral)
                            .frame(width: 28, height: 28)
                            .background(MaxBanner.blue, in: .rect(cornerRadius: 7)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Enable Max").font(.system(size: 13, weight: .semibold))
                            Text(enabled ? "Choose the AI features you want below." : "AI is off. Ask on Page and summaries need it. Everything else still works, with simpler names and groups.")
                                .contentTransition(.opacity)
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Toggle("Enable Max", isOn: AIHooks.enabledBinding())
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    .padding(12)
                    .animation(Look.quick, value: enabled)
                }

                SettingsCard {
                    // The three Tidy features work by plain rules without a model, so their switches
                    // always answer: greyed out, there was no way to stop them with AI off.
                    MaxFeatureRow(title: "Tidy Tabs", detail: "Group your open tabs into folders by topic. Choose Tidy Tabs in the sidebar when it appears.",
                                  image: "TidyTabs", isOn: $tabs) {
                        Toggle("Review groups before tidying", isOn: $review)
                            .toggleStyle(.checkbox).font(.system(size: 11))
                        Text("Turn off to apply groups immediately. You can undo afterward.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    MaxFeatureRow(title: "Instant Links", detail: "Press Shift + Return on a search to open DuckDuckGo’s first result and skip the results page.",
                                  image: "InstantLinks", isOn: $instant)
                    MaxFeatureRow(title: "Link Previews", detail: "Hold Shift while hovering over a link to preview it. Search results and shared links on supported sites preview automatically. Max adds a summary when an AI connection is available.",
                                  image: "LinkPreviews", isOn: $previews)
                    MaxFeatureRow(title: "Tidy Downloads", detail: "Give new downloads clearer, more useful filenames, so they’re easier to find later.",
                                  image: "TidyDownloads", isOn: $downloads)
                    MaxFeatureRow(title: "Tidy Tab Titles", detail: "Keep favourite and pinned tab titles short and easy to scan in your sidebar.",
                                  image: "TidyTitles", isOn: $titles)
                    MaxFeatureRow(title: "Ask on Page", detail: "When Find has no match, ask about the page instead. Also in the command bar.",
                                  image: "", symbol: "sparkles", isOn: $ask, disabled: unavailable(.askOnPage))
                    // Opens the assistant's own site, so it needs no AI connection and works with Max off.
                    MaxFeatureRow(title: "Ask from the Address Bar", detail: "Start with an assistant’s name, like “claude how do actors work”, or choose the Ask row under what you typed, to ask instead of searching.",
                                  image: "", symbol: "text.bubble", isOn: $addressBarAsk) {
                        Picker("Assistant", selection: $assistantID) {
                            ForEach(AIChat.all) { Text($0.name).tag($0.id) }
                        }
                        .controlSize(.small).font(.system(size: 11)).fixedSize()
                        .disabled(!addressBarAsk)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Instant Links finds the first result with DuckDuckGo, whichever search engine you use. If it finds none, your own search engine opens instead. Addresses and site searches keep their destinations. It never resolves in private windows or for text that looks like an address.")
                    Text("Loading a link preview visits that website. AI features use their selected connection; cloud AI is never used in private windows.")
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                DisclosureGroup(isExpanded: Binding(
                    get: { showsConnections },
                    set: { value in Motion.animate(Look.quick) { showsConnections = value } }
                )) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Use Apple Intelligence on this Mac, or connect a service of your choice. Choose a connection for each feature below.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        AIHooks.providerSettings()
                    }
                    .padding(.top, 12)
                } label: {
                    Text("AI connections").font(.system(size: 13, weight: .semibold))
                }
                .tint(.primary)

            }
            .frame(maxWidth: 632)
            .padding(.horizontal, 40)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .onAppear { refreshBlocked() }
        .onChange(of: revision) { refreshBlocked() }
        .onChange(of: activeState) { if activeState == .key { refreshBlocked() } }
    }

    private func unavailable(_ feature: AIFeature) -> Bool {
        !enabled || blocked.contains(feature)
    }
    private func refreshBlocked() {
        blocked = Set(AIFeature.allCases.filter { AIHooks.unavailableReason($0) != nil })
    }
}

private struct MaxFeatureRow<Extra: View>: View {
    let title: String
    let detail: String
    let image: String
    /// No capture for this feature yet: a symbol on Max's tile stands in.
    var symbol: String? = nil
    @Binding var isOn: Bool
    var disabled = false
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 22, weight: .medium))
                        .foregroundStyle(MaxBanner.coral)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(MaxBanner.blue)
                } else {
                    MaxArtwork.image(image).resizable().scaledToFill()
                }
            }
                .frame(width: 96, height: 64)
                .clipped()
                .clipShape(.rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.12)) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                extra
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(title, isOn: $isOn).labelsHidden()
                .toggleStyle(.switch).controlSize(.small)
                .disabled(disabled)
        }
        .padding(12)
        .accessibilityElement(children: .contain)
    }
}

private extension MaxFeatureRow where Extra == EmptyView {
    init(title: String, detail: String, image: String, symbol: String? = nil, isOn: Binding<Bool>, disabled: Bool = false) {
        self.init(title: title, detail: detail, image: image, symbol: symbol, isOn: isOn, disabled: disabled) { EmptyView() }
    }
}

private struct MaxBanner: View {
    static let blue = Color(red: 0.22, green: 0.20, blue: 1)
    static let coral = Color(red: 1, green: 0.60, blue: 0.66)

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Self.blue
                HStack {
                    Image(systemName: "command").rotationEffect(.degrees(-18))
                    Spacer()
                    Image(systemName: "command").rotationEffect(.degrees(16))
                }
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(Self.coral)
                .padding(.horizontal, 38)
                MaxArtwork.image("Banner")
                    .resizable().scaledToFill()
                    .frame(width: min(geometry.size.width, 440), height: 118)
                    .clipped()
                    .mask {
                        LinearGradient(stops: [.init(color: .clear, location: 0),
                                               .init(color: .black, location: 0.12),
                                               .init(color: .black, location: 0.88),
                                               .init(color: .clear, location: 1)],
                                       startPoint: .leading, endPoint: .trailing)
                    }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(height: 118)
        .clipShape(MaxBannerEdge())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Max")
        .accessibilityAddTraits(.isHeader)
    }
}

/// A small scalloped edge echoes the reference without a second image or runtime effects.
private struct MaxBannerEdge: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 5))
        let count = max(1, Int(ceil(rect.width / 22)))
        let step = rect.width / CGFloat(count)
        for index in 0..<count {
            let x = rect.maxX - CGFloat(index) * step
            path.addQuadCurve(to: CGPoint(x: x - step / 2, y: rect.maxY - 5),
                              control: CGPoint(x: x - step / 4, y: rect.maxY + 5))
            path.addQuadCurve(to: CGPoint(x: x - step, y: rect.maxY - 5),
                              control: CGPoint(x: x - step * 0.75, y: rect.maxY - 15))
        }
        path.addLine(to: .zero)
        path.closeSubpath()
        return path
    }
}

private enum MaxArtwork {
    /// Bundled files never change, so each is decoded once per launch rather than per body.
    @MainActor private static var cache: [URL: NSImage] = [:]
    @MainActor static func image(_ name: String) -> Image {
        if let url = AppResources.bundle.url(forResource: name, withExtension: "png", subdirectory: "MaxAssets"),
           let image = cache[url] ?? NSImage(contentsOf: url) {
            cache[url] = image
            return Image(nsImage: image)
        } else {
            return Image(systemName: "photo")
        }
    }
}
