import AppKit
import SwiftUI
import vane
import VaneSettingsKit

struct AppearancePalette: View {
    @Binding var hex: String
    let customLabel: String
    let resetLabel: String?
    let finish: () -> Void
    var showsSelection = true

    private var swatches: [(name: String, hex: String)] {
        let colors: [(name: String, hex: String)] = [
            ("Blue", "#135DB4"), ("Purple", "#903BA3"),
            ("Pink", "#EF599E"), ("Red", "#FA413B"), ("Orange", "#FF9328"),
            ("Yellow", "#FFCB31"), ("Green", "#36C84D"), ("Gray", "#8E8E93"),
        ]
        return (resetLabel.map { [($0, "")] } ?? []) + colors + [("Black", "#000000"), ("White", "#FFFFFF")]
    }

    @State private var choosingColor = false

    var body: some View {
        let custom = showsSelection && !swatches.contains { $0.hex == hex }
        HStack(spacing: 3) {
            ForEach(swatches, id: \.hex) { swatch in
                let selected = showsSelection && hex == swatch.hex
                Button {
                    hex = swatch.hex
                    finish()
                } label: {
                    Group {
                        if let color = ThemeColor(hex: swatch.hex) {
                            Circle().fill(color.color)
                                .overlay(Circle().strokeBorder(.black.opacity(0.12)))
                        } else {
                            ZStack {
                                Circle().fill(Color(white: 0.2))
                                    .overlay(Circle().strokeBorder(.white.opacity(0.25)))
                                Rectangle().fill(.red).frame(width: 1.5, height: 16).rotationEffect(.degrees(42))
                                Circle().fill(.white).frame(width: 7, height: 7)
                            }
                        }
                    }
                    .frame(width: 17, height: 17)
                    .padding(3)
                    .overlay(selectionRing(selected))
                    .contentShape(.rect)
                }
                .buttonStyle(PageHoverStyle(outset: 0))
                .help(swatch.name)
                .accessibilityLabel(swatch.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Button {
                choosingColor.toggle()
            } label: {
                ZStack {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple, .red],
                                                  center: .center))
                    Circle().fill(custom ? Color(hex: hex) ?? .white : .white).padding(custom ? 2 : 5)
                }
                .frame(width: 17, height: 17)
                .padding(3)
                .overlay(selectionRing(custom))
                .contentShape(.rect)
            }
            .buttonStyle(PageHoverStyle(outset: 0))
            .accessibilityLabel(customLabel)
            .accessibilityAddTraits(custom ? .isSelected : [])
            .help(customLabel)
            .popover(isPresented: $choosingColor, arrowEdge: .bottom) {
                AppearanceColorPopover(hex: $hex, finish: finish)
                    .onDisappear(perform: finish)
            }
        }
        .animation(Motion.reduced || choosingColor ? nil : Look.quick, value: hex)
    }

    private func selectionRing(_ selected: Bool) -> some View {
        Circle().strokeBorder(Color.primary, lineWidth: 1.5)
            .opacity(selected ? 1 : 0)
            .allowsHitTesting(false)
    }
}

private struct AppearanceColorPopover: View {
    @Binding var hex: String
    // Keep the wheel position even when brightness reaches black.
    @State private var hsb: (h: Double, s: Double, b: Double)
    @State private var entry: String
    private let radius = 96.0
    private static let shades = [
        "#094CA5", "#702D85", "#D0417F", "#CF2D2B", "#D37A1D", "#C79F21", "#299D3B", "#636366",
        "#135DB4", "#903BA3", "#EF599E", "#FA413B", "#FF9328", "#FFCB31", "#36C84D", "#8E8E93",
        "#A4C7EF", "#D9BDE5", "#EFB8CF", "#F2B1AF", "#F3CEAC", "#F2E2B0", "#AFDFB8", "#FFFFFF"
    ]

    let finish: () -> Void

