import AppKit
import SwiftUI
import os

/// The editor works in Display P3, as Arc does. Keep the components alongside the legacy
/// hex fallback: rounding/clipping a P3 green into sRGB changes both the wheel and its wash.
package struct ThemeColor: Codable, Equatable, Hashable, Sendable {
    package var red: Double
    package var green: Double
    package var blue: Double

    package init(red: Double, green: Double, blue: Double) {
        self.red = red; self.green = green; self.blue = blue
    }

    package init?(hex: String) {
        guard let hsb = Look.hsb(hex: hex) else { return nil }
        let rgb = Look.rgb(h: hsb.h, s: hsb.s, b: hsb.b)
        let c = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
            .usingColorSpace(.displayP3)!
        self.init(red: c.redComponent, green: c.greenComponent, blue: c.blueComponent)
    }

    /// Extended-sRGB components, as Arc and most other browsers store a colour. Taken into
    /// P3 rather than through hex, so a wide-gamut pick does not clip on the way in.
    package init?(sRGB red: Double, _ green: Double, _ blue: Double) {
        guard [red, green, blue].allSatisfy(\.isFinite) else { return nil }
        let parts = [red, green, blue].map { CGFloat(min(max($0, -1), 2)) } + [1]
        guard let c = NSColor(colorSpace: .extendedSRGB, components: parts, count: 4)
            .usingColorSpace(.displayP3) else { return nil }
        func unit(_ v: CGFloat) -> Double { min(max(Double(v), 0), 1) }
        self.init(red: unit(c.redComponent), green: unit(c.greenComponent), blue: unit(c.blueComponent))
    }

    package var isValid: Bool { [red, green, blue].allSatisfy { $0.isFinite && (0...1).contains($0) } }

    package var nsColor: NSColor {
        NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
    }
    package var color: Color { Color(nsColor: nsColor) }
    package var hex: String {
        let c = nsColor.usingColorSpace(.extendedSRGB)!
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
    }

    package var hsl: (h: Double, s: Double, l: Double) {
        let hi = max(red, green, blue), lo = min(red, green, blue)
        let l = (hi + lo) / 2, d = hi - lo
        guard d > 1e-9 else { return (0, 0, l) }
        var h: Double
        if hi == red { h = (green - blue) / d }
        else if hi == green { h = 2 + (blue - red) / d }
        else { h = 4 + (red - green) / d }
        h = (h / 6).truncatingRemainder(dividingBy: 1)
        if h < 0 { h += 1 }
        return (h, d / (1 - abs(2 * l - 1)), l)
    }

    static func hsl(h: Double, s: Double, l: Double) -> ThemeColor {
        let hue = h - floor(h), light = min(max(l, 0), 1)
        let c = (1 - abs(2 * light - 1)) * min(max(s, 0), 1)
        let x = c * (1 - abs((hue * 6).truncatingRemainder(dividingBy: 2) - 1))
        let rgb: (Double, Double, Double)
        switch Int(hue * 6) {
        case 0: rgb = (c, x, 0)
        case 1: rgb = (x, c, 0)
        case 2: rgb = (0, c, x)
        case 3: rgb = (0, x, c)
        case 4: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        let m = light - c / 2
        return ThemeColor(red: rgb.0 + m, green: rgb.1 + m, blue: rgb.2 + m)
    }

    /// Preset and custom browser colors share a lighter canvas in Light mode.
    /// Leave the original Space editor's tint range alone.
    func browserSurface(dark: Bool) -> ThemeColor {
        // A single cutoff would collapse different shades of the same hue.
        let lightness = hsl.l
        let range = dark ? 0...(0.025 + 0.05 * lightness) : (0.43 + 0.16 * lightness)...1
        return ground(strength: Look.defaultTint).bounded(luminance: range)
    }

    /// `dark` nil paints the raw colour (preset swatches). An appearance bounds the ground's
    /// luminance so the ink stays readable: black-on-near-black in Light, white-on-pale in Dark.
    func ground(strength: Double, dark: Bool? = nil) -> ThemeColor {
        let v = min(max(strength, 0), 1)
        let shade = dark == true ? 1 - 0.075 * ThemeIntensity.boost(v) : 1
        let mixed = ThemeColor(red: (0.5 + (red - 0.5) * v) * shade,
                               green: (0.5 + (green - 0.5) * v) * shade,
                               blue: (0.5 + (blue - 0.5) * v) * shade)
        guard let dark else { return mixed }
        return mixed.bounded(luminance: dark ? 0...Self.darkGroundCeiling : Self.lightGroundFloor...1)
    }

    // ponytail: fixed bounds tuned by eye against Look.ink; contrast against the actual
    // vibrancy material behind the wash would be exact if these ever read wrong.
    static let lightGroundFloor = 0.25
    static let darkGroundCeiling = 0.25

    /// WCAG relative luminance, in sRGB.
    /// Memoized: the colour conversion goes through ColorSync, and `bounded` asks it fifteen
    /// times per colour, for every wash a Space switch draws — about 4 ms of each switch.
    /// ponytail: emptied when full, rather than evicted by age; a theme drag fills it fast.
    private static let luminances = OSAllocatedUnfairLock(initialState: [ThemeColor: Double]())
    var luminance: Double {
        if let known = Self.luminances.withLock({ $0[self] }) { return known }
        let value = convertedLuminance
        Self.luminances.withLock {
            if $0.count >= 4096 { $0.removeAll(keepingCapacity: true) }
            $0[self] = value
        }
        return value
    }
    private var convertedLuminance: Double {
        let rgb = nsColor.usingColorSpace(.sRGB)!
        func linear(_ value: Double) -> Double {
            let value = min(max(value, 0), 1)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
    }

    /// The same hue and saturation, with HSL lightness moved just far enough to bring
    /// luminance into `range`.
    func bounded(luminance range: ClosedRange<Double>) -> ThemeColor {
        let current = luminance
        guard !range.contains(current) else { return self }
        let target = current < range.lowerBound ? range.lowerBound : range.upperBound
        let hsl = self.hsl
        var low = 0.0, high = 1.0
        for _ in 0..<14 {
            let mid = (low + high) / 2
            if ThemeColor.hsl(h: hsl.h, s: hsl.s, l: mid).luminance < target { low = mid } else { high = mid }
        }
        return .hsl(h: hsl.h, s: hsl.s, l: (low + high) / 2)
    }
}

/// A pad is calibrated when opened or when a preset is chosen. Moving a dot must never
/// recalibrate its own range: that makes the colour under a stationary pointer drift.
package enum ThemeHarmony: String, Codable, Sendable { case complementary, analogous }

package struct ThemeWheel: Sendable {
    let saturation: Double
    let lower: Double
    let upper: Double
    let initialHue: Double

    package init(_ color: ThemeColor) {
        let c = color.hsl
        saturation = c.s; initialHue = c.h
        lower = max(0, c.l - 0.25); upper = min(1, c.l + 0.25)
    }

    package func point(_ color: ThemeColor) -> CGPoint {
        let c = color.hsl
        let p = Spaces.wheelPoint(r: min(max((c.l - lower) / (upper - lower), 0), 1), a: c.h * 2 * .pi)
        return CGPoint(x: p.x, y: p.y)
    }

    package func color(at point: CGPoint, hueAtCenter: Double? = nil) -> ThemeColor {
        let w = Spaces.wheel(x: point.x, y: point.y)
        let h = w.r < 1e-8 ? (hueAtCenter ?? initialHue) : w.a / (2 * .pi)
        return .hsl(h: h, s: saturation, l: lower + w.r * (upper - lower))
    }

    package static func offsets(count: Int, harmony: ThemeHarmony = .complementary) -> [Double] {
        if harmony == .analogous { return count >= 3 ? [0, 1.0 / 9, -1.0 / 9] : count == 2 ? [0, 1.0 / 9] : [0] }
        return count >= 3 ? [0, 5.0 / 12, -5.0 / 12] : count == 2 ? [0, 0.5] : [0]
    }

    package static func harmony(palette: [ThemeColor]) -> ThemeHarmony {
        let offsets = offsets(palette: palette)
        return offsets.count > 1 && abs(abs(offsets[1]) - 1.0 / 9) < 1e-4 ? .analogous : .complementary
    }

    package static func offsets(palette: [ThemeColor]) -> [Double] {
        guard let primary = palette.first, primary.hsl.s > 1e-8 else { return offsets(count: palette.count) }
        return palette.map {
            let d = $0.hsl.h - primary.hsl.h
            return d - (d + 0.5).rounded(.down)
        }
    }

    package static func positions(dragged point: CGPoint, index: Int, count: Int, offsets supplied: [Double]? = nil) -> [CGPoint] {
        let w = Spaces.wheel(x: point.x, y: point.y)
        let offsets = supplied?.count == count ? supplied! : offsets(count: count)
        let angle = w.a - offsets[index] * 2 * .pi
        return offsets.map {
            let p = Spaces.wheelPoint(r: w.r, a: angle + $0 * 2 * .pi)
            return CGPoint(x: p.x, y: p.y)
        }
    }

    package static func dragPoint(start: CGPoint, location: CGPoint, model: CGPoint, field: CGRect) -> CGPoint {
        CGPoint(x: model.x + (location.x - start.x) / field.width,
                y: model.y + (location.y - start.y) / field.height)
    }

    package static func palette(_ primary: ThemeColor, count: Int, offsets supplied: [Double]? = nil) -> [ThemeColor] {
        let c = primary.hsl
        let offsets = supplied?.count == count ? supplied! : offsets(count: count)
        return offsets.map { $0 == 0 ? primary : .hsl(h: c.h + $0, s: c.s, l: c.l) }
    }
}

/// Measured independently of the colour pad: fixed 8pt end insets, a whole-track wave,
/// and a thumb whose size follows intensity instead of changing the travel distance.
package enum ThemeIntensity {
    package static let width: CGFloat = 224
    /// Extend the top of the slider smoothly beyond the former fixed-opacity ceiling.
    static func boost(_ value: Double) -> Double {
        let t = min(max((value - 0.8) / 0.2, 0), 1)
        return t * t * (3 - 2 * t)
    }
    package static func value(x: Double, width: Double) -> Double {
        min(max((x - 8) / max(width - 16, 1), 0), 1)
    }
    package static func x(value: Double, width: Double) -> Double { 8 + min(max(value, 0), 1) * max(width - 16, 1) }
    package static func thumb(_ value: Double) -> CGSize {
        let v = min(max(value, 0), 1)
        return CGSize(width: 12 + 16 * v, height: 48 + 16 * v)
    }
}
