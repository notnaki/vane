import SwiftUI
import vane

// MARK: - Card and row
//
// The shapes every pane is built from, so a preference looks the same wherever it lives: a
// grouped card of rows split by hairlines, a row that is a title plus one control, a grey
// footnote inside the card, a grey caption over it. Internal, not private: ShortcutsPane
// is built from the same pieces.

/// A grouped card. `_VariadicView` is how a container gets at its children one by one —
/// without it a ViewBuilder is one opaque blob and there is nowhere to put the hairlines.
/// `divided: false` for a card of links, which Arc runs together without lines.
package struct SettingsCard<Content: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    var divided = true
    @ViewBuilder var content: Content

    package init(divided: Bool = true, @ViewBuilder content: () -> Content) {
        self.divided = divided
        self.content = content()
    }

    package var body: some View {
        Group {
            if divided {
                _VariadicView.Tree(DividedRows()) { content }
            } else {
                VStack(alignment: .leading, spacing: 0) { content }
            }
        }
        .background(chromeTheme.cardFill, in: .rect(cornerRadius: Look.cardRadius))
        .hairline(radius: Look.cardRadius, Look.cardStroke)
    }
}

private struct DividedRows: _VariadicView_MultiViewRoot {
    @ViewBuilder func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(spacing: 0) {
            ForEach(children) { child in
                child
                // Inset to the row content, like Arc's — a line that runs edge to edge
                // reads as a card boundary, not a row boundary.
                if child.id != last { Hairline().padding(.horizontal, Look.cardInset) }
            }
        }
    }
}

/// Decorative wayfinding shared by preference rows and navigation links.
package struct SettingsIcon: View {
    let symbol: String
    let tint: Color

    package init(symbol: String, tint: Color) {
        self.symbol = symbol
        self.tint = tint
    }

    package var body: some View {
        Image(systemName: symbol).font(Look.glyph)
            .foregroundStyle(.white)
            .frame(width: Look.iconTile, height: Look.iconTile)
            .background(tint, in: .rect(cornerRadius: Look.iconTileRadius))
            .accessibilityHidden(true)
    }
}

/// A title on the left, one control on the right.
package struct SettingsRow<Trailing: View>: View {
    package let title: String
    let icon: String?
    let tint: Color
    @ViewBuilder var trailing: Trailing

    package init(_ title: String, icon: String? = nil, tint: Color = .blue,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(spacing: Look.inset) {
            if let icon { SettingsIcon(symbol: icon, tint: tint) }
            Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Look.inset)
            trailing.layoutPriority(1)
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: Look.settingsRow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The grey sentence that explains a card, as its last row — under a hairline, inside the
/// stroke, the way Arc keeps an explanation with the thing it explains.
package struct Footnote: View {
    let text: String
    package init(_ text: String) { self.text = text }
    package var body: some View {
        // Arc's footnotes are a size down and a quiet grey (115 on 30).
        Text(text).font(Look.footnote).foregroundStyle(Look.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Look.cardInset)
            .padding(.vertical, Look.inset + 2)
    }
}

/// A grey title over a card ("Your Data and Settings", "File"), set in from the margin by
/// the same inset as the rows beneath it, so it lines up with their text.
package struct SettingsSection<Content: View>: View {
    package let title: String
    @ViewBuilder var content: Content

    package init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: Look.inset - 2) {
            // Caption-sized, the way Arc heads "Your Data and Settings" (11pt, 109 on 27).
            Text(title).font(Look.caption).foregroundStyle(Look.inkSecondary)
                .padding(.horizontal, Look.cardInset)
                .accessibilityAddTraits(.isHeader)
            content
        }
    }
}

/// The native disclosure, but its whole header row toggles, not only the chevron.
package struct FullHeaderDisclosureStyle: DisclosureGroupStyle {
    package init() {}
    package func makeBody(configuration: Configuration) -> some View {
        DisclosureGroup(isExpanded: configuration.$isExpanded) {
            // Undo the `.automatic` below for disclosures nested in this one's content.
            configuration.content.disclosureGroupStyle(FullHeaderDisclosureStyle())
        } label: {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
                .onTapGesture { Motion.animate(Look.quick) { configuration.isExpanded.toggle() } }
        }
        // The inner group must render natively, not re-enter this style.
        .disclosureGroupStyle(.automatic)
    }
}

/// A compact category whose controls and explanations appear only when requested.
package struct SettingsDisclosure<Content: View>: View {
    package let title: String
    let summary: String
    package let icon: String
    let tint: Color
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    package init(_ title: String, summary: String, icon: String, tint: Color,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.summary = summary
        self.icon = icon
        self.tint = tint
        self.content = content()
    }

    package var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded }, set: { value in
            if reduceMotion { expanded = value }
            else { Motion.animate(Look.quick) { expanded = value } }
        })) {
            if expanded { content.padding(.top, Look.inset) }
        } label: {
            HStack(spacing: Look.inset) {
                SettingsIcon(symbol: icon, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                    Text(summary).font(Look.footnote).foregroundStyle(Look.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: Look.settingsRow, alignment: .leading)
        }
    }
}

/// One search treatment throughout Settings, including focus and clear behavior.
package struct SettingsSearchField: View {
    let placeholder: String
    @Binding var text: String
    var label: String
    var hint: String
    var focus: FocusState<Bool>.Binding?
    @FocusState private var focused: Bool
    @Environment(\.spaceChromeTheme) private var chromeTheme

    package init(_ placeholder: String, text: Binding<String>, label: String? = nil,
         hint: String = "", focus: FocusState<Bool>.Binding? = nil) {
        self.placeholder = placeholder
        _text = text
        self.label = label ?? placeholder
        self.hint = hint
        self.focus = focus
    }

    package var body: some View {
        let fieldFocus = focus ?? $focused
        HStack(spacing: Look.inset) {
            Image(systemName: "magnifyingglass").font(Look.fieldIcon)
                .foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain).font(Look.text)
                .focused(fieldFocus)
                .accessibilityLabel(label).accessibilityHint(hint)
            if !text.isEmpty {
                Button { text = ""; fieldFocus.wrappedValue = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Look.cardInset)
        .frame(height: Look.settingsSearch)
        .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Look.chipRadius)
                .strokeBorder(fieldFocus.wrappedValue ? Color.accentColor : .clear, lineWidth: 2)
        }
    }
}