    init(hex: Binding<String>, finish: @escaping () -> Void) {
        self.finish = finish
        _hex = hex
        let initial = hex.wrappedValue.isEmpty ? "#135DB4" : hex.wrappedValue
        _hsb = State(initialValue: Look.hsb(hex: initial) ?? (0, 0, 1))
        _entry = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 8) {
                ForEach(Self.shades, id: \.self) { shade in
                    Button { select(shade) } label: {
                        Circle().fill(Color(hex: shade) ?? .clear)
                            .overlay(Circle().strokeBorder(.black.opacity(0.13)))
                            .frame(width: 16, height: 16).padding(4)
                            .overlay(Circle().strokeBorder(.primary, lineWidth: hex == shade ? 1.5 : 0))
                            .contentShape(.rect)
                    }
                    .buttonStyle(PageHoverStyle(outset: 0))
                    .accessibilityLabel(ThemeColor(hex: shade)?.nsColor.accessibilityName ?? shade)
                    .accessibilityValue(shade)
                    .accessibilityAddTraits(hex == shade ? .isSelected : [])
                }
            }
            HStack {
                Button {
                    NSColorSampler().show { color in
                        guard let rgb = color?.usingColorSpace(.sRGB),
                              let sample = ThemeColor(sRGB: rgb.redComponent, rgb.greenComponent, rgb.blueComponent) else { return }
                        Task { @MainActor in select(sample.hex) }
                    }
                } label: { Image(systemName: "eyedropper") }
                .buttonStyle(PageHoverStyle())
                .help("Sample a color from the screen")
                .accessibilityLabel("Sample screen color")
                Spacer()
                TextField("Hex color", text: Binding(get: { entry }, set: { text in
                    entry = text
                    let digits = text.hasPrefix("#") ? String(text.dropFirst()) : text
                    if digits.count == 6, digits.allSatisfy(\.isHexDigit) {
                        select("#" + digits.uppercased())
                    }
                }))
                .font(.system(.body, design: .monospaced)).frame(width: 84)
                .onSubmit { entry = hex }
            }.padding(.horizontal, 4)
            wheel
            brightness
        }
        .frame(width: 236)
        .padding(14)
    }

    private var wheel: some View {
        let angle = hsb.h * 2 * Double.pi
        return Circle()
            .fill(AngularGradient(colors: (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 1) },
                                  center: .center, startAngle: .degrees(-360), endAngle: .zero))
            .scaleEffect(y: -1)
            .overlay(Circle().fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center,
                                                 startRadius: 0, endRadius: radius)))
            .overlay {
                Circle().strokeBorder(.white, lineWidth: 2).frame(width: 13, height: 13)
                    .shadow(color: .black, radius: 1)
                    .offset(x: cos(angle) * radius * hsb.s, y: -sin(angle) * radius * hsb.s)
            }
            .frame(width: radius * 2, height: radius * 2)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let x = drag.location.x - radius, y = radius - drag.location.y
                let turns = atan2(y, x) / (2 * Double.pi)
                hsb.h = turns < 0 ? turns + 1 : turns
                hsb.s = min(1, hypot(x, y) / radius)
                publish()
            }.onEnded { _ in finish() })
            .accessibilityLabel("Hue and saturation")
            .accessibilityValue(entry)
    }

    private var brightness: some View {
        let color = Color(hue: hsb.h, saturation: hsb.s, brightness: 1)
        return GeometryReader { proxy in
            let travel = proxy.size.width - 22
            Capsule().fill(LinearGradient(colors: [color, .black], startPoint: .leading, endPoint: .trailing))
                .overlay(alignment: .leading) {
                    Circle().strokeBorder(.white, lineWidth: 2).shadow(radius: 1)
                        .frame(width: 22, height: 22).offset(x: travel * (1 - hsb.b))
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    hsb.b = min(1, max(0, 1 - (drag.location.x - 11) / travel))
                    publish()
                }.onEnded { _ in finish() })
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue(hsb.b.formatted(.percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            hsb.b = min(1, max(0, hsb.b + (direction == .increment ? 0.05 : -0.05)))
            publish()
        }
    }

    private func select(_ value: String) {
        guard let components = Look.hsb(hex: value) else { return }
        hsb = components
        entry = value
        hex = value
    }

    private func publish() {
        let rgb = Look.rgb(h: hsb.h, s: hsb.s, b: hsb.b)
        func byte(_ value: Double) -> Int { Int((value * 255).rounded()) }
        let value = String(format: "#%02X%02X%02X", byte(rgb.r), byte(rgb.g), byte(rgb.b))
        entry = value
        if hex != value { hex = value }
    }
}
