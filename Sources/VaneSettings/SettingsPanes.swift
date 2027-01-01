import AppKit
import SwiftUI
import vane
import VaneCommands
import VaneCore
import VaneUpdater
import VaneLinks
import VaneSettingsKit

/// The vertical rhythm of a pane: cards a gap apart.
struct Pane<Content: View>: View {
    var spacing: CGFloat = Look.inset * 1.5
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.top, Look.inset * 2)
    }
}

/// A text field that reads as a control rather than a hole in the card.
struct FieldStyle: ViewModifier {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).font(Look.text)
            .padding(.horizontal, Look.inset)
            .frame(height: Look.settingsControl)
            .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
    }
}

extension View {
    func settingsField() -> some View { modifier(FieldStyle()) }
}

// MARK: - General

struct GeneralPane: View {
    @ObservedObject var selection: SettingsSelection
    @AppStorage("warnBeforeQuit") private var warnQuit = true
    @AppStorage("checkForUpdates") private var autoUpdate = true
    @AppStorage(UpdateChannel.preferenceKey) private var updateChannel = UpdateChannel.stable.rawValue
    @AppStorage(InteractionSounds.preferenceKey) private var interactionSounds = false
    @AppStorage(TrackpadHaptics.preferenceKey) private var trackpadHaptics = true
    @State private var isDefault = URLHandling.isDefaultBrowser
    @AppStorage("homepage") private var homepage = ""
    @AppStorage(WindowTitle.preferenceKey) private var pageTitlesInWindows = true
    @AppStorage(PictureInPicture.prefKey) private var autoPiP = true
    @State private var restore = Prefs.restoreSession
    @State private var afterCrash = Prefs.afterCrash
    @State private var toastSeconds = Prefs.toastSeconds
    @State private var stackSplits = Prefs.stackSplits

    private func reload() {
        isDefault = URLHandling.isDefaultBrowser
        restore = Prefs.restoreSession
        afterCrash = Prefs.afterCrash
        toastSeconds = Prefs.toastSeconds
        stackSplits = Prefs.stackSplits
    }

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Default browser", icon: "globe", tint: .blue) {
                    Button(isDefault ? "Vane is your default browser" : "Make Vane Default…") {
                        URLHandling.makeDefaultBrowser { isDefault = URLHandling.isDefaultBrowser }
                    }
                    .disabled(isDefault)
                }
                SettingsRow("Warn before quitting", icon: "hand.raised.fill", tint: .red) {
                    Toggle("Warn before quitting", isOn: $warnQuit).labelsHidden()
                }
                SettingsRow("Interaction sounds", icon: "speaker.wave.2.fill", tint: .blue) {
                    Toggle("Play subtle interaction sounds", isOn: $interactionSounds).labelsHidden()
                        .onChange(of: interactionSounds) { _, enabled in
                            if enabled { InteractionSounds.play(.copy) }
                        }
                }
                SettingsRow("Trackpad haptics", icon: "hand.point.up.left.fill", tint: .orange) {
                    Toggle("Trackpad haptics", isOn: $trackpadHaptics).labelsHidden()
                        .help("Tap a Force Touch trackpad when a drag snaps into place.")
                }
            }

            SettingsCard(divided: false) {
                DataRow(icon: "rectangle.on.rectangle", tint: .purple, title: "Previews") {
                    selection.id = "previews"
                }
                DataRow(icon: "person.fill", tint: .green, title: "Search, downloads, and profiles") {
                    selection.id = "profiles"
                }
            }

            SettingsDisclosure("Windows and Tabs", summary: "Startup, homepage, and Split View",
                               icon: "macwindow", tint: .green) {
                SettingsCard {
                    SettingsRow("Show page titles in window titles", icon: "macwindow", tint: .green) {
                        Toggle("Show page titles in window titles", isOn: $pageTitlesInWindows).labelsHidden()
                    }
                    Footnote("Helps password managers, window switchers, and accessibility tools identify the active page. Private windows always use a generic title.")
                    SettingsRow("Reopen windows and tabs on launch", icon: "arrow.counterclockwise", tint: .green) {
                        Toggle("Reopen windows and tabs on launch", isOn: $restore).labelsHidden()
                            .onChange(of: restore) { Prefs.restoreSession = restore }
                    }
                    SettingsRow("If Vane didn’t quit cleanly", icon: "arrow.clockwise", tint: .green) {
                        Picker("After an unclean exit", selection: $afterCrash) {
                            ForEach(Prefs.afterCrashChoices, id: \.key) { Text($0.name).tag($0.key) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: afterCrash) { Prefs.afterCrash = afterCrash }
                    }
                    SettingsRow("Homepage", icon: "house.fill", tint: .green) {
                        TextField("Homepage", text: $homepage, prompt: Text(Prefs.homepage.absoluteString))
                            .onSubmit {
                                if let url = Search.url(for: homepage) { homepage = url.absoluteString }
                            }
                            .settingsField().frame(width: 280)
                    }
                    SettingsRow("Open new Split Views", icon: "rectangle.split.2x1", tint: .green) {
                        Picker("Open new Split Views", selection: $stackSplits) {
                            Text("Side by side").tag(false)
                            Text("Stacked").tag(true)
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: stackSplits) { Prefs.stackSplits = stackSplits }
                    }
                }
            }

            SettingsDisclosure("Media and Notifications", summary: "Picture in Picture and notification timing",
                               icon: "pip", tint: .purple) {
                SettingsCard {
                    SettingsRow("Automatically enter Picture in Picture", icon: "pip", tint: .purple) {
                        Toggle("Automatically enter Picture in Picture", isOn: $autoPiP).labelsHidden()
                    }
                    Footnote("Keep a playing video in view when you leave its tab, Space or profile. Return to its tab to put it back in the page.")
                    SettingsRow("Show notifications for", icon: "bell.fill", tint: .purple) {
                        Picker("Show notifications for", selection: $toastSeconds) {
                            ForEach(Prefs.toastChoices, id: \.seconds) { Text($0.name).tag($0.seconds) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: toastSeconds) { Prefs.toastSeconds = toastSeconds }
                    }
                }
            }

            SettingsDisclosure("Updates", summary: "Automatic checks and release channel",
                               icon: "arrow.triangle.2.circlepath", tint: .blue) {
                SettingsCard {
                    SettingsRow("Check for updates automatically", icon: "arrow.triangle.2.circlepath", tint: .blue) {
                        Toggle("Automatically check for Vane updates", isOn: $autoUpdate).labelsHidden()
                            .onChange(of: autoUpdate) { UpdaterHooks.reschedule() }
                    }
                    UpdateChannelSettings(selection: $updateChannel)
                }
            }
        }
        .onAppear { reload() }
        // Changed in System Settings, or on another Mac, while this window was behind.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if SettingsWindow.holds(note.object as? NSWindow) { reload() }
        }
    }
}

/// The command bar's look. Its AI assistant lives in Max with the other AI choices.
struct CommandBarSettings: View {
    @AppStorage(Look.barVisibleRowsKey) private var visibleRows = Look.barVisibleRows
    @AppStorage(Look.barTopKey) private var barTop = Look.barTop
    @AppStorage(Look.barAnimationsKey) private var barAnimations = true

