import SwiftUI
import vane
import VaneSettingsKit

// MARK: - Settings › Links

/// Air Traffic Control's card in the Links pane: one row per rule, read as a sentence.
/// ponytail: the rules are `@State` mirroring `AirTraffic.rules` rather than a published
/// store — nothing else in the app watches them, and the only reader (`URLHandling.open`)
/// re-reads defaults on every link. An Arc import adds rules behind an open pane, so they are
/// read again whenever a window comes forward.
package struct AirTrafficCard: View {
    @State private var rules = AirTraffic.rules
    /// The Spaces the destination picker offers. The Settings window outlives a close, so
    /// these are read again with the rules.
    @State private var spaces = Self.allSpaces()

    private static func allSpaces() -> [Space] {
        ProfileManager.shared.profiles.flatMap { ProfileManager.shared.spaces(for: $0.id) }
    }

    package init() {}

    package var body: some View {
        SettingsCard {
            ForEach($rules) { $rule in
                RuleRow(rule: $rule, spaces: spaces) { remove(rule.id) }
                    .contextMenu { moves(rule.id) }
                    .accessibilityActions { moves(rule.id) }
                    // Drag to reorder, because "first match wins" is the whole model and a
                    // list you cannot reorder is one you have to delete and retype.
                    .draggable(rule.id.uuidString)
                    // ponytail: the payload is the rule's id as a plain String, so the row
                    // lights up for any text drag and not only for another rule. `move`
                    // refuses anything that is not the id of a rule in this list, so such a
                    // drop changes nothing — macOS 26 favours the `(items, session) -> Void`
                    // overload, so that refusal has nowhere to be reported anyway. Ceiling:
                    // the highlight is keener than the drop. Upgrade path is a `Transferable`
                    // Rule with its own UTType, which is a type and an exported identifier
                    // for one settings row.
                    .dropDestination(for: String.self) { items, _ in
                        _ = move(items, above: rule.id)
                    }
            }
            HStack(spacing: Look.inset) {
                Button {
                    rules.append(AirTraffic.Rule())
                    save()
                } label: {
                    Label("Add a Rule", systemImage: "plus")
                        .font(Look.text)
                }
                .buttonStyle(PageHoverStyle())
                .foregroundStyle(Color.accentColor)
                .accessibilityHint("Adds a rule to the bottom of the list.")
                Spacer(minLength: Look.inset)
            }
            .padding(.horizontal, Look.cardInset)
            .frame(minHeight: Look.settingsRow)
            Footnote("Links from other apps are checked against these rules in order, and the "
                     + "first one that matches decides where the link opens. Drag a rule to "
                     + "move it up. A link that matches nothing follows the setting above.")
        }
        // Every edit writes straight through: a settings window has no Save button, and a
        // rule that only existed until the window closed would be a bug you cannot see.
        .onChange(of: rules) { save() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            spaces = Self.allSpaces()
            if rules != AirTraffic.rules { rules = AirTraffic.rules }
        }
    }

    private func save() { AirTraffic.rules = rules }

    private func remove(_ id: UUID) { rules.removeAll { $0.id == id } }

    /// The drag's order, for a keyboard and for VoiceOver.
    @ViewBuilder private func moves(_ id: UUID) -> some View {
        Button("Move Up") { step(id, -1) }.disabled(rules.first?.id == id)
        Button("Move Down") { step(id, 1) }.disabled(rules.last?.id == id)
    }

    private func step(_ id: UUID, _ by: Int) {
        guard let from = rules.firstIndex(where: { $0.id == id }), rules.indices.contains(from + by) else { return }
        rules.swapAt(from, from + by)
    }

    /// Dropping rule A on rule B puts A where B was — the one gesture, and enough to build
    /// any order out of. Returns false when the drag was not one of ours, which is what
    /// makes a dragged link or a dragged file bounce back instead of scrambling the list.
    private func move(_ items: [String], above target: UUID) -> Bool {
        guard let dragged = items.first.flatMap(UUID.init(uuidString:)),
              let order = AirTraffic.reordered(rules.map(\.id), moving: dragged, onto: target)
        else { return false }
        rules = order.compactMap { id in rules.first { $0.id == id } }
        return true
    }
}

/// "When a link [contains ▾] [pattern] open in [destination ▾] −", laid out on the settings
/// row grid so it sits in the card like every other row.
private struct RuleRow: View {
    @Binding var rule: AirTraffic.Rule
    let spaces: [Space]
    let remove: () -> Void

    /// Two profiles can each have a "Work".
    private func label(_ space: Space) -> String {
        let profiles = ProfileManager.shared.profiles
        guard profiles.count > 1, let owner = profiles.first(where: { $0.id == space.profileID }) else { return space.name }
        return "\(space.name) (\(owner.name))"
    }

    /// True when the rule points at a Space that is gone.
    private var orphaned: Bool {
        rule.destination != AirTraffic.Destination.littleTag
            && rule.destination != AirTraffic.Destination.recentTag
            && !spaces.contains { $0.id.uuidString == rule.destination }
    }

    var body: some View {
        HStack(spacing: Look.inset) {
            Text("When a link").font(Look.text).foregroundStyle(Look.inkPrimary)
            Picker("", selection: $rule.match) {
                ForEach(AirTraffic.Match.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
            .accessibilityLabel("How this rule matches")
            TextField("", text: $rule.pattern, prompt: Text("figma.com"))
                .ruleField().frame(minWidth: 100)
                .accessibilityLabel("What this rule matches")
            Text("open in").font(Look.text).foregroundStyle(Look.inkPrimary)
            Picker("", selection: $rule.destination) {
                Text("Little Vane").tag(AirTraffic.Destination.littleTag)
                Text("Most Recent Space").tag(AirTraffic.Destination.recentTag)
                // A Space is offered by name; the tag it carries is its id, so renaming one
                // keeps the rule pointing at it.
                ForEach(spaces) { Text(label($0)).tag($0.id.uuidString) }
                // A rule aimed at a Space that has since been deleted has no row to select, and a Picker with no matching tag
                // draws blank. `route` already skips such a rule; this is what says so on
                // screen, so the fix is to pick a real destination rather than to wonder why
                // the row does nothing.
                if orphaned {
                    Text("Deleted Space").tag(rule.destination)
                }
            }
            .labelsHidden().fixedSize()
            .accessibilityLabel("Where a matching link opens")
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                .accessibilityLabel("Remove this rule")
        }
        .padding(.horizontal, Look.cardInset)
        .frame(minHeight: Look.settingsRow)
        .contentShape(.rect)          // the whole row is the drag handle, not just the text
    }
}

/// A text field that reads as a control rather than a hole in the card. The same shape
/// SettingsWindow's own fields have; duplicated rather than exported because one modifier
/// is not worth a shared file, and this is the only user outside that file.
private extension View {
    func ruleField() -> some View {
        textFieldStyle(.plain).font(Look.text)
            .padding(.horizontal, Look.inset)
            .frame(height: Look.control)
            .background(Look.controlFill, in: .rect(cornerRadius: Look.chipRadius))
    }
}
