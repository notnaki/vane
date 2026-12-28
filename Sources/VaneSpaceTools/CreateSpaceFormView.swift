import SwiftUI
import vane

/// Arc's Create a Space: the sidebar's sections give way to a name, a profile, a theme and
/// two buttons. Nothing exists until Create Space is pressed; Cancel puts the sections back.
struct CreateSpaceFormView: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var store: TabStore
    @ObservedObject private var profiles = ProfileManager.shared
    @State private var name = ""
    @State private var profile: Profile?
    @State private var colorHex: String?
    @State private var theming = false
    @FocusState private var naming: Bool
    /// Under the Library or hidden, the sidebar around it stays enabled (see
    /// `LibrarySidebarCover`); this form's Return and Escape buttons must not fire.
    private var inert: Bool { store.libraryOpen || !store.sidebarShown && !store.sidebarPeeking }

    private var chosenProfile: Profile {
        // Looked up again: Settings can rename or delete the picked one while the form is open.
        profiles.profiles.first { $0.id == profile?.id }
            ?? profiles.profiles.first { $0.id == store.profileID } ?? profiles.active
    }

    var body: some View {
        VStack(spacing: Look.inset) {
            Spacer(minLength: Look.rowHeight)
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Look.inkSecondary)
                .padding(.bottom, Look.inset)
                .accessibilityHidden(true)
            Text("Create a Space").font(Look.dialogTitle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Look.inkPrimary)
            Text("Separate your tabs for life, work, projects, and more.")
                .font(Look.text).foregroundStyle(Look.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, Look.inset * 2)
            field {
                Image(systemName: "plus.square.dashed").frame(width: Look.tileIcon).accessibilityHidden(true)
                TextField("Space name…", text: $name)
                    .textFieldStyle(.plain)
                    .focused($naming)
                    .onSubmit(create)
            }
            field {
                Image(systemName: "person.crop.square").frame(width: Look.tileIcon).accessibilityHidden(true)
                Text("Profile")
                Spacer(minLength: 0)
                Menu {
                    ForEach(profiles.profiles) { p in
                        Button(p.name) { profile = p }
                    }
                } label: {
                    Text(chosenProfile.name).lineLimit(1)
                }
                .menuStyle(.borderlessButton).tint(Look.inkSecondary)
            }
            field {
                Image(systemName: "paintbrush").frame(width: Look.tileIcon).accessibilityHidden(true)
                Button(colorHex == nil ? "Choose a Theme" : "Theme") { theming.toggle() }
                    .buttonStyle(.plain)
                    .accessibilityValue(colorHex.flatMap { ThemeColor(hex: $0)?.spokenName } ?? "")
                Spacer(minLength: 0)
                if let colorHex, let color = Color(hex: colorHex) {
                    Circle().fill(color).frame(width: 14, height: 14)
                }
            }
            if theming {
                // The first page of the theme editor's own swatches: one tap, one colour.
                // The full editor, with its gradients and grain, is a right-click away once
                // the Space exists.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Look.swatch * 0.6),
                                           spacing: Look.inset / 2)], spacing: Look.inset / 2) {
                    ForEach(Look.themeSwatches.prefix(Look.swatchPage), id: \.self) { hex in
                        Button { colorHex = hex; theming = false } label: {
                            Circle().fill(Color(hex: hex) ?? .clear)
                                .frame(width: Look.swatch * 0.6, height: Look.swatch * 0.6)
                                .overlay(Circle().stroke(Look.inkPrimary,
                                                         lineWidth: colorHex == hex ? 2 : 0))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Theme colour, \(ThemeColor(hex: hex)?.spokenName ?? hex)")
                        .accessibilityAddTraits(colorHex == hex ? .isSelected : [])
                    }
                }
                .padding(.vertical, Look.inset / 2)
            }
            Spacer(minLength: 0)
            Button(action: create) {
                Text("Create Space").font(Look.rowTitle).frame(maxWidth: .infinity)
                    .frame(height: Look.rowHeight)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(cleaned == nil)
            Button {
                store.showWorkspaceTemplates(for: chosenProfile.id, creatingSpace: true, creationName: cleaned)
            } label: {
                Label("Use Template", systemImage: "rectangle.stack")
                    .font(Look.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: Look.rowHeight)
                    .contentShape(.rect)
            }
            .buttonStyle(TactileButtonStyle())
            .foregroundStyle(Look.inkSecondary)
            Button("Cancel") { store.cancelCreatingSpace() }
                .buttonStyle(.plain)
                .foregroundStyle(Look.inkSecondary)
                .keyboardShortcut(.cancelAction)
                .padding(.bottom, Look.inset)
        }
        .padding(.horizontal, Look.inset)
        .disabled(inert)
        .onAppear { naming = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Create a Space")
    }

    private var cleaned: String? { TabActions.cleanName(name) }

    private func create() {
        guard let cleaned else { return }
        store.createSpace(named: cleaned, in: chosenProfile, colorHex: colorHex)
    }

    @ViewBuilder private func field<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Look.rowSpacing) { content() }
            .font(Look.rowTitle)
            .foregroundStyle(Look.inkPrimary)
            .padding(.horizontal, Look.rowInset)
            .frame(height: Look.rowHeight)
            .background(chromeTheme.selected, in: .rect(cornerRadius: Look.pillRadius))
    }
}