    var body: some View {
        SettingsCard {
            SettingsRow("Results shown", icon: "list.bullet", tint: .blue) {
                Stepper("\(Look.clampedVisibleRows(visibleRows))", value: $visibleRows,
                        in: Look.barVisibleRowsRange)
                Button("Reset") { visibleRows = Look.barVisibleRows }
                    .controlSize(.small)
                    .disabled(Look.clampedVisibleRows(visibleRows) == Look.barVisibleRows)
                    .accessibilityLabel("Reset results shown")
            }
            SettingsRow("Bar position", icon: "rectangle.topthird.inset.filled", tint: .blue) {
                Slider(value: $barTop, in: Look.barTopRange) { Text("Bar position") }
                    minimumValueLabel: { Text("Top") } maximumValueLabel: { Text("Middle") }
                    .labelsHidden().frame(width: 220)
                Button("Reset") { barTop = Look.barTop }
                    .controlSize(.small)
                    .disabled(barTop == Look.barTop)
                    .accessibilityLabel("Reset bar position")
            }
            SettingsRow("Animate results", icon: "waveform.path", tint: .blue) {
                Toggle("Animate results", isOn: $barAnimations).labelsHidden()
            }
        }
    }
}

/// Native controls keep channel choice beside the existing automatic-check preference.
struct UpdateChannelSettings: View {
    @Binding var selection: String

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow("Update channel", icon: "arrow.triangle.branch", tint: .blue) {
                Picker("Update channel", selection: Binding(
                    get: { selection },
                    set: { value in
                        Motion.animate(Look.quick) { selection = value }
                        UpdaterHooks.channelChanged()
                    }
                )) {
                    ForEach(UpdateChannel.allCases, id: \.rawValue) { channel in
                        Text(channel.title).tag(channel.rawValue)
                    }
                }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
            }
            Footnote(UpdateChannel.stored(selection).explanation)
                .contentTransition(.opacity)
        }
    }
}

struct PreviewsPane: View {
    @AppStorage(LibraryHoverCategory.key) private var libraryPreview = "downloads"

    @AppStorage(TabPreviewCard.key) private var tabPreviews = true
    @AppStorage("favouritePreviews") private var favourites = true
    @AppStorage("favouritePreviews.github") private var favouriteGitHub = true
    @AppStorage("favouritePreviews.gmail") private var favouriteGmail = true
    @AppStorage("favouritePreviews.calendar") private var favouriteCalendar = true

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Show tab previews on hover", icon: "rectangle.on.rectangle.angled", tint: .purple) {
                    Toggle("Show tab previews on hover", isOn: $tabPreviews).labelsHidden()
                }
                Footnote("Rest the pointer on a sidebar tab to see how its page last looked. Asleep tabs show their last picture and are never woken for it.")
            }
            SettingsCard {
                SettingsRow("Preview favourites on hover", icon: "star.fill", tint: .purple) {
                    Toggle("Preview favourites on hover", isOn: $favourites).labelsHidden()
                }
                SettingsRow("GitHub pull requests", icon: "arrow.triangle.pull", tint: .purple) { Toggle("GitHub favourite previews", isOn: $favouriteGitHub).labelsHidden().disabled(!favourites) }
                SettingsRow("Gmail inbox", icon: "envelope.fill", tint: .purple) { Toggle("Gmail favourite previews", isOn: $favouriteGmail).labelsHidden().disabled(!favourites) }
                SettingsRow("Google Calendar events", icon: "calendar", tint: .purple) { Toggle("Google Calendar favourite previews", isOn: $favouriteCalendar).labelsHidden().disabled(!favourites) }
                Footnote("Uses each favourite’s profile and signed-in website session. Loading a preview visits the site. Data stays in memory; unsupported page layouts show Open Site. Focus a favourite and press ⌥↓ to preview it. Private windows show a fallback.")
            }
            SettingsCard {
                SettingsRow("Library hover preview", icon: "books.vertical.fill", tint: .purple) {
                    Picker("Library hover preview", selection: $libraryPreview) {
                        ForEach(LibraryHoverCategory.allCases) { category in
                            Text(category.title).tag(category.rawValue)
                        }
                    }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                Footnote("Hover the sidebar bucket to see up to four items from this section, with the newest at the bottom. Downloads is the default. Off hides the preview. Private windows show only their own downloads, media, and archived tabs.")
            }
        }
        .onChange(of: favourites) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteGitHub) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteGmail) { FavouritePreviews.shared.preferencesChanged() }
        .onChange(of: favouriteCalendar) { FavouritePreviews.shared.preferencesChanged() }
    }
}

// MARK: - Profiles

/// Use the Library's existing Space editor, never a private window's Archive fallback.
struct ManageSpacesButton: View {
    var body: some View {
        Button("Manage Spaces…") {
            let store = TabStore.all.last { !$0.isPrivate && !$0.isLittle && !$0.isParked && $0.window != nil }
                ?? Windows.open()
            store.window?.makeKeyAndOrderFront(nil)
            Library.open(.spaces, in: store)
        }
        .fixedSize()
        .help("Open all Spaces in the Library in a regular browser window")
    }
}

