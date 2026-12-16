import AppKit
import Observation

/// Empty overrides follow the next level: Space → sidebar → controls.
package struct BrowserColors: Codable, Equatable {
    // Keep the original single-string format on disk.
    enum Sidebar: Codable, Equatable {
        case space, neutral, color(String)

        init(stored: String) {
            switch stored {
            case "": self = .space
            case "default": self = .neutral
            default: self = .color(stored)
            }
        }

        init(from decoder: Decoder) throws {
            self.init(stored: try decoder.singleValueContainer().decode(String.self))
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .space: try container.encode("")
            case .neutral: try container.encode("default")
            case .color(let hex): try container.encode(hex)
            }
        }
    }

    var sidebar = Sidebar.space
    private var previousSidebar: Sidebar?
    package var globalSwatch: String {
        get {
            if case .color(let hex) = sidebar { return hex }
            return ""
        }
        set { sidebar = newValue.isEmpty ? .neutral : .color(newValue) }
    }
    package var usesSpaceColors: Bool {
        get { sidebar == .space }
        set {
            guard newValue != usesSpaceColors else { return }
            if newValue {
                previousSidebar = sidebar
                sidebar = .space
            } else {
                sidebar = previousSidebar ?? .neutral
            }
        }
    }

    private var glassTransparency: Double?
    /// nil until the user moves the slider: glass then keeps the original wash, whose
    /// opacity follows the appearance and the Space's tint (`Look.groundOpacity`).
    package var transparency: Double? {
        get { glassTransparency }
        set { glassTransparency = newValue.map { min(1, max(0, $0)) } }
    }

    /// What the transparency slider shows before the user has set one.
    package func shownTransparency(dark: Bool) -> Double {
        transparency ?? 1 - Look.groundOpacity(dark: dark)
    }

    func backgroundOpacity(glass: Bool, dark: Bool, strength: Double = Look.defaultTint) -> Double {
        guard glass else { return 1 }
        return transparency.map { 1 - $0 } ?? Look.groundOpacity(dark: dark, strength: strength)
    }

    package var accent = ""
    package var command = ""
    package var border = ""
    package var separateEmpty = false
    package var empty = ""

    package var sidebarColor: ThemeColor? { ThemeColor(hex: globalSwatch) }
    package var accentColor: ThemeColor? { ThemeColor(hex: accent) ?? sidebarColor }
}

extension BrowserColors {
    /// Key by key, so one unreadable value falls back alone instead of resetting every colour.
    package init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? saved.decodeIfPresent(T.self, forKey: key)) ?? nil }
        self.init()
        sidebar = value(.sidebar) ?? sidebar
        previousSidebar = value(.previousSidebar)
        transparency = value(.glassTransparency)
        accent = value(.accent) ?? accent
        command = value(.command) ?? command
        border = value(.border) ?? border
        separateEmpty = value(.separateEmpty) ?? separateEmpty
        empty = value(.empty) ?? empty
    }
}

/// One shared palette until the user opts into editing Light and Dark independently.
/// Keep the inactive dark palette when relinking, just like the separate empty page.
@MainActor @Observable package final class BrowserThemes {
    package static let shared = BrowserThemes(defaults: .vane)
    private let store: BrowserThemeStore
    private var palettes: BrowserPalettes {
        didSet { store.save(palettes) }
    }

    init(defaults: UserDefaults) {
        let store = BrowserThemeStore(defaults: defaults)
        self.store = store
        palettes = store.load()
    }

    // Only the wash and the editor observe intermediate slider/wheel samples.
    // Standard controls and their inherited accents update once on release.
    private var preview: (dark: Bool, colors: BrowserColors)?
    @ObservationIgnored private var settle: Task<Void, Never>?

    package func surface(dark: Bool) -> BrowserColors {
        if let preview, preview.dark == (dark && separate) { return preview.colors }
        return self[dark]
    }

    package func previewColors(_ colors: BrowserColors, dark: Bool) {
        let slot = dark && separate
        if let preview, preview.dark != slot { finishPreview() }
        guard surface(dark: dark) != colors else { return }
        preview = (slot, colors)
        settle?.cancel()
        // Keyboard and accessibility adjustments need not send a drag end.
        settle = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.finishPreview()
        }
    }

    package func finishPreview() {
        guard let preview else { return }
        self[preview.dark] = preview.colors
    }

    private func discardPreview() {
        settle?.cancel()
        settle = nil
        preview = nil
    }

    /// Unset means glass: every window had it before Solid existed.
    package var glass: Bool {
        get { palettes.glass ?? true }
        set {
            guard newValue != glass else { return }
            palettes.glass = newValue
        }
    }

    /// One sidebar policy for every window, even with separate color palettes.
    package var usesSpaceColors: Bool {
        get { palettes.base.usesSpaceColors }
        set {
            guard newValue != usesSpaceColors else { return }
            finishPreview()
            var next = palettes
            next.base.usesSpaceColors = newValue
            next.dark?.usesSpaceColors = newValue
            palettes = next
        }
    }

    package var separate: Bool {
        get { palettes.separate }
        set {
            guard newValue != separate else { return }
            finishPreview()
            var next = palettes
            if newValue, next.dark == nil { next.dark = next.base }
            next.separate = newValue
            palettes = next
        }
    }

    package subscript(dark: Bool) -> BrowserColors {
        get { dark && separate ? palettes.dark ?? palettes.base : palettes.base }
        set {
            if preview?.dark == (dark && separate) { discardPreview() }
            guard newValue != self[dark] else { return }
            var next = palettes
            if dark && separate {
                next.dark = newValue
                next.base.usesSpaceColors = newValue.usesSpaceColors
            } else {
                next.base = newValue
                next.dark?.usesSpaceColors = newValue.usesSpaceColors
            }
            palettes = next
        }
    }

    package func reset() {
        discardPreview()
        palettes = BrowserPalettes()
        store.clearOverrides()
    }
}
