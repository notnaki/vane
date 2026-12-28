import SwiftUI

/// First launch, after the Mac's FirstLaunchView: the same paper, ink and words, one step at a
/// time, in a column sized for a phone. Every step can be skipped; all of it is in Settings.
struct Onboarding: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    @Environment(Sync.self) private var sync
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let done: () -> Void
    @State private var step = Step.welcome
    @State private var color: String?
    @State private var appeared = false
    @AccessibilityFocusState private var heard: Step?
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .largeTitle) private var welcomeSize: CGFloat = 34
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 28
    @State private var position = ScrollPosition()

    enum Step: Int, CaseIterable { case welcome, theme, search, mac, ready }
    /// The Mac's welcome colours, in its order.
    private let colors = [("#F2EAE4", "Linen"), ("#6CBAD9", "Tide"), ("#A6729D", "Iris"), ("#7AA982", "Sage"), ("#FF8558", "Ember")]

    // The Mac's WelcomePalette.
    private var dark: Bool { scheme == .dark }
    private var ink: Color { dark ? Color(white: 0.94) : Color(red: 0.15, green: 0.17, blue: 0.15) }
    private var muted: Color { dark ? Color(red: 0.66, green: 0.69, blue: 0.67) : Color(red: 0.36, green: 0.40, blue: 0.37) }
    private var paper: Color { dark ? Color(white: 0.035) : Color(red: 0.96, green: 0.96, blue: 0.94) }
    private var surface: Color { dark ? Color(white: 0.09) : Color(red: 0.91, green: 0.93, blue: 0.90) }
    private var line: Color { ink.opacity(dark ? 0.15 : 0.18) }

    var body: some View {
        VStack(spacing: 0) {
            header.frame(minHeight: 44)
            ScrollView {
                content
                    .id(step)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 10)))
                    .frame(maxWidth: 420)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            // In the middle when it fits; from its title when it doesn't, at every step.
            .defaultScrollAnchor(.center, for: .alignment)
            .scrollPosition($position)
            if step != .welcome { footer }
        }
        .foregroundStyle(ink)
        .background(paper.ignoresSafeArea())
        .tint(ink)
        .onAppear { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.55)) { appeared = true } }
        // Continue stays under VoiceOver's finger while the step above it changes: read the new one.
        .onChange(of: step) { heard = step; position.scrollTo(edge: .top) }
    }

    private var header: some View {
        ZStack {
            // Skip setup needs its room at the accessibility text sizes.
            if step != .welcome, !type.isAccessibilitySize {
                HStack(spacing: 6) {
                    Image("Preview-AppIcon").resizable().frame(width: 22, height: 22).clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text("Vane").font(.system(size: 15, weight: .semibold))
                }
                .accessibilityHidden(true)
            }
            HStack {
                Spacer()
                // The last step's Start browsing does the same thing.
                if step != .ready {
                    Button(action: done) { Text("Skip setup").reach(x: 20, y: 14) }.font(.footnote).foregroundStyle(muted).padding(.horizontal, 20)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            VStack(spacing: 20) {
                Image("Preview-AppIcon").resizable().frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .opacity(appeared ? 1 : 0).scaleEffect(appeared ? 1 : 0.94).blur(radius: appeared ? 0 : 5)
                    .accessibilityLabel("Vane")
                Text("A little more room\nfor the web.")
                    .font(.system(size: welcomeSize, weight: .medium)).tracking(-0.9).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .opacity(appeared ? 1 : 0).offset(y: appeared ? 0 : 10)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.5).delay(0.08), value: appeared)
                Button("Make yourself at home") { move(.theme) }
                    .buttonStyle(Ink(primary: true, ink: ink, paper: paper, surface: surface, line: line))
                    .padding(.top, 8)
                    .opacity(appeared ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.4).delay(0.16), value: appeared)
            }
            .padding(.vertical, 40)
        case .theme:
            page("A space that feels like you.", "Pick a colour for your first Space. Every Space can have its own.") {
                let current = library.spaces.first?.palette.first ?? "#6E7DD2"
                let chosen = color ?? current
                Wash(space: themed, full: true)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(alignment: .bottom) {
                        Capsule().fill(GroundFill()).frame(height: 30).padding(14)
                    }
                    .frame(height: 150)
                    .animation(.easeOut(duration: 0.3), value: chosen)
                HStack(spacing: 14) {
                    // The Space's own colour leads when it isn't one of the five, so the preview's colour is always a selected swatch.
                    let swatches = colors.contains { $0.0.caseInsensitiveCompare(current) == .orderedSame } ? colors
                        : [(current, current.uppercased() == "#6E7DD2" ? "Indigo" : "Current")] + colors
                    ForEach(swatches, id: \.0) { hex, name in
                        // The Space's own colour means keep it as it is, so a gradient palette isn't flattened to one colour.
                        Button { color = hex.caseInsensitiveCompare(current) == .orderedSame ? nil : hex } label: {
                            Circle().fill(Color(hex: hex) ?? .gray).frame(width: 40, height: 40)
                                .overlay(Circle().strokeBorder(line, lineWidth: 1))
                                .padding(3)
                                .overlay(Circle().strokeBorder(ink, lineWidth: chosen.caseInsensitiveCompare(hex) == .orderedSame ? 1.6 : 0))
                        }
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(chosen.caseInsensitiveCompare(hex) == .orderedSame ? .isSelected : [])
                    }
                }
            }
        case .search:
            page("Follow your curiosity.", "One bar for searches and websites. Choose your search engine; you can change it anytime in Settings.") {
                VStack(spacing: 8) {
                    ForEach(SearchEngine.allCases) { engine in
                        Button(engine.name) { browser.engine = engine }
                            .buttonStyle(Ink(primary: false, ink: ink, paper: paper, surface: surface, line: line, selected: browser.engine == engine))
                            // A name is one word: smaller before it breaks.
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .accessibilityAddTraits(browser.engine == engine ? .isSelected : [])
                    }
                }
            }
        case .mac:
            page("Bring the familiar with you.",
                 sync.available ? "Your Spaces, favourites, pinned tabs and bookmarks from Vane on your Mac, through your own iCloud."
                                : "Sign in to iCloud in the Settings app, then turn on sync in Vane's Settings.") {
                if sync.available {
                    Toggle("Sync with iCloud", isOn: Binding(get: { sync.enabled }, set: { sync.enabled = $0 }))
                    .fontWeight(.medium)
                    .padding(.horizontal, 16).frame(minHeight: 52)
                    .background(surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    // Not signed in to iCloud, or it's full: said here, not only in Settings, or the switch looks as if it had worked.
                    if let problem = sync.problem {
                        Text(problem).font(.footnote).foregroundStyle(muted)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                            .transition(.opacity)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: sync.problem)
        case .ready:
            VStack(spacing: 24) {
                Image(systemName: "checkmark").font(.system(size: 26, weight: .light))
                    .frame(width: 64, height: 64).overlay(Circle().stroke(line, lineWidth: 1))
                    .accessibilityHidden(true)
                if Look.canBeDefaultBrowser {
                    copy("The internet is yours from here.", "Open links from other apps in Vane by making it your default browser.")
                    Button("Choose Default Browser") {
                        if let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(Ink(primary: false, ink: ink, paper: paper, surface: surface, line: line))
                } else {
                    copy("The internet is yours from here.", "Search or type an address to start.")
                }
            }
            .padding(.vertical, 40)
        }
    }

    private var footer: some View {
        // The dots go above at the accessibility text sizes: beside them "Continue" would break in two.
        let above = type.isAccessibilitySize
        return VStack(spacing: 8) {
            if above { dots.padding(.top, 8) }
            HStack(spacing: 16) {
                Button { if let back = Step(rawValue: step.rawValue - 1) { move(back) } } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                    .accessibilityLabel("Back")
                if !above { dots }
                Spacer(minLength: 12)
                Button(step == .ready ? "Start browsing" : "Continue") {
                    if let next = Step(rawValue: step.rawValue + 1) { move(next) } else { finish() }
                }
                .buttonStyle(Ink(primary: step == .ready, ink: ink, paper: paper, surface: surface, line: line))
                // Smaller before a word breaks.
                .lineLimit(step == .ready ? 2 : 1).minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 8)
        .frame(maxWidth: 520)
    }

    private var dots: some View {
        HStack(spacing: 5) {
            ForEach(Step.allCases.dropFirst(), id: \.self) { item in
                Capsule().fill(ink.opacity(item == step ? 1 : item.rawValue < step.rawValue ? 0.45 : 0.18))
                    .frame(width: item == step ? 23 : 13, height: 3)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue) of \(Step.allCases.count - 1)")
    }

    private func page(_ title: String, _ detail: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(spacing: 28) {
            copy(title, detail)
            body()
        }
        .padding(.vertical, 32)
    }

    private func copy(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.system(size: titleSize, weight: .medium)).tracking(-0.7).accessibilityAddTraits(.isHeader)
                .accessibilityFocused($heard, equals: step)
            Text(detail).font(.subheadline).foregroundStyle(muted).lineSpacing(3)
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    /// The first Space with the chosen colour: exactly what the preview shows and what's saved.
    private var themed: SpaceRow? {
        guard var space = library.spaces.first else { return nil }
        if let color { space.colors = [color] }
        return space
    }

    private func move(_ next: Step) {
        if step == .theme, color != nil, let space = themed {
            if space != library.spaces.first { library.setTheme(space) }
            // Spent on this Space: after iCloud is on, the first one may be a Mac's.
            color = nil
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { step = next }
    }

    private func finish() { done() }
}

/// The Mac's WelcomeButtonStyle: ink on paper for the main action, a quiet surface otherwise.
private struct Ink: ButtonStyle {
    let primary: Bool
    let ink: Color, paper: Color, surface: Color, line: Color
    var selected = false
    @Environment(\.dynamicTypeSize) private var type
    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        // On several lines a capsule would round off into the text.
        if type.isAccessibilitySize { drawn(configuration, RoundedRectangle(cornerRadius: 22, style: .continuous)) } else { drawn(configuration, Capsule()) }
    }
    private func drawn(_ configuration: Configuration, _ shape: some InsettableShape) -> some View {
        configuration.label.font(.subheadline.weight(.medium)).multilineTextAlignment(type.isAccessibilitySize ? .center : .leading)
            // Clear of the tick, which a long name reaches at the accessibility sizes.
            .padding(.horizontal, selected && type.isAccessibilitySize ? 44 : 18).padding(.vertical, type.isAccessibilitySize ? 6 : 0).frame(minWidth: primary ? 0 : nil, maxWidth: selected || !primary ? .infinity : nil).frame(minHeight: 44)
            .foregroundStyle(primary ? paper : ink)
            .background((primary ? ink : surface).opacity(configuration.isPressed ? 0.8 : 1), in: shape)
            .overlay(shape.strokeBorder(primary ? .clear : selected ? ink.opacity(0.6) : line, lineWidth: selected ? 1.4 : 1))
            // The choice reads at a glance, not only by its slightly darker outline.
            .overlay(alignment: .trailing) {
                if selected {
                    Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(ink)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .padding(.trailing, 18).transition(.scale(scale: 0.5).combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .animation(.snappy(duration: 0.2), value: selected)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
