import SwiftUI

package struct EaselObjectStyle: Codable, Equatable, Sendable {
    package enum FontFamily: String, Codable, CaseIterable, Sendable { case handwritten, normal, code }
    package enum TextAlignment: String, Codable, CaseIterable, Sendable { case left, center, right }
    package enum Stroke: String, Codable, CaseIterable, Sendable { case solid, dashed, dotted }
    package enum Fill: String, Codable, CaseIterable, Sendable { case solid, hachure, crosshatch }
    package enum Edges: String, Codable, CaseIterable, Sendable { case sharp, round }
    package var fontFamily = FontFamily.normal
    package var textAlignment = TextAlignment.left
    package var stroke = Stroke.solid
    package var fill = Fill.solid
    package var edges = Edges.sharp
    package var roughness = 0.0
    package var opacity = 1.0
    package init(fontFamily: FontFamily = .normal, textAlignment: TextAlignment = .left, stroke: Stroke = .solid,
                 fill: Fill = .solid, edges: Edges = .sharp, roughness: Double = 0.0, opacity: Double = 1.0) {
        self.fontFamily = fontFamily; self.textAlignment = textAlignment; self.stroke = stroke
        self.fill = fill; self.edges = edges; self.roughness = roughness; self.opacity = opacity
    }
    package func validate() throws {
        guard roughness.isFinite, (0...2).contains(roughness), opacity.isFinite, (0...1).contains(opacity)
        else { throw EaselStore.Failure.invalid }
    }
    package func strokeStyle(_ width: Double) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round,
                    dash: stroke == .dashed ? [width * 4, width * 3] : stroke == .dotted ? [0.1, width * 3] : [])
    }
    package var alignment: SwiftUI.TextAlignment {
        switch textAlignment { case .left: .leading; case .center: .center; case .right: .trailing }
    }
}