struct ProfilesPane: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var selection: SettingsSelection
    @ObservedObject private var manager = ProfileManager.shared
    private var selected: UUID {
        get { selection.profileID ?? manager.active.id }
        nonmutating set { selection.profileID = newValue }
    }
    @AppStorage("searchEngine") private var engineID = Search.defaultEngine.id
    @AppStorage("searchSuggestions") private var suggestions = false
    @State private var archiveAfter = Prefs.archiveAfter
    /// Non-nil while a profile row is an editable field rather than a label.
    @State private var renaming: UUID?
    @State private var draft = ""
    /// The right-hand name field. Separate from `draft` on purpose: focusing a TextField
    /// writes through its binding, so sharing one would put the list row into rename mode
    /// the moment the field was touched.
    @State private var name = ""
    /// The profile `name` was read from: what was typed still belongs to it after another is selected.
    @State private var nameOwner: UUID?
    /// The name as last read. Only typing over it renames: another Mac may have, meanwhile.
    @State private var nameRead = ""
    @FocusState private var nameFocused: Bool
    /// Spaces come off disk, so they are read once per selection rather than per redraw.
    @State private var spaces: [Space] = []
    @State private var newSpace = ""
    /// Where this profile's downloads go, and whether it asks first. Read on selection
    /// rather than through @AppStorage: the key is per profile, so it changes as the
    /// selection does.
    @State private var downloadDirectory = DownloadLocation.systemDownloads
    @State private var askWhereToSave = false
    @State private var screenshotsInMedia = false
    /// So a row that has just become a text field is the one the keystrokes go to.
    @FocusState private var renameFocused: Bool

    private var profile: Profile {
        manager.profiles.first { $0.id == selected } ?? manager.profiles[0]
    }

    var body: some View {
        Pane {
            Text("Profiles keep logins, history and extensions separate. Spaces group tabs inside a profile. "
                 + "Spaces in the same profile share logins and history.")
                .font(Look.text)
                .fixedSize(horizontal: false, vertical: true)

            if !manager.saveFailures.isEmpty {
                ProfileSaveNotice(manager: manager)
            }

            HStack(alignment: .top, spacing: 10) {
                // The list runs the full height of the controls beside it, like Arc's, so
                // the two columns read as one layout rather than a card and a stack.
                list.frame(width: 200).frame(maxHeight: .infinity)
                VStack(alignment: .leading, spacing: Look.inset * 1.5) {
                    SettingsSection("Spaces in \(profile.name)") {
                        spacesCard
                        HStack {
                            Text("Edit names, icons and themes in the Library.")
                                .font(Look.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            ManageSpacesButton()
                        }.padding(.horizontal, Look.cardInset)
                    }
                    SettingsSection("Profile details") { identity }
                    searchCard
                    downloadsCard
                    SettingsSection("Your Data and Settings") { data }
                }
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if SettingsWindow.holds(note.object as? NSWindow) { spaces = manager.spaces(for: profile.id) }
        }
        // Not `renaming = nil` here: creating a profile selects it *and* opens its row for
        // renaming, and this fires after both.
        .onChange(of: selected) { commitName(); nameOwner = nil; reload() }
        .onChange(of: nameFocused) { if !nameFocused { commitName() } }
        .onChange(of: renameFocused) { if !renameFocused { commitRename() } }
        .onChange(of: manager.profiles) { reload() }
        // Switching panes or closing Settings removes the fields without a focus change. The
        // window is kept on close, so its view may not disappear: commit on the close too.
        .onDisappear { commitRename(); commitName() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if SettingsWindow.holds(note.object as? NSWindow) { commitRename(); commitName() }
        }
    }

    // MARK: the list

    private var list: some View {
        SettingsCard(divided: false) {
            Text("Your Profiles").font(Look.caption).foregroundStyle(Look.inkSecondary)
                .padding(.horizontal, Look.cardInset)
                .frame(maxWidth: .infinity, minHeight: Look.settingsRow, alignment: .leading)
            Hairline()
            VStack(spacing: 0) {
                ForEach(Array(manager.profiles.enumerated()), id: \.element.id) { i, p in
                    if i > 0 { Hairline().padding(.horizontal, Look.cardInset) }
                    row(p)
                }
            }
            .padding(.vertical, Look.inset / 2)
            Spacer(minLength: 0)
            Hairline()
            HStack(spacing: 0) {
                Button { add() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New Profile")
                rule
                Button { remove() } label: { Image(systemName: "minus") }
                    .accessibilityLabel("Delete Profile")
                    .disabled(manager.profiles.count < 2)
                rule
                Button { commitRename(); draft = profile.name; renaming = profile.id } label: {
                    Image(systemName: "pencil")
                }
                .accessibilityLabel("Rename Profile")
            }
            .buttonStyle(PageHoverStyle())
            .foregroundStyle(.secondary)
            .frame(height: Look.settingsRow)
            .padding(.horizontal, Look.inset)
        }
    }

    /// Between the list's footer buttons, the way Arc rules them apart.
    private var rule: some View {
        Rectangle().fill(Look.hairline)
            .frame(width: 1, height: Look.rowHeight - Look.inset)
            .padding(.horizontal, Look.inset + 2)
    }

    @ViewBuilder private func row(_ p: Profile) -> some View {
        if renaming == p.id {
            rowCard(p) {
                TextField("", text: $draft)
                    .textFieldStyle(.plain).font(Look.text)
                    .focused($renameFocused)
                    .onAppear { renameFocused = true }
                    .onSubmit { commitRename() }
                    .accessibilityLabel("Profile name")
            }
        } else {
            // A button, so the keyboard and VoiceOver can choose a profile too.
            Button { commitRename(); selected = p.id } label: {
                rowCard(p) {
                    Text(p.name).font(Look.text).foregroundStyle(Look.inkPrimary)
                    Spacer(minLength: Look.inset)
                    Text(spaceCount(p)).font(Look.caption).foregroundStyle(Look.inkSecondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(p.id == selected ? [.isSelected] : [])
        }
    }

    private func rowCard(_ p: Profile, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: Look.inset, content: content)
        .padding(.horizontal, Look.inset)
        // Arc's list rows: a 32pt fill set 15 in from the card, on a 40 pitch.
        .frame(height: Look.listRow)
        .background(p.id == selected ? chromeTheme.accentSelected : .clear,
                    in: .rect(cornerRadius: Look.chipRadius))
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, Look.listRowGap)
        .contentShape(.rect)
    }

    /// New profiles land in rename mode: naming a thing is the point of making it, and this
    /// is the settings surface, so it does not need Menu.swift's NSAlert prompt.
    private func add() {
        commitRename()
        let p = manager.create(name: "New Profile")
        selected = p.id
        draft = p.name
        renaming = p.id
        rebuild()
    }

    /// Whatever ends the editing keeps what was typed: Return, a click elsewhere, another row.
    private func commitRename() {
        guard let id = renaming else { return }
        renaming = nil
        rename(id, to: draft)
    }

    private func commitName() {
        if let nameOwner, name != nameRead { rename(nameOwner, to: name); nameRead = name }
    }

    private func rename(_ id: UUID, to typed: String) {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let old = manager.profiles.first(where: { $0.id == id })?.name, !typed.isEmpty, typed != old else { return }
        manager.rename(id, to: typed)
        rebuild()
    }

    private func remove() {
        renaming = nil
        let victim = profile
        guard confirm("Delete the profile “\(victim.name)”?", "Delete",
                      "Its history, bookmarks, saved passwords, cookies and extensions are "
                      + "deleted with it. This cannot be undone." + ProfileManager.recoveryNote) else { return }
        let wasActive = victim.id == manager.active.id
        Task { @MainActor in
            if await manager.deleteAsync(victim.id) {
                selected = manager.active.id
                if wasActive { _ = Windows.switchTo(profile: manager.active) }
                rebuild()
            } else {
                Toasts.show("Couldn’t delete profile", kind: .error, detail: "Its data was kept.")
            }
        }
    }

    // MARK: the profile

    /// Spoken names for `ProfileManager.palette`.
    private static let colourNames = ["#6E7DD2": "Indigo", "#D2795E": "Coral", "#4FA07A": "Green",
                                      "#B45FA8": "Purple", "#C7A03E": "Gold", "#5AA3C7": "Blue"]

    private var identity: some View {
        SettingsCard {
            SettingsRow("Name") {
                TextField("", text: $name)
                    .focused($nameFocused)
                    .onSubmit { commitName() }
                    .settingsField().frame(width: 200)
                    .accessibilityLabel("Profile name")
            }
            SettingsRow("Profile color") {
                HStack(spacing: Look.inset) {
                    ForEach(ProfileManager.palette, id: \.self) { hex in
                        // A button, so the keyboard and VoiceOver reach it, drawn as the plain swatch.
                        Button { manager.setColor(hex, for: profile.id) } label: {
                            Circle().fill(swatch(hex))
                                .frame(width: 18, height: 18)
                                .overlay {
                                    Circle().strokeBorder(Color.primary,
                                                          lineWidth: hex == profile.colorHex ? 2 : 0)
                                }
                                .contentShape(.circle)
                        }
                        .buttonStyle(PageHoverStyle(outset: 0))
                        .accessibilityLabel(Self.colourNames[hex] ?? "Colour \(hex)")
                        .accessibilityAddTraits(hex == profile.colorHex ? [.isSelected] : [])
                    }
                }
            }
        }
    }

    private var spacesCard: some View {
        SettingsCard {
            ForEach(spaces) { space in
                SettingsRow(space.name) {
                    Button {
                        guard confirm("Delete the Space “\(space.name)”?", "Delete",
                                      "Its tabs and pinned tabs will move to the Archive.") else { return }
                        Task { @MainActor in
                            _ = await Spaces.deleteAsync(space.id, in: space.profileID)
                            reload(); rebuild()
                        }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                        .accessibilityLabel("Delete the space \(space.name)")
                }
            }
            SettingsRow("New Space…") {
                TextField("", text: $newSpace, prompt: Text("Name"))
                    .onSubmit {
                        let name = newSpace.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        manager.createSpace(name: name, in: profile.id)
                        for store in TabStore.all where store.profileID == profile.id {
                            store.resolveStaleSpace()
                            store.spacesChanged()
                        }
                        newSpace = ""
                        reload(); rebuild()
                    }
                    .settingsField().frame(width: 200)
                    .accessibilityLabel("New Space name")
            }
        }
    }

    private var searchCard: some View {
        SettingsCard {
            SettingsRow("Search engine", icon: "magnifyingglass", tint: .blue) {
                // The engine searches use, also while the saved one is missing here. Saved only when
                // chosen: iCloud would carry a default written by a look at this pane as a choice.
                Picker("Search engine", selection: Binding(get: { _ = engineID; return Search.current.id }, set: { engineID = $0 })) {
                    ForEach(Search.all) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().frame(width: 145, alignment: .trailing)
            }
            SettingsRow("Manage search", icon: "slider.horizontal.3", tint: .blue) {
                Button("Search Settings…") { open(.search) }
            }
            SettingsRow("Include search engine suggestions", icon: "text.bubble.fill", tint: .blue) {
                Toggle("Include search engine suggestions", isOn: $suggestions).labelsHidden()
            }
            Footnote("Search and archive preferences apply to all profiles. Suggestions send what you type to your search engine; they stay off in private windows.")
        }
    }

    /// Arc keeps the download folder in Profiles, beside the search engine and the archive
    /// cadence — work and personal do not file their downloads in the same place.
    private var downloadsCard: some View {
        SettingsCard {
            SettingsRow("Archive tabs after", icon: "archivebox.fill", tint: .green) {
                Picker("Archive tabs after", selection: $archiveAfter) {
                    ForEach(Prefs.archiveChoices, id: \.after) { Text($0.name).tag($0.after) }
                }
                .labelsHidden().fixedSize()
                .onChange(of: archiveAfter) { Prefs.archiveAfter = archiveAfter }
            }
            SettingsRow("Download location", icon: "folder.fill", tint: .green) {
                Button(DownloadLocation.label(downloadDirectory)) {
                    if let picked = DownloadLocation.choose(for: profile.id,
                                                            current: downloadDirectory) {
                        downloadDirectory = picked
                    }
                }
                .help(downloadDirectory.path)
                .accessibilityLabel("Download location, \(downloadDirectory.path)")
                .accessibilityHint("Choose the folder downloads are saved into.")
                .disabled(askWhereToSave)
            }
            SettingsRow("Ask where to save each file", icon: "square.and.arrow.down", tint: .green) {
                Toggle("Ask where to save each file", isOn: $askWhereToSave).labelsHidden()
                    .onChange(of: askWhereToSave) {
                        DownloadLocation.setAskEveryTime(askWhereToSave, for: profile.id)
                    }
            }
            SettingsRow("Show screenshots in Media", icon: "camera.viewfinder", tint: .green) {
                // Turning it on is choosing the folder; a cancelled picker leaves it off.
                Toggle("Show screenshots in Media", isOn: Binding(get: { screenshotsInMedia }, set: { on in
                    if on { screenshotsInMedia = EaselHooks.chooseScreenshots() != nil }
                    else { EaselHooks.turnOffScreenshots(); screenshotsInMedia = false }
                })).labelsHidden()
            }
            Footnote("Only Today tabs auto-archive. Favourites and pinned tabs stay put. Downloads are saved to this profile’s folder. Screenshots you take with ⌘⇧3, ⌘⇧4 or ⌘⇧5 appear in Media for every profile except private windows.")
        }
    }

    private var data: some View {
        SettingsCard(divided: false) {
            VStack(spacing: 0) {
                // Arc's arrow rows open Chromium's pages in a tab; these open Vane's, for
                // this profile even when no Space uses it (Arc's rows do nothing then).
                DataRow(icon: "lock.fill", tint: .blue, title: "Privacy and Security") { open(.privacy) }
                // The same place Menu.swift's Manage Saved Passwords… goes.
                DataRow(icon: "key.fill", tint: .green, title: "Passwords") { open(.passwords) }
                DataRow(icon: "externaldrive.fill", tint: .blue, title: "Website Data") { open(.siteData) }
                DataRow(icon: "trash.fill", tint: .red, title: "Clear Browsing Data") { open(.clearBrowserData) }
            }
            .padding(.vertical, Look.inset / 2)
        }
    }

    private func open(_ section: VaneSettingsSection) {
        VanePages.open(.settings(section), profileID: profile.id)
    }

    private func reload() {
        spaces = manager.spaces(for: profile.id)
        if !nameFocused || nameOwner != profile.id { name = profile.name; nameRead = name; nameOwner = profile.id }
        downloadDirectory = DownloadLocation.directory(for: profile.id)
        askWhereToSave = DownloadLocation.askEveryTime(for: profile.id)
        screenshotsInMedia = EaselHooks.screenshotsOn()
        archiveAfter = Prefs.archiveAfter
    }

    /// "1 Space", not "1 Spaces".
    private func spaceCount(_ p: Profile) -> String {
        let n = manager.spaces(for: p.id).count
        return n == 1 ? "1 Space" : "\(n) Spaces"
    }

    /// `colorHex` is the one place a hex colour is allowed — it is the user's own accent for
    /// a profile, not a colour this design chose. Anything unparseable falls back to the
    /// accent colour rather than to black.
    private func swatch(_ hex: String) -> Color {
        var value: UInt64 = 0
        guard Scanner(string: String(hex.drop { $0 == "#" })).scanHexInt64(&value) else {
            return .accentColor
        }
        return Color(.sRGB, red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

/// A row from Arc's "Your Data and Settings": a white glyph in a coloured square, a title,
/// and an arrow saying this goes somewhere.
struct DataRow: View {
    let icon: String
    let tint: Color
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Look.inset) {
                SettingsIcon(symbol: icon, tint: tint)
                Text(title).font(Look.text).foregroundStyle(Look.inkPrimary)
                Spacer(minLength: Look.inset)
                Image(systemName: "arrow.right").foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, Look.cardInset)
            .frame(height: Look.linkRow)
            .contentShape(.rect)
        }
        .buttonStyle(PageHoverStyle(outset: 0))
        // The label is an HStack, so VoiceOver would otherwise reach an unnamed button.
        .accessibilityLabel(title)
    }
}

// MARK: - Max

// MARK: - Links

struct LinksPane: View {
    @AppStorage(LinkTarget.key) private var externalLinks = LinkTarget.littleArc
    @AppStorage(LinkInteraction.Preferences.littleKey) private var littleLinks = true
    @AppStorage(LinkInteraction.Preferences.shiftKey) private var shiftPeek = true
    @AppStorage(CompactBar.prefKey) private var autoHideBar = false
    @AppStorage(LittleVaneHotKey.prefKey) private var fromAnyApp = false
    @AppStorage(TabBranches.preference) private var tabTrees = false
    @AppStorage(Peek.prefKey) private var peekLinks = true

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Open links from other apps in", icon: "macwindow.on.rectangle", tint: .green) {
                    Picker("Open links from other apps in", selection: $externalLinks) {
                        Text("Little Vane").tag(LinkTarget.littleArc)
                        Text("Current Space").tag(LinkTarget.currentSpace)
                    }
                    .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                Footnote("A Little Vane is a small window with one page and no sidebar: read "
                         + "it, then close it with \u{2318}W — or press \u{2318}O to keep it as a "
                         + "tab in a Space. Current Space puts every link straight into the "
                         + "window you already have open.")
            }

            SettingsCard {
                SettingsRow("Group linked tabs in trees", icon: "list.bullet.indent", tint: .green) {
                    Toggle("Group linked tabs in trees", isOn: $tabTrees).labelsHidden()
                }
                Footnote("New links opened beside a Today tab nest under it. Turning this off shows all tabs in a flat list.")
            }

            SettingsCard {
                SettingsRow("Open ⌥⌘-clicked links in Little Vane", icon: "macwindow", tint: .green) {
                    Toggle("Open ⌥⌘-clicked links in Little Vane", isOn: $littleLinks).labelsHidden()
                }
                SettingsRow("Open ⇧-clicked links in Peek", icon: "rectangle.on.rectangle", tint: .green) {
                    Toggle("Open ⇧-clicked links in Peek", isOn: $shiftPeek).labelsHidden()
                }
                Footnote("Hold ⌘ over a link to open a background tab, or ⇧⌘ to open and focus it. "
                         + "⌥ opens a link in Split View. The hint at the bottom of the page "
                         + "updates as you hold or release these keys.")
            }

            SettingsCard {
                SettingsRow("Open links from pinned tabs in Peek", icon: "rectangle.on.rectangle", tint: .green) {
                    Toggle("Open links from pinned tabs in Peek", isOn: $peekLinks).labelsHidden()
                }
                Footnote("Links to other sites open over your window, keeping your pinned tab in place. Escape closes the preview; ⌘O keeps it as a tab. Command-click opens a link in a new tab instead.")
            }

            SettingsCard {
                SettingsRow("New Little Vane from any app", icon: "keyboard", tint: .green) {
                    Toggle("New Little Vane from any app", isOn: $fromAnyApp).labelsHidden()
                }
                let chord = Keybindings.binding(for: .newLittleArc)
                Footnote(chord.isAssigned
                         ? "While Vane is running, press \(chord.display) in any app for a Little Vane to search "
                         + "or type an address in. Other apps can\u{2019}t use that shortcut while this is on. "
                         + "Change it in Shortcuts."
                         : "New Little Vane Window has no shortcut. Choose one in Shortcuts.")
            }

            SettingsCard {
                SettingsRow("Auto-hide toolbar in Little Vane", icon: "menubar.arrow.up.rectangle", tint: .green) {
                    Toggle("Auto-hide toolbar in Little Vane", isOn: $autoHideBar).labelsHidden()
                }
                Footnote("The page fills the window. Move the pointer to the top edge to show "
                         + "the toolbar over it; \u{2318}L and \u{21E7}\u{2318}C show it too. It stays while "
                         + "you use it, and always with VoiceOver. In full screen the top edge "
                         + "brings back the menu bar and the toolbar together.")
            }

            // Arc's Air Traffic Control, directly under the preference it overrides — a rule
            // only makes sense next to the default it is an exception to. See AirTraffic.swift.
            SettingsSection("Air Traffic Control") { AirTrafficCard() }

        }
    }
}

// MARK: - Search Settings

struct SearchPane: View {
    // The key `Search.current` reads. AppStorage so the picker redraws itself.
    @AppStorage("searchEngine") private var engineID = Search.defaultEngine.id
    // Absent = off. Deliberately not defaulted on: turning this on sends what you type to
    // the search engine before you press Return.
    @AppStorage("searchSuggestions") private var suggestions = false
    // Neither list is @Published, so the views mirror them and refresh on every mutation.
    @State private var engines = Search.all
    @State private var newName: String
    @State private var newTemplate: String
    @State private var bangs = Bangs.custom
    @State private var newBang: String
    @State private var newBangURL: String
    /// The sentence `Bangs.add` came back with when it refused.
    @State private var bangError: String?
    private let selection: SettingsSelection

    init(selection: SettingsSelection) {
        self.selection = selection
        let draft: [String] = selection.drafts["search"] ?? ["", "", "", ""]
        _newName = State(initialValue: draft[0])
        _newTemplate = State(initialValue: draft[1])
        _newBang = State(initialValue: draft[2])
        _newBangURL = State(initialValue: draft[3])
    }

    private var engineIsValid: Bool {
        !newName.trimmingCharacters(in: .whitespaces).isEmpty
            && Search.validTemplate(newTemplate.trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("Search engine", icon: "magnifyingglass", tint: .blue) {
                    Picker("Search engine", selection: Binding(get: { _ = engineID; return Search.current.id }, set: { engineID = $0 })) {
                        ForEach(engines) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                }
                SettingsRow("Search suggestions", icon: "text.bubble.fill", tint: .blue) {
                    Toggle("Search suggestions", isOn: $suggestions).labelsHidden()
                }
                ForEach(Search.custom) { engine in
                    SettingsRow(engine.name) {
                        Text(engine.queryTemplate).font(Look.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button {
                            Search.remove(engine)
                            engines = Search.all
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                            .accessibilityLabel("Remove the engine \(engine.name)")
                    }
                }
                SettingsRow("Add an engine") {
                    TextField("", text: $newName, prompt: Text("Name"))
                        .settingsField().frame(width: 100)
                        .accessibilityLabel("Engine name")
                    TextField("", text: $newTemplate,
                              prompt: Text("https://example.com/search?q=%s"))
                        .settingsField().frame(width: 230)
                        .accessibilityLabel("Engine address")
                    Button("Add") { addEngine() }
                        .disabled(!engineIsValid)
                }
                .onSubmit { addEngine() }
                Footnote("Suggestions send what you type to your search engine. A custom engine's "
                         + "address needs one %s where the search words go.")
            }

            SettingsCard {
                SettingsRow("Your bangs", icon: "exclamationmark", tint: .purple) {
                    Button("Remove All…") {
                        guard confirm(bangs.count == 1 ? "Remove your bang?" : "Remove your \(bangs.count) bangs?",
                                      "Remove All", "The built-in bangs stay.") else { return }
                        Bangs.reset(); bangs = Bangs.custom
                    }
                    .disabled(bangs.isEmpty)
                }
                ForEach(bangs) { bang in
                    SettingsRow("!" + bang.keyword) {
                        Text(bang.queryTemplate).font(Look.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button {
                            Bangs.remove(bang.keyword)
                            bangs = Bangs.custom
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                            .accessibilityLabel("Remove the bang !\(bang.keyword)")
                    }
                }
                SettingsRow("Add a bang") {
                    TextField("", text: $newBang, prompt: Text("!gh"))
                        .settingsField().frame(width: 70)
                        .accessibilityLabel("Bang")
                    TextField("", text: $newBangURL,
                              prompt: Text("https://github.com/search?q=%s"))
                        .settingsField().frame(width: 260)
                        .accessibilityLabel("Bang address")
                    Button("Add") { addBang() }
                        .disabled(newBang.isEmpty || newBangURL.isEmpty)
                }
                .onSubmit { addBang() }
                if let bangError {
                    Text(bangError).font(Look.text).foregroundStyle(.red)
                        .padding(.horizontal, Look.cardInset)
                        .padding(.vertical, Look.inset + 2)
                }
                Footnote("!gh swift searches GitHub. Yours win over the \(Bangs.builtIn.count) built in.")
            }
        }
        // Custom engines sync through iCloud: an engine another Mac added and chose would
        // otherwise be missing from the picker, which then shows no engine at all. This pane is
        // in a tab, not the Settings window, so it follows the saved list itself.
        .onReceive(SiteChanges.shared.$revision) { _ in engines = Search.all }
        .onChange(of: [newName, newTemplate, newBang, newBangURL]) { _, draft in selection.drafts["search"] = draft }
    }

    private func addEngine() {
        guard engineIsValid else { return }
        let name = newName.trimmingCharacters(in: .whitespaces)
        Search.add(SearchEngine(
            id: id(for: name), name: name,
            queryTemplate: newTemplate.trimmingCharacters(in: .whitespaces)))
        engines = Search.all
        newName = ""; newTemplate = ""
    }

    private func addBang() {
        guard !newBang.isEmpty, !newBangURL.isEmpty else { return }
        let result = Bangs.add(Bang(bang: newBang, newBang, newBangURL))
        switch result {
        case .rejected(let reason):
            bangError = reason
            axAnnounce(reason)
        case .accepted:
            bangError = nil
            newBang = ""; newBangURL = ""
            bangs = Bangs.custom
        }
    }

    /// ponytail: slugged name plus a counter. Two engines called the same thing is the
    /// only collision that matters and this is enough to stop it.
    private func id(for name: String) -> String {
        let base = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let slug = base.isEmpty ? "custom" : base
        var candidate = slug
        var n = 2
        while Search.all.contains(where: { $0.id == candidate }) {
            candidate = slug + String(n)
            n += 1
        }
        return candidate
    }
}

// MARK: - Advanced

/// A bounded detail page: search and reset stay visible while the animation rows scroll.
struct UIAnimationsPane: View {
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            HStack(spacing: Look.inset) {
                SettingsSearchField("Search animations", text: $query)
                Button("Reset All") { UIAnimation.resetAll() }
                    .controlSize(.large)
                    .help("Restore every animation speed, including hidden search results")
            }
            Text("Below 1× is slower; above 1× is faster. Changes apply to the next animation.")
                .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                let matches = UIAnimation.search(query)
                if matches.isEmpty {
                    SettingsCard {
                        Footnote("No animations found. Try “sidebar”, “tabs”, or “panels”.")
                    }
                } else {
                    SettingsSection("Animation Speeds") {
                        SettingsCard {
                            ForEach(matches) { UIAnimationSpeedRow(animation: $0) }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .animation(Motion.reduced ? nil : Look.quick, value: UIAnimation.search(query))
            Text("System Reduce Motion and Battery Saver still take priority. These settings affect Vane’s interface, not animations on websites.")
                .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, Look.inset * 2)
    }
}

struct UIAnimationSpeedRow: View {
    let animation: UIAnimation
    @AppStorage private var storedSpeed: Double

    init(animation: UIAnimation) {
        self.animation = animation
        _storedSpeed = AppStorage(wrappedValue: 1, animation.key, store: .vane)
    }

    private var speed: Double { UIAnimation.normalized(storedSpeed) }

    var body: some View {
        HStack(spacing: Look.inset * 2) {
            VStack(alignment: .leading, spacing: 4) {
                Text(animation.title).font(Look.text).foregroundStyle(Look.inkPrimary)
                Text(animation.detail).font(Look.footnote).foregroundStyle(Look.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: Look.inset) {
                HStack {
                    Text(UIAnimation.speedLabel(speed))
                        .font(Look.footnote).monospacedDigit()
                    Spacer(minLength: Look.inset)
                    Button("Reset") { animation.reset() }
                        .controlSize(.small)
                        .disabled(speed == 1)
                        .accessibilityLabel("Reset \(animation.title) speed")
                }
                // Equal slider stops map to the existing, deliberately non-linear choices.
                Slider(value: Binding(
                    get: { UIAnimation.step(for: speed) },
                    set: { storedSpeed = UIAnimation.speed(atStep: $0) }
                ), in: 0...Double(UIAnimation.speeds.count - 1), step: 1,
                       neutralValue: UIAnimation.step(for: 1)) {
                    Text("\(animation.title) speed")
                } tick: { SliderTick($0) }
                .labelsHidden()
                .accessibilityValue(UIAnimation.speedLabel(speed))
                .help("Drag or use the arrow keys to choose an animation speed")
            }
            .frame(width: 220)
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(animation.title)
    }
}

/// The "Keep these sites loaded" list. `Prefs.keepLoaded` is not observable, so the card
/// mirrors it and writes through on every change, like the engines in `SearchPane`.
struct KeepLoadedCard: View {
    @State private var rules = Prefs.keepLoaded
    @State private var newHost = ""
    @State private var newSubdomains = true
    /// Re-render when Settings becomes key again, so "Add Open Site" sees tabs opened meanwhile.
    @Environment(\.controlActiveState) private var activeState

    /// Sites open right now and not yet listed. Private tabs are left out: offering their
    /// hosts here would write private browsing into preferences.
    private var openHosts: [String] {
        let listed = Set(rules.map(\.host))
        let hosts = Suspension.allTabs.filter { !$0.isPrivate }
            .compactMap { $0.currentURL }.filter { $0.scheme == "http" || $0.scheme == "https" }
            .compactMap { $0.host?.lowercased() }
        return Set(hosts).subtracting(listed).sorted()
    }

    private func save(_ change: (inout [KeepLoadedRule]) -> Void) {
        Motion.animate(Look.quick) { change(&rules) }
        Prefs.keepLoaded = rules
    }

    private func add(_ host: String, subdomains: Bool) {
        save { all in
            if let index = all.firstIndex(where: { $0.host == host }) { all[index].subdomains = subdomains }
            else { all.append(KeepLoadedRule(host: host, subdomains: subdomains)) }
        }
    }

    var body: some View {
        let _ = activeState
        SettingsCard {
            SettingsRow("Keep these sites loaded", icon: "bolt.horizontal.fill", tint: .green) {
                Menu("Add Open Site") {
                    ForEach(openHosts, id: \.self) { host in
                        Button(host) { add(host, subdomains: false) }
                    }
                }
                .fixedSize().disabled(openHosts.isEmpty)
            }
            ForEach(rules, id: \.host) { rule in
                KeepLoadedRow(rule: rule) { edited in
                    save { all in
                        guard let index = all.firstIndex(of: rule) else { return }
                        if let edited { all[index] = edited } else { all.remove(at: index) }
                    }
                }
            }
            SettingsRow("Add a site") {
                TextField("", text: $newHost, prompt: Text("example.com"))
                    .settingsField().frame(width: 200)
                    .onSubmit(addTyped)
                    .accessibilityLabel("Site to keep loaded")
                Toggle("Subdomains", isOn: $newSubdomains).toggleStyle(.checkbox)
                Button("Add", action: addTyped)
                    .disabled(KeepLoadedRule.host(from: newHost) == nil)
            }
            Footnote("Vane never puts tabs on these sites to sleep for being idle, for being in "
                     + "a Space you have switched away from, for Battery Saver, or for memory "
                     + "pressure, including critical pressure. With Subdomains on, "
                     + "example.com also covers app.example.com. A rule follows the page a tab is "
                     + "on now, and stops applying when the tab leaves the site.")
            Footnote("The list applies to every profile and window. It only keeps pages that are "
                     + "already loaded; Vane never opens these sites at launch or sends requests "
                     + "to keep them alive. Loaded pages use memory and battery, and macOS can "
                     + "still end a page when the Mac sleeps or runs out of memory.")
        }
    }

    private func addTyped() {
        guard let host = KeepLoadedRule.host(from: newHost) else { return }
        add(host, subdomains: newSubdomains || newHost.trimmingCharacters(in: .whitespaces).hasPrefix(".")
                || newHost.trimmingCharacters(in: .whitespaces).hasPrefix("*."))
        newHost = ""; newSubdomains = true
    }
}

/// One rule: its host, the subdomain switch, and a remove button. `change(nil)` removes it.
/// ponytail: no in-place host editing; remove and re-add covers a typo.
struct KeepLoadedRow: View {
    let rule: KeepLoadedRule
    let change: (KeepLoadedRule?) -> Void

    var body: some View {
        HStack(spacing: Look.inset) {
            Text(rule.host).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Subdomains", isOn: Binding(
                get: { rule.subdomains },
                set: { change(KeepLoadedRule(host: rule.host, subdomains: $0)) }
            )).toggleStyle(.checkbox)
                .accessibilityLabel("Keep subdomains of \(rule.host) loaded")
            Button { change(nil) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                .accessibilityLabel("Stop keeping \(rule.host) loaded")
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: Look.settingsRow)
    }
}

struct AdvancedPane: View {
    @ObservedObject private var batterySaver = BatterySaver.shared
    @AppStorage("userAgent") private var userAgent = ""
    @AppStorage("inspector") private var inspector = true
    @State private var predictive = Prefs.predictiveLoading
    @AppStorage(ControlHooks.allowKey, store: .vane) private var agentControl = false
    /// Whether the switch is on as Vane reads it (the preference and its keychain marker),
    /// read on appear and whenever the preference changes rather than on every render.
    @State private var agentControlOn = false
    /// The last turn-on didn't hold: this build has no keychain of its own.
    @State private var agentControlRefused = false

    var body: some View {
        Pane(spacing: Look.inset / 2) {
            SettingsDisclosure("Performance", summary: "Battery Saver, sites kept loaded, and diagnostics",
                               icon: "battery.100percent", tint: .green) {
                SettingsCard {
                    SettingsRow("Battery Saver", icon: "battery.100percent", tint: .green) {
                        Picker("Battery Saver", selection: Binding(
                            get: { batterySaver.mode }, set: { batterySaver.setMode($0) }
                        )) {
                            ForEach(BatterySaver.Mode.allCases, id: \.self) {
                                Text($0.title).tag($0)
                            }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                    }
                    SettingsRow("Status") {
                        Label(batterySaver.isActive ? "Active" : "Inactive",
                              systemImage: batterySaver.isActive ? "bolt.fill" : "bolt")
                            .foregroundStyle(batterySaver.isActive ? Color.green : Color.secondary)
                    }
                    Footnote("Automatic turns on below 20% battery while unplugged. Always On keeps it active on any power source; Off disables it.")
                    Footnote("While active, eligible idle tabs sleep after five minutes, hover link previews pause, and sidebar motion is reduced. Active pages, pinned tabs in the Space you are in, media, private tabs, and unfinished forms stay protected. Sleeping tabs reload when you return.")
                }
                SettingsCard {
                    SettingsRow("Predictive loading (Experimental)", icon: "bolt.horizontal", tint: .green) {
                        Toggle("Predictive loading", isOn: $predictive).labelsHidden()
                            .onChange(of: predictive) { Prefs.predictiveLoading = predictive }
                    }
                    Footnote("Learns which tabs and Spaces you keep going back to and keeps them loaded, and opens a secure connection to a link you hover or a site the command bar shows before you open it. It never loads a page early. Uses more memory; pauses with Battery Saver or when memory runs low. Private windows are never learned from, and what it learns stays in memory on this Mac.")
                }
                KeepLoadedCard()
                SettingsSection("Diagnostics") { PerformanceSettingsCard() }
            }
            SettingsDisclosure("Developer", summary: "Browser identity, Web Inspector, extensions, and agent control",
                               icon: "chevron.left.forwardslash.chevron.right", tint: .blue) {
                SettingsCard {
                    SettingsRow("User agent", icon: "globe", tint: .blue) {
                        Picker("User agent", selection: Binding(
                            get: { BrowserIdentity.resolve(userAgent) },
                            set: { userAgent = $0 == safariUA ? "" : $0 })) {
                            ForEach(Settings.userAgents, id: \.value) { Text($0.name).tag($0.value) }
                        }
                        .labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: userAgent) { Settings.apply(); rebuild() }
                    }
                    SettingsRow("Allow Web Inspector", icon: "chevron.left.forwardslash.chevron.right", tint: .blue) {
                        Toggle("Allow Web Inspector", isOn: $inspector).labelsHidden()
                            .onChange(of: inspector) { Settings.apply(); rebuild() }
                    }
                    Footnote(Inspector.available
                             ? "Sites that sniff the browser see the user agent instead. Reload the "
                             + "page to apply it."
                             : "Sites that sniff the browser see the user agent instead. Reload the "
                             + "page to apply it. The in-app inspector is unavailable on this "
                             + "macOS — right-click → Inspect Element still works.")
                    SettingsRow("Extensions", icon: "puzzlepiece.extension.fill", tint: .blue) {
                        // Two controls on one line: the install sources share a menu, so the
                        // title keeps its width and the row its height.
                        HStack(spacing: Look.inset / 2) {
                            Menu("Install") {
                                Button("From Chrome Web Store…") { ExtensionHost.shared.chooseStoreInstall(); rebuild() }
                                Button("From a Folder or Safari Extension…") { ExtensionHost.shared.chooseAndInstall(); rebuild() }
                            }
                            .fixedSize()
                            Button("Manage…") {
                                VanePages.open(.extensions, profileID: ProfileManager.shared.active.id)
                            }
                        }
                    }
                    SettingsRow("Allow agents to control Vane", icon: "terminal", tint: .blue) {
                        // Shows the switch as Vane reads it; set only by this toggle, never by the
                        // stored value changing underneath it.
                        Toggle("Allow agents to control Vane", isOn: Binding(
                            get: { agentControl && agentControlOn },
                            set: {
                                ControlHooks.setAgentControl($0)
                                agentControlOn = ControlHooks.agentControlOn
                                agentControlRefused = $0 && !agentControlOn
                            })).labelsHidden()
                            .onAppear { agentControlOn = ControlHooks.agentControlOn }
                            .onChange(of: agentControl) { agentControlOn = ControlHooks.agentControlOn }
                    }
                    if agentControlRefused {
                        Footnote("This build can't keep agent control on: it is unsigned, so it has no keychain of its own to keep the switch in.")
                    }
                    Footnote("Lets the vane command-line tool (Vane.app/Contents/Helpers/vane) open tabs, read pages, click and type in them for "
                             + "agents running as you on this Mac. Its eval command can read anything a page can, including what you type "
                             + "into password fields, which is why this is off by default. It can't quit Vane, delete data, install "
                             + "extensions or change privacy and security settings; it may change a few others, like Battery Saver. Stop on the pill that shows while an agent works turns this off.")
                    Footnote("To type vane in a terminal and teach your agent to use it, run /Applications/Vane.app/Contents/Helpers/vane install-cli, "
                             + "then vane skills install --target claude-code or codex.")
                }
            }

            SettingsDisclosure("Backup and Restore", summary: "Export your library and recover saved data",
                               icon: "externaldrive.fill", tint: .green) {
                SyncHooks.backupPane()
            }

            SettingsDisclosure("Reset Vane", summary: "Erase all browsing data and settings",
                               icon: "trash.fill", tint: .red) {
                SettingsCard {
                    SettingsRow("Start over", icon: "trash.fill", tint: .red) {
                        Button("Erase Everything…") { ToolsHooks.eraseEverything() }
                    }
                    Footnote("Erase all profiles, Spaces, passwords, browsing data, extensions, and settings. Vane asks you to type a confirmation before starting over.")
                }
            }

        }
    }
}

// MARK: - Privacy and Security

/// Arc's "Privacy and Security" row opens Chromium's privacy page. Vane has no Chromium, so
/// this is the pane that row means: what is switched on to protect you, what has been
/// answered on your behalf per site, and the one button that takes it all back.
struct PrivacyPane: View {
    @ObservedObject var selection: SettingsSelection
    @AppStorage("httpsOnly") private var httpsOnly = true
    @State private var blocking = true
    @AppStorage(FolderUnlockMethod.key, store: UserDefaults.vane) private var folderUnlockMethod = FolderUnlockMethod.touchID
    @ObservedObject private var manager = ProfileManager.shared
    /// Out of UserDefaults, not a publisher: read again on each of `SiteChanges`' bumps.
    @State private var grants: [SitePermissions.Grant] = []
    @State private var httpExceptions: [String] = []
    @State private var deviceGrants: [DevicesHooks.Listed] = []
    @State private var boosted = false
    @State private var trustedAnyway = false
    @State private var clearing: Profile?
    @State private var managingData: Profile?

    private var profile: Profile {
        manager.profiles.first { $0.id == selection.profileID } ?? manager.active
    }

    var body: some View {
        Pane {
            SettingsCard {
                SettingsRow("HTTPS-Only Mode", icon: "lock.shield.fill", tint: .green) {
                    Toggle("HTTPS-Only Mode", isOn: $httpsOnly).labelsHidden().onChange(of: httpsOnly) { rebuild() }
                }
                SettingsRow("Block ads and trackers", icon: "hand.raised.fill", tint: .green) {
                    Toggle("Block ads and trackers", isOn: $blocking).labelsHidden()
                        .onChange(of: blocking) {
                            guard blocking != Blocker.enabled(for: profile.id) else { return }
                            Blocker.setEnabled(blocking, for: profile.id); rebuild()
                        }
                }
                Footnote("Ads and trackers are blocked on device.")
            }

            BlockerSettingsSection(profileID: profile.id, selection: selection)

            SettingsSection("Locked Folders") {
                SettingsCard {
                    SettingsRow("Unlock folders using", icon: "lock.fill", tint: .indigo) {
                        Picker("Folder unlock method", selection: $folderUnlockMethod) {
                            Text("Touch ID").tag(FolderUnlockMethod.touchID)
                            Text("System").tag(FolderUnlockMethod.system)
                        }.labelsHidden().fixedSize()
                    }
                    Footnote("Applies to every profile. Macs without Touch ID use system authentication automatically.")
                }
            }

            SettingsSection("Site Permissions") {
                SettingsCard {
                    if grants.isEmpty && deviceGrants.isEmpty && httpExceptions.isEmpty {
                        Footnote("No camera, microphone, location, notification, pop-up, font, display, link, MIDI, serial port, HID, USB or Bluetooth device decisions are saved, and no "
                                 + "site has been allowed to load without encryption.")
                    }
                    ForEach(grants) { grant in
                        SettingsRow(grant.scope.origin) {
                            Text("\(grant.what): \(grant.allowed ? "Allowed" : "Blocked")")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                SitePermissions.reset(grant)
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(grant.what.lowercased()) for \(grant.scope.origin)")
                        }
                    }
                    ForEach(deviceGrants) { entry in
                        SettingsRow(entry.origin) {
                            Text(entry.text)
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                entry.forget()
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                                .accessibilityLabel("Forget \(entry.name) for \(entry.origin)")
                        }
                    }
                    ForEach(httpExceptions, id: \.self) { host in
                        SettingsRow(host) {
                            Text("Allowed without encryption")
                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            Button {
                                HTTPSOnly.forget(host: host, profileID: profile.id)
                                reload()
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(PageHoverStyle()).foregroundStyle(.secondary)
                                .accessibilityLabel("Stop allowing \(host) without encryption")
                        }
                    }
                    SettingsRow("Site permissions", icon: "checkmark.shield.fill", tint: .green) {
                        Button("Reset Permissions…") {
                            if confirm("Forget camera, microphone, location, notification, pop-up, font, display, link, MIDI, serial port, HID, USB and Bluetooth device permissions for every site in this profile?",
                                       "Reset") {
                                SitePermissions.resetAll(profileID: profile.id)
                                DevicesHooks.forgetAll(profile.id)
                                SiteChanges.shared.bump()
                                reload()
                            }
                        }
                        .disabled(grants.isEmpty && deviceGrants.isEmpty)
                    }
                    SettingsRow("Website Boosts", icon: "paintbrush.fill", tint: .purple) {
                        Button("Reset Boosts…") {
                            if confirm("Reset every website Boost in this profile?", "Reset",
                                       "Fonts, colors, hidden elements, and custom code will be removed. Reload pages to remove script effects.") {
                                SiteBoosts.forget(profile: profile.id)
                                reload()
                            }
                        }
                        .disabled(!boosted)
                    }
                    SettingsRow("Certificates you trusted anyway", icon: "checkmark.seal.fill", tint: .red) {
                        Button("Forget Exceptions…") {
                            if confirm("Forget certificate exceptions for “\(profile.name)”?",
                                       "Forget",
                                       "Those sites will ask again the next time you visit them.") {
                                CertificateTrust.forget(profile: profile.id)
                                reload()
                            }
                        }
                        .disabled(!trustedAnyway)
                    }
                }
            }

            SettingsSection("Your Data") {
                SettingsCard(divided: false) {
                    VStack(spacing: 0) {
                        DataRow(icon: "externaldrive.fill", tint: .blue, title: "Website Data") {
                            managingData = profile
                        }
                        DataRow(icon: "trash.fill", tint: .red, title: "Clear Browsing Data") {
                            clearing = profile
                        }
                        DataRow(icon: "key.fill", tint: .green, title: "Passwords") {
                            selection.id = "passwords"
                        }
                    }
                    .padding(.vertical, Look.inset / 2)
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: profile.id) { reload() }
        .onReceive(SiteChanges.shared.$revision) { _ in reload() }
        // Site ▸ Block Ads in the menu bar flips the same per-profile switch behind this pane.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if SettingsWindow.holds(note.object as? NSWindow) { reload() }
        }
        // vane://settings/clearBrowserData and …/siteData arrive with their dialog asked for.
        .onReceive(selection.$privacyRequest) { request in
            guard let request else { return }
            switch request {
            case .clearData: clearing = profile
            case .websiteData: managingData = profile
            }
            DispatchQueue.main.async { selection.privacyRequest = nil }
        }
        .sheet(item: $clearing) { captured in
            ToolsHooks.clearDataSheet(captured.id, captured.name)
        }
        .sheet(item: $managingData) { captured in
            WebsiteDataSheet(profileID: captured.id, profileName: captured.name)
        }
    }

    private func reload() {
        blocking = Blocker.enabled(for: profile.id)
        grants = SitePermissions.all(profileID: profile.id)
        httpExceptions = HTTPSOnly.exceptions(profileID: profile.id)
        deviceGrants = DevicesHooks.listed(profile.id)
        boosted = !SiteBoosts.records(profile: profile.id).isEmpty
        trustedAnyway = CertificateTrust.remembersAny(profile: profile.id)
    }
}
