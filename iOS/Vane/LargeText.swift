import SwiftUI

/// Room for larger text, and for fingers. Up to the standard text size (`.large`) each of these
/// leaves a view drawn exactly as without it: the same size, in the same place.
extension View {
    /// `width` by `height` up to the standard text size. With larger text that is the least,
    /// and the view is as tall as its text needs.
    func room(width: CGFloat? = nil, height: CGFloat) -> some View { modifier(Room(width: width, height: height)) }
    /// A title on one line; on up to three at the accessibility sizes, where one holds a few letters.
    func titleLines() -> some View { modifier(TitleLines()) }
    /// The column a row keeps for its icon. The icon is a picture: it stops growing before it would crowd out the title.
    func iconColumn() -> some View { modifier(IconColumn()) }
    /// Takes touches this far past what is drawn, for a control smaller than the 44 points a finger needs.
    /// Nothing moves: the layout gives back what the padding took.
    func reach(x: CGFloat = 0, y: CGFloat = 0) -> some View {
        padding(.horizontal, x).padding(.vertical, y).contentShape(Rectangle())
            .padding(.horizontal, -x).padding(.vertical, -y)
    }
}

private struct Room: ViewModifier {
    let width: CGFloat?, height: CGFloat
    @Environment(\.dynamicTypeSize) private var type
    func body(content: Content) -> some View {
        let grows = type > .large
        content
            .padding(.vertical, grows ? 6 : 0).padding(.horizontal, grows && width != nil ? 6 : 0)
            .frame(width: grows ? nil : width, height: grows ? nil : height)
            .frame(minWidth: width, minHeight: height)
            // All of a text that wraps, where a stack would share out less height than it needs.
            .fixedSize(horizontal: false, vertical: grows)
    }
}

private struct TitleLines: ViewModifier {
    @Environment(\.dynamicTypeSize) private var type
    func body(content: Content) -> some View {
        let large = type.isAccessibilitySize
        // A button centres its lines.
        content.lineLimit(large ? 3 : 1).transformEnvironment(\.multilineTextAlignment) { if large { $0 = .leading } }
    }
}

private struct IconColumn: ViewModifier {
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 22
    func body(content: Content) -> some View {
        content.dynamicTypeSize(...DynamicTypeSize.accessibility1).frame(width: min(max(width, 22), 36))
    }
}
