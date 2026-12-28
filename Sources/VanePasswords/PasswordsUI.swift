import AppKit
import Security
import SwiftUI
import Combine
import vane
import VaneSettingsKit

/// Settings ▸ Passwords: the saved logins, grouped by site, searchable, editable.
///
/// Arc leans on Chromium's own password page for this; Vane has no Chromium, so this is
/// that page. The store underneath is still the login keychain — Passwords.swift owns every
/// query — and Keychain Access opens exactly the same items. What this adds is the part
/// Keychain Access is bad at: finding a login by site, seeing which account is which, and
/// changing one without three sheets.
///
/// No password is read until something actually needs it: the list is names only, and a
/// reveal, a copy or an edit decrypts that one row behind the system's own authentication,
/// then forgets it again a minute later.
///
/// The pure parts (grouping, search, what a keystroke means, what VoiceOver is allowed to
/// hear) are static functions.
@MainActor struct PasswordsPane: View {
    var settingsProfileID: UUID? = nil
    @ObservedObject private var manager = ProfileManager.shared
    /// The whole list sits behind this when "Require Touch ID to view passwords" is on.
    @ObservedObject private var lock: PasswordPaneLock
    /// Deletes wait on an Undo toast before they reach the Keychain.
    @ObservedObject private var deletion: PasswordPendingDeletion
    @AppStorage(PasswordPaneLock.requiredKey, store: UserDefaults.vane) private var requiresUnlock = true
    /// Only observed, so a change in Privacy and Security redraws the locked control.
    @AppStorage(FolderUnlockMethod.key, store: UserDefaults.vane) private var unlockMethod = FolderUnlockMethod.touchID
    @State private var query = ""
    @State private var sort = PasswordSort.website
    /// The keychain is not a publisher, so the pane holds its own copy of the *names* and
    /// reloads after every write it makes.
    @StateObject private var metadata: Feel06PasswordMetadata
    /// What the list draws: everything but the logins waiting on (or finishing) a delete.
    private var logins: [Passwords.Login] {
        metadata.logins.filter { !deletion.hides($0, profileID: profileID) }
    }
    @State private var used: [String: Date] = [:]
    @State private var presentation = Feel06PasswordPresentation()
    @FocusState private var searchFocused: Bool

    /// Sites the user answered "Never for This Site" on. Listed so the answer can be taken
    /// back, which is otherwise a decision with no undo.
    @State private var never: [String] = []
    @State private var selected: String?
    @State private var selectedHost: String?
    @State private var draftSite = ""
    @State private var addProblem: String?
    @State private var showsAbout = false
    /// "Password copied" and the like, shown briefly in the pane's bottom pill.
    @State private var feedback: String?
    /// New on every message, so copying twice restarts the 2 s clock.
    @State private var feedbackID = UUID()
    /// A refused write must be visible, so a failed save never looks like success.
    @State private var problem: String?
    @State private var mutationInFlight = false
    @State private var mutationTask: Task<Void, Never>?
    /// Plaintext lives only while the manager is visible, including its add/edit drafts.
    @StateObject private var secrets: PasswordManagerSecrets
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    /// The parameters after the profile are fixture seams: a stubbed lock and delete, a
    /// names-only fetch that never touches the Keychain, and a site already open.
    init(settingsProfileID: UUID? = nil, lock: PasswordPaneLock? = nil,
         deletion: PasswordPendingDeletion? = nil, fetch: Feel06PasswordMetadata.Fetch? = nil,
         secrets: PasswordManagerSecrets? = nil, openHost: String? = nil) {
        self.settingsProfileID = settingsProfileID
        _lock = ObservedObject(wrappedValue: lock ?? .shared)
        _deletion = ObservedObject(wrappedValue: deletion ?? .shared)
        _metadata = StateObject(wrappedValue: fetch.map { Feel06PasswordMetadata(fetch: $0) } ?? Feel06PasswordMetadata())
        _secrets = StateObject(wrappedValue: secrets ?? PasswordManagerSecrets())
        _selected = State(initialValue: openHost)
        _selectedHost = State(initialValue: openHost)
    }

    /// And how long a copied one stays on the clipboard.
    static let copyFor: Duration = .seconds(60)

    private var profileID: UUID {
        manager.profiles.first { $0.id == settingsProfileID }?.id ?? manager.active.id
    }
    // `requiresUnlock` is only observed: the setting's real value also needs the keychain marker.
    private var unlocked: Bool { _ = requiresUnlock; return !PasswordPaneLock.required || lock.unlockedProfile == profileID }
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private var groups: [(host: String, logins: [Passwords.Login])] {
        presentation.groups(logins, query: query, sort: sort, used: used)
    }
    private var neverShown: [String] { PasswordsPane.matching(never, query: query) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var resultCount: Int { groups.reduce(0) { $0 + $1.logins.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 2) {
            Feel06ActivityLine(busy: unlocked && metadata.busy, text: "Loading passwords…")
            if !unlocked {
                lockedView
            } else if let host = selectedHost {
                Button { navigate(to: nil) } label: {
                    Label("All passwords", systemImage: "chevron.left")
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                HStack {
                    site(host, count: logins.filter { $0.host == host }.count)
                    Spacer(minLength: 0)
                    Button { beginAdding(host: host) } label: {
                        Label("Add login", systemImage: "plus")
                    }
                }
                ScrollView {
                    LazyVStack(spacing: Look.inset * 2) {
                        ForEach(logins.filter { $0.host == host }) { login in detail(login) }
                    }
                }
            } else {
                // One scroll view for the whole page: the controls scroll with the list.
                PasswordManagerList(groups: groups, selected: $selected, profileID: profileID,
                                    open: { navigate(to: $0) }) { controls } footer: { listFooter }
            }
            if unlocked, let problem = problem ?? deletion.failure ?? metadata.error {
                Text(problem).font(Look.text).foregroundStyle(Look.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    // A list that did not load; `fail` and the deletion say theirs themselves.
                    .onAppear { if self.problem == nil, deletion.failure == nil { axAnnounce(problem) } }
                Button("Refresh passwords") { deletion.failure = nil; reload() }
            }
        }
        .padding(.top, Look.inset * 2)
        .overlay(alignment: .bottom) {
            if unlocked, let pending = deletion.pending, pending.profileID == profileID {
                PasswordUndoToast(text: Self.deletedText(pending.login), hold: { deletion.hold($0) }) {
                    deletion.undo()
                    axAnnounce("Restored the saved login for \(pending.login.host).")
                }
                .id(pending.id)
                .padding(.bottom, Look.inset)
                .transition(reduced ? .identity : .move(edge: .bottom).combined(with: .opacity))
            } else if unlocked, let feedback {
                PasswordUndoToast(text: feedback)
                    .id(feedback)
                    .padding(.bottom, Look.inset)
                    .transition(reduced ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduced ? nil : Look.feedback, value: feedback)
        .task(id: feedbackID) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { feedback = nil }
        }
        .sheet(isPresented: $secrets.adding, onDismiss: { forgetSecrets() }) { addSheet }
        .onAppear {
            reload(); secrets.watchSettingsClose()
            lock.watchSettings(); deletion.watchSettingsClose()
            // Another pane instance may have unlocked a different profile.
            if let open = lock.unlockedProfile, open != profileID { lock.lock() }
            lock.rearm()
        }
        .onDisappear {
            deletion.commit(); secrets.stopWatching(); metadata.stopWatching()
            lock.cancel(); lock.rearm()
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsWindow.presentationRequest)) { note in
            // Retained hosting views also skip onAppear when reopening. Only an
            // explicit presentation of this pane should restart its metadata read.
            guard note.object as? String == "passwords" else { return }
            reload()
            lock.rearm(); lock.beginAutomaticUnlock(profileID)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            // Shown while Vane was in the background: start once Settings comes forward.
            let window = note.object as? NSWindow
            if SettingsWindow.holds(window) || VanePages.showsPasswords(in: window) {
                lock.beginAutomaticUnlock(profileID)
            }
        }
        .onChange(of: logins) {
            // Reloads finish asynchronously; reconcile the detail destination only
            // once the refreshed metadata arrives, including the last-login deletion.
            if let selectedHost, !logins.contains(where: { $0.host == selectedHost }) {
                // Not into search: after deleting a site's last login, ⌘Z must reach the undo toast.
                navigate(to: nil, focusSearch: false)
            }
            if let selected, !logins.contains(where: { $0.id == selected || $0.host == selected }) { self.selected = nil }
        }
        .onChange(of: metadata.fetchedAt) {
            if let fetched = metadata.fetchedAt { deletion.prune(metadata.logins, profileID: profileID, fetchedAt: fetched) }
        }
        // An import, iCloud or another window: reads only, so a message on screen stays.
        .onReceive(Self.secretsChanged) { _ in metadata.load(profileID: profileID) }
        .onChange(of: deletion.gone) { old, new in if new.count > old.count { reload() } }
        .onChange(of: lock.unlockedProfile) { if !unlocked { deletion.commit(); forgetSecrets() } }
        .onChange(of: selectedHost) { forgetSecrets(); problem = nil; feedback = nil }
        .onChange(of: profileID) {
            lock.lock(); deletion.commit()
            selectedHost = nil; secrets.adding = false; forgetSecrets(); reload()
        }
        .onChange(of: query) { selected = nil }
        .onChange(of: sort) { used = Passwords.lastUsed(profileID: profileID) }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.vane)) { _ in
            let latest = Passwords.lastUsed(profileID: profileID)
            if latest != used { used = latest }
        }
        .animation(reduced ? nil : Look.quick, value: selectedHost)
        .animation(reduced ? nil : Look.quick, value: sort)
        .animation(reduced ? nil : Look.quick, value: unlocked)
        .animation(reduced ? nil : Look.quick, value: deletion.pending?.id)
    }

    private var lockedView: some View {
        VStack(spacing: Look.inset * 1.5) {
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .light)).foregroundStyle(Look.inkSecondary)
                .accessibilityHidden(true)
            Text("Passwords are locked").font(Look.heading).foregroundStyle(Look.inkPrimary)
            quiet("Unlock with Touch ID or your Mac login password to see saved passwords.")
            // Like a locked folder: the Touch ID control itself, already listening.
            // Tapping it retries after a cancel or failure.
            let inline = lock.usesInline
            InlineUnlockButton(
                context: lock.inlineContext, inline: inline, authenticating: lock.authenticating,
                title: lock.authenticating ? (lock.usingPassword ? "Unlocking…" : "Touch the Touch ID sensor")
                    : (inline ? "Unlock with Touch ID" : "Unlock passwords…"),
                attached: { lock.beginAutomaticUnlock(profileID) }
            ) { lock.unlock(profileID) }
                .keyboardShortcut(.defaultAction)
                .padding(.top, Look.inset * 0.5)
            if inline {
                Button("Use Password…") { lock.unlock(profileID, password: true) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Look.inkSecondary)
                    .help("Opens macOS authentication, where you can use your Mac login password.")
                    .disabled(lock.authenticating && lock.usingPassword)
            }
            if let problem = lock.problem {
                Text(problem).font(Look.caption).foregroundStyle(Look.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.vertical, 56)
    }

    private var header: some View {
        HStack(spacing: Look.inset) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Password Manager").font(Look.heading)
                    Button { showsAbout.toggle() } label: {
                        Image(systemName: "info.circle").frame(width: 20, height: 20).contentShape(.rect)
                    }
                    .buttonStyle(.plain).foregroundStyle(Look.inkSecondary)
                    .help("About password sync and passkeys")
                    .accessibilityLabel("About password sync and passkeys")
                    .popover(isPresented: $showsAbout, arrowEdge: .bottom) { about }
                }
                Text(summary).font(Look.caption).foregroundStyle(Look.inkSecondary)
            }
            Spacer()
            Button { beginAdding() } label: { Label("Add password", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
            Menu {
                Button("Import passwords…") {
                    // A delete still on its toast must not race the imported items.
                    deletion.commit()
                    ImportHooks.choosePasswords(profileID)
                }
            } label: { Image(systemName: "ellipsis").frame(height: 16) }
                .menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden).fixedSize()
                .help("More password actions").accessibilityLabel("More password actions")
        }
    }

    /// An import posts once for each login, off the main thread. Held, not made in `body`,
    /// or a redraw would drop the wait.
    private static let secretsChanged = NotificationCenter.default.publisher(for: .vaneSecretsChanged)
        .debounce(for: .milliseconds(300), scheduler: RunLoop.main)

    private var summary: String {
        searching
            ? "\(resultCount) matching \(resultCount == 1 ? "password" : "passwords")"
            : "\(logins.count) \(logins.count == 1 ? "password" : "passwords") · \(groups.count) \(groups.count == 1 ? "site" : "sites") in this Mac’s Keychain"
    }

    /// Apple's managed browser grant; WebKit only offers passkeys when the signature has it.
    private static let passkeysSigned = SecTaskCreateFromSelf(nil).flatMap {
        SecTaskCopyValueForEntitlement($0, "com.apple.developer.web-browser.public-key-credential" as CFString, nil)
    } as? Bool == true

    private var about: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            Text("Optional password sync is managed in Settings → iCloud. Local saved logins remain available when sync is off.")
            Text(Self.passkeysSigned
                 ? "Passkeys use macOS’s passkey sheet, with Touch ID and Apple Passwords or another passkey app you’ve turned on."
                 : "This build isn’t signed for passkeys, so websites can’t use them here.")
        }
        .font(Look.caption).foregroundStyle(Look.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Look.cardInset).frame(width: 280)
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(Look.text).foregroundStyle(Look.inkSecondary)
            .padding(.horizontal, Look.cardInset)
    }

    private var search: some View {
        SettingsSearchField("Search passwords by site or username", text: $query,
                            label: "Search saved logins", focus: $searchFocused)
    }

    @ViewBuilder private var controls: some View {
        header
        SettingsCard {
            PasswordSavingPreference(profileID: profileID)
            VStack(alignment: .leading, spacing: Look.captionGap) {
                SettingsRow("Require Touch ID to view passwords") {
                    Toggle("Require Touch ID to view passwords", isOn: Binding(
                        get: { _ = requiresUnlock; return PasswordPaneLock.required },
                        set: { on in
                            // Already looking at the list: turning the lock on must
                            // not snap it shut on the person who just turned it on.
                            if on { lock.keepOpen(profileID) }
                            SecurityOptOut.set(PasswordPaneLock.requiredKey, required: on)
                        })).labelsHidden()
                }
                Footnote("Applies to every profile.")
            }
        }
        HStack(spacing: Look.inset) {
            search
            Picker("Sort passwords", selection: $sort) {
                Text("Website").tag(PasswordSort.website)
                Text("Username").tag(PasswordSort.username)
                Text("Recently used").tag(PasswordSort.recent)
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
            .help("Sort passwords")
        }
    }

    @ViewBuilder private var listFooter: some View {
        if metadata.busy && logins.isEmpty {
            // This pane is also the hosting view's intrinsic content. An
            // unbounded Spacer during loading can grow the retained window.
            Color.clear.frame(height: 160).accessibilityHidden(true)
        } else if groups.isEmpty && neverShown.isEmpty {
            VStack(spacing: Look.inset) {
                Image(systemName: searching ? "magnifyingglass" : "key.fill")
                    .font(.system(size: 28)).foregroundStyle(Look.inkSecondary).accessibilityHidden(true)
                Text(searching ? "No passwords found" : "Your passwords in one place")
                    .font(Look.heading)
                quiet(searching ? "Try another website or username."
                      : "Save a password when you sign in, add one here, or import from another browser.")
                if searching { Button("Clear search") { query = "" } }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.vertical, 28)
        } else if !neverShown.isEmpty {
            neverCard
        }
    }

    /// Arc keeps its "Never Saved" list under the passwords themselves, as the answer to
    /// "why is this site not offering". One row per site, and one button to change the mind.
    private var neverCard: some View {
        SettingsSection("Never Saved") {
            SettingsCard {
                ForEach(neverShown, id: \.self) { host in
                    SettingsRow(host) {
                        Button {
                            Passwords.allowSaving(host: host, profileID: profileID)
                            reload()
                        } label: { Text("Allow saving") }
                            .buttonStyle(.plain).foregroundStyle(Look.inkSecondary)
                            .accessibilityLabel("Offer to save passwords for \(host) again")
                    }
                }
                Footnote("Vane does not offer to save a password on these sites. Remove one "
                         + "and it will ask again the next time you sign in there.")
            }
        }
    }

    private func site(_ host: String, count: Int) -> some View {
        HStack(spacing: Look.inset) {
            PasswordSiteIcon(host: host, profileID: profileID)
            Text(host).font(Look.heading).foregroundStyle(Look.inkPrimary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Look.inset)
            if count > 1 {
                Text("\(count) logins").font(Look.caption).foregroundStyle(Look.inkQuiet)
            }
        }
        .padding(.horizontal, Look.cardInset)
        .frame(minHeight: Look.settingsRow)
        .accessibilityElement(children: .combine)
    }

    /// Label-left rows, the way macOS Passwords lays out an account.
    private func detail(_ login: Passwords.Login) -> some View {
        let isEditing = secrets.editing == login.id
        let shown = secrets.revealed[login.id]
        return SettingsCard {
            SettingsRow("Website") {
                if isEditing {
                    TextField("Website", text: $draftSite).textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 320).accessibilityLabel("Website")
                } else {
                    value(login.origin.url.absoluteString)
                }
            }
            SettingsRow("Username") {
                if isEditing {
                    TextField("Username", text: $secrets.draftAccount).textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 320).accessibilityLabel("Username")
                } else {
                    value(login.account.isEmpty ? "No username" : login.account)
                    glyph("doc.on.doc", "Copy username") { copy(login.account, secret: false) }
                        .disabled(login.account.isEmpty)
                }
            }
            SettingsRow("Password") {
                if isEditing {
                    PasswordDraftField(text: $secrets.draftPassword, labeled: false)
                        .frame(maxWidth: 320).id(login.id)
                } else {
                    PasswordValue(value: shown)
                    PasswordEyeButton(revealed: shown != nil) { toggleReveal(login) }
                    glyph("doc.on.doc", "Copy password") { copyPassword(login) }
                }
            }
            if metadata.logins.filter({ $0.host == login.host && $0.account == login.account }).count > 1 {
                Footnote("This username is saved for multiple website origins. Check the website and port above.")
            }
            HStack(spacing: Look.inset * 1.5) {
                if isEditing {
                    Spacer()
                    Button("Cancel") { cancelEditing() }.keyboardShortcut(.cancelAction)
                    Button("Save") { commit(login) }.keyboardShortcut(.defaultAction)
                        .disabled(secrets.draftPassword.isEmpty)
                } else {
                    Button("Edit…") { startEditing(login) }
                    Spacer()
                    Button(role: .destructive) { remove(login) } label: {
                        Text("Delete").foregroundStyle(.red)
                    }
                }
            }
            .padding(.horizontal, Look.cardInset).padding(.vertical, Look.inset + 2)
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).font(Look.text).foregroundStyle(Look.inkSecondary)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
    }

    private var addSheet: some View {
        PasswordAddForm(site: $draftSite, account: $secrets.draftAccount,
                        password: $secrets.draftPassword, problem: addProblem,
                        cancel: { secrets.adding = false; forgetSecrets() },
                        save: { addPassword() })
    }

    private func beginAdding(host: String = "") {
        forgetSecrets()
        // A delete still on its toast would otherwise race the new item into the Keychain.
        deletion.commit()
        draftSite = host; secrets.draftAccount = ""; addProblem = nil
        secrets.adding = true
    }

    private func addPassword() {
        guard let origin = Self.siteOrigin(draftSite), !secrets.draftPassword.isEmpty else { return }
        let host = origin.host
        let account = secrets.draftAccount
        guard !logins.contains(where: { $0.origin == origin && $0.account == account }) else {
            addProblem = "This login already exists. Open it and choose Edit to change it."
            axAnnounce(addProblem ?? "")
            return
        }
        guard !mutationInFlight, let operation = Passwords.beginUIOperation() else { return }
        let password = secrets.draftPassword, scope = profileID, context = secrets.secretContext
        mutationInFlight = true
        mutationTask = Task {
            defer { mutationInFlight = false; operation.finish() }
            do { try await Passwords.addAsync(origin: origin, account: account, password: password, profileID: scope) }
            catch {
                guard profileID == scope, secrets.secretContext == context else { return }
                addProblem = error.localizedDescription
                axAnnounce(addProblem ?? "")
                return
            }
            guard profileID == scope, secrets.secretContext == context else { return }
            Passwords.allowSaving(host: host, profileID: scope)
            secrets.adding = false; forgetSecrets(); reload()
            navigate(to: host)
            axAnnounce("Password saved.")
        }
    }

    private func glyph(_ symbol: String, _ label: String,
                       _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.plain).foregroundStyle(Look.inkSecondary)
            .accessibilityLabel(label).help(label)
            .frame(minWidth: 28, minHeight: 28)
    }

    // MARK: Actions

    private func reload() {
        problem = nil
        metadata.load(profileID: profileID)
        used = Passwords.lastUsed(profileID: profileID)
        never = Passwords.neverSaved(profileID: profileID)
    }

    private func navigate(to host: String?, focusSearch: Bool = true) {
        forgetSecrets()
        selected = host
        selectedHost = host
        if host == nil && focusSearch { searchFocused = true }
    }

    private func say(_ text: String) { feedback = text; feedbackID = UUID(); axAnnounce(text) }

    private func fail(_ why: String) { problem = why; axAnnounce(why) }

    private func forgetSecrets() { mutationTask?.cancel(); secrets.forget() }

    /// Hiding needs no permission; showing does — and what comes back is held for a minute
    /// and then dropped, whether or not anybody is still looking at this window.
    private func toggleReveal(_ login: Passwords.Login) {
        if secrets.revealed.removeValue(forKey: login.id) != nil {
            secrets.forgetting.removeValue(forKey: login.id)?.cancel()
            return
        }
        let scope = profileID, context = secrets.secretContext
        Passwords.authenticate("show the password for \(login.host)") { ok in
            guard profileID == scope, secrets.secretContext == context else { return }
            guard ok else { fail("Authentication was not completed. Try again and use your Mac login password if Touch ID is unavailable."); return }
            guard let plain = readPassword(login, profileID: scope) else { return }
            secrets.revealed[login.id] = plain
            axAnnounce("Password for \(login.host) shown.")
            secrets.forgetting.removeValue(forKey: login.id)?.cancel()
            secrets.forgetting[login.id] = Task {
                try? await Task.sleep(for: PasswordValue.revealFor)
                guard !Task.isCancelled else { return }
                secrets.revealed[login.id] = nil
                secrets.forgetting[login.id] = nil
            }
        }
    }

    private func copy(_ text: String, secret: Bool) {
        guard !text.isEmpty else { return }
        say(secret ? "Password copied" : "Username copied")
        let board = NSPasteboard.general
        guard secret else {
            board.clearContents()
            board.setString(text, forType: .string)
            return
        }
        let stamp = PasswordClipboard.write(text, to: board)
        Task {
            try? await Task.sleep(for: PasswordsPane.copyFor)
            guard !Task.isCancelled else { return }
            PasswordClipboard.clearIfUnchanged(.general, changeCount: stamp)
        }
    }

    /// Copying a password is the same door as revealing one, so it asks the same way.
    private func copyPassword(_ login: Passwords.Login) {
        if let shown = secrets.revealed[login.id] {
            copy(shown, secret: true)
            return
        }
        let scope = profileID, context = secrets.secretContext
        Passwords.authenticate("copy the password for \(login.host)") { ok in
            guard profileID == scope, secrets.secretContext == context else { return }
            guard ok else { fail("Authentication was not completed. Try again and use your Mac login password if Touch ID is unavailable."); return }
            guard let plain = readPassword(login, profileID: scope) else { return }
            copy(plain, secret: true)
        }
    }

    /// Editing puts the password into a field the user can read, so it is the same door as
    /// revealing one and asks the same way.
    private func startEditing(_ login: Passwords.Login) {
        forgetSecrets()
        problem = nil; feedback = nil
        let scope = profileID, context = secrets.secretContext
        Passwords.authenticate("edit the saved login for \(login.host)") { ok in
            guard profileID == scope, secrets.secretContext == context else { return }
            guard ok else { fail("Authentication was not completed. Try again and use your Mac login password if Touch ID is unavailable."); return }
            guard let plain = readPassword(login, profileID: scope) else { return }
            selected = login.id
            draftSite = login.origin.url.absoluteString
            secrets.beginEditing(login.id, account: login.account, password: plain)
        }
    }

    private func readPassword(_ login: Passwords.Login, profileID: UUID) -> String? {
        do {
            guard let password = try Passwords.passwordChecked(origin: login.origin, account: login.account, profileID: profileID)
            else { fail("This login is no longer in Keychain. Refresh passwords to update the list."); return nil }
            return password
        } catch { fail(error.localizedDescription); return nil }
    }

    private func cancelEditing() {
        secrets.forget()
    }

    /// A changed username is a different keychain item, so the old one goes — but only after
    /// the new one is safely stored, and only after its last-used stamp has moved across.
    private func commit(_ login: Passwords.Login) {
        guard secrets.authorizesEdit(login.id) else {
            fail("Password editing expired. Choose Edit and authenticate again.")
            return
        }
        let account = secrets.draftAccount
        // Checked before anything is closed or written. An empty password is not a password,
        // and quietly keeping the old one while the field says otherwise is worse than
        // refusing.
        guard !secrets.draftPassword.isEmpty else { return }
        let unchangedLegacy = URL(string: draftSite).flatMap(PasswordOrigin.init(url:)) == login.origin ? login.origin : nil
        guard let origin = Self.siteOrigin(draftSite) ?? unchangedLegacy else {
            fail("Enter a valid HTTPS website without a username or password in its URL.")
            return
        }
        guard !mutationInFlight, let operation = Passwords.beginUIOperation() else { return }
        let password = secrets.draftPassword, scope = profileID, context = secrets.secretContext
        mutationInFlight = true
        mutationTask = Task {
            defer { mutationInFlight = false; operation.finish() }
            do { try await Passwords.editAsync(login, origin: origin, account: account, password: password, profileID: scope) }
            catch {
                guard profileID == scope, secrets.secretContext == context else { return }
                fail(error.localizedDescription)
                return
            }
            guard profileID == scope, secrets.secretContext == context else { return }
            selectedHost = origin.host
            forgetSecrets()
            say("Password updated")
            selected = origin.key(account: account)
            reload()
        }
    }

    /// No confirmation dialog: the row goes at once and the toast offers Undo. The
    /// Keychain is only written when the toast expires (see `PasswordPendingDeletion`).
    private func remove(_ login: Passwords.Login) {
        guard !mutationInFlight else { return }
        secrets.forgetting.removeValue(forKey: login.id)?.cancel()
        secrets.revealed[login.id] = nil
        if secrets.editing == login.id { cancelEditing() }
        problem = nil; feedback = nil
        guard deletion.schedule(login, profileID: profileID) else { return }
        axAnnounce(Self.deletedText(login) + ". Press Command-Z to undo.")
    }

    // MARK: Keyboard

}

/// Settings has no toast host of its own, so the Undo pill is drawn in the pane with the
/// same surface as Vane's sidebar toasts.
struct PasswordUndoToast: View {
    private enum Part: Hashable { case text, button }
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let text: String
    /// True while the toast has VoiceOver or keyboard focus, so it does not expire under them.
    var hold: (Bool) -> Void = { _ in }
    /// Nil for a plain notice such as "Password copied": no button, no ⌘Z.
    var undo: (() -> Void)? = nil
    @FocusState private var keyFocused: Bool
    @AccessibilityFocusState private var spoken: Part?
    @State private var monitor: Any?

    /// ⌘Z is the toast's only while no text field is being edited: there it is text undo.
    static func takesUndo(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.chordCharacters?.lowercased() == "z"
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            && (SettingsWindow.holds(event.window) || VanePages.showsPasswords(in: event.window))
            && !(event.window?.firstResponder is NSText)
    }

    var body: some View {
        HStack(spacing: Look.inset) {
            Text(text).font(Look.Typography.secondary.font)
                .foregroundStyle(Look.barSelectedText)
                .lineLimit(1).truncationMode(.middle)
                .accessibilityFocused($spoken, equals: .text)
            if let undo {
                Button("Undo", action: undo)
                    .buttonStyle(TactileButtonStyle(scales: false))
                    .font(Look.Typography.shortcut.font)
                    .foregroundStyle(Look.barText)
                    .padding(.horizontal, Look.inset)
                    .frame(minHeight: Look.control)
                    .background(chromeTheme.barSelected, in: .capsule)
                    .focused($keyFocused)
                    .accessibilityFocused($spoken, equals: .button)
                    .accessibilityHint("Or press Command-Z.")
            }
        }
        .padding(.leading, Look.pillInset)
        .padding(.trailing, undo == nil ? Look.pillInset : Look.inset / 2)
        .padding(.vertical, Look.inset / 2)
        .frame(minHeight: Look.toastHeight)
        // ponytail: .circular — the default continuous capsule draws edge ticks in offscreen snapshots.
        .background(chromeTheme.barFill, in: Capsule(style: .circular))
        .background(Look.barMaterial, in: Capsule(style: .circular))
        .overlay { Capsule(style: .circular).strokeBorder(Look.barStroke, lineWidth: 1).allowsHitTesting(false) }
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text)
        .onChange(of: keyFocused || spoken != nil) { _, held in hold(held) }
        .onAppear {
            guard let undo else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard Self.takesUndo(event) else { return event }
                undo()
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            hold(false)
        }
    }
}

/// The add sheet, built from the same card and rows as the rest of Settings.
struct PasswordAddForm: View {
    @Binding var site: String
    @Binding var account: String
    @Binding var password: String
    let problem: String?
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 2) {
            HStack(spacing: Look.inset * 1.5) {
                SettingsIcon(symbol: "key.fill", tint: .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add password").font(Look.heading).foregroundStyle(Look.inkPrimary)
                    Text("Saved in this Mac’s Keychain for this profile.")
                        .font(Look.caption).foregroundStyle(Look.inkSecondary)
                }
            }
            SettingsCard {
                SettingsRow("Website") {
                    TextField("example.com", text: $site).textFieldStyle(.roundedBorder)
                        .frame(width: 260).accessibilityLabel("Website")
                }
                SettingsRow("Username") {
                    TextField("Optional", text: $account).textFieldStyle(.roundedBorder)
                        .frame(width: 260).accessibilityLabel("Username")
                }
                SettingsRow("Password") {
                    PasswordDraftField(text: $password, labeled: false).frame(width: 260)
                }
            }
            if let problem {
                Text(problem).font(Look.caption).foregroundStyle(Look.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(PasswordsPane.siteOrigin(site) == nil || password.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 440, idealWidth: 460, maxWidth: 560)
    }
}

/// The manager's one scroll view: the controls above, the sites, then the footer. Keyboard
/// selection scrolls its row into view.
@MainActor struct PasswordManagerList<Header: View, Footer: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let groups: [(host: String, logins: [Passwords.Login])]
    @Binding var selected: String?
    let profileID: UUID
    let open: (String) -> Void
    @ViewBuilder var header: Header
    @ViewBuilder var footer: Footer
    @FocusState private var listFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Look.inset * 2) {
                    header
                    if !groups.isEmpty { SettingsCard(divided: false) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(groups, id: \.host) { group in
                                Button { open(group.host) } label: {
                                    HStack(spacing: Look.inset * 1.5) {
                                        PasswordSiteIcon(host: group.host, profileID: profileID)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(group.host).font(Look.text.weight(.medium)).foregroundStyle(Look.inkPrimary)
                                                .lineLimit(1).truncationMode(.middle)
                                            Text(group.logins.count == 1
                                                 ? (group.logins[0].account.isEmpty ? "No username" : group.logins[0].account)
                                                 : "\(group.logins.count) accounts")
                                                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(Look.inkTertiary).accessibilityHidden(true)
                                    }
                                    .padding(Look.cardInset).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(selected == group.host ? chromeTheme.accentSelected : .clear)
                                    .contentShape(.rect)
                                }.buttonStyle(.plain).id(group.host)
                                if group.host != groups.last?.host {
                                    Hairline().padding(.horizontal, Look.cardInset)
                                }
                            }
                        }
                        .clipShape(.rect(cornerRadius: Look.cardRadius))
                    }
                    .focusable().focused($listFocused)
                    .overlay { RoundedRectangle(cornerRadius: Look.cardRadius).strokeBorder(listFocused ? Color.accentColor : .clear, lineWidth: 2).allowsHitTesting(false) }
                    .onKeyPress(.upArrow) { moveSite(-1) }
                    .onKeyPress(.downArrow) { moveSite(1) }
                    .onKeyPress(.return) {
                        guard let selected, groups.contains(where: { $0.host == selected }) else { return .ignored }
                        open(selected)
                        return .handled
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Saved passwords") }
                    footer
                }
            }
            .onChange(of: selected) {
                guard let selected, groups.contains(where: { $0.host == selected }) else { return }
                withAnimation(reduceMotion || batterySaver.isActive ? nil : Look.quick) {
                    proxy.scrollTo(selected, anchor: .center)
                }
            }
        }
    }

    private func moveSite(_ delta: Int) -> KeyPress.Result {
        let hosts = groups.map(\.host)
        guard !hosts.isEmpty else { return .ignored }
        let next = PasswordsPane.move(selected, in: hosts, by: delta)
        selected = next
        if let next { axAnnounce(next) }
        return .handled
    }
}

// MARK: - Pure

/// What a keystroke on the list means. An enum rather than four branches inside the view so
/// the mapping can be asserted without a window server.
enum RowCommand: Equatable { case up, down, delete, copy }
enum PasswordSort: Hashable { case website, username, recent }

extension PasswordsPane {
    static func siteOrigin(_ raw: String) -> PasswordOrigin? {
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard siteHost(raw) != nil,
              let url = URL(string: raw.contains("://") ? raw : "https://" + raw) else { return nil }
        return PasswordOrigin(url: url)
    }

    static func siteHost(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace),
              let url = URLComponents(string: text.contains("://") ? text : "https://" + text),
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty, host.contains("."),
              !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else { return nil }
        return host.lowercased()
    }

    static func command(for key: KeyEquivalent, _ modifiers: EventModifiers) -> RowCommand? {
        switch key {
        case .upArrow where modifiers.isEmpty: .up
        case .downArrow where modifiers.isEmpty: .down
        // Backspace and Delete both, and ⌘⌫ too: every Mac list deletes on all three.
        case .delete, .deleteForward: modifiers.subtracting(.command).isEmpty ? .delete : nil
        case "c": modifiers.contains(.command) ? .copy : nil
        default: nil
        }
    }

    /// ↑↓ clamp at the ends rather than wrapping — a list you can fall off the bottom of and
    /// reappear at the top of is a list you lose your place in.
    static func move(_ current: String?, in ids: [String], by delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let i = ids.firstIndex(of: current) else {
            return delta < 0 ? ids.last : ids.first
        }
        return ids[min(max(i + delta, 0), ids.count - 1)]
    }

    /// Sites a–z, each with its logins, filtered by the search field. A query matches a host
    /// or a username; there is nothing else to match, because the list never holds a
    /// password in the first place.
    static func groups(_ logins: [Passwords.Login],
                       query: String, sort: PasswordSort = .website,
                       used: [String: Date] = [:]) -> [(host: String, logins: [Passwords.Login])] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        let hits = terms.isEmpty ? logins : logins.filter { login in
            terms.allSatisfy { login.host.lowercased().contains($0) || login.account.lowercased().contains($0) }
        }
        return Dictionary(grouping: hits, by: \.host)
            .map { (host: $0.key, logins: $0.value.sorted { a, b in
                if sort == .recent, used[a.id] != used[b.id] { return (used[a.id] ?? .distantPast) > (used[b.id] ?? .distantPast) }
                return (a.account, a.origin.url.absoluteString) < (b.account, b.origin.url.absoluteString)
            }) }
            .sorted { a, b in
                if sort == .recent {
                    let first = a.logins.compactMap { used[$0.id] }.max() ?? .distantPast
                    let second = b.logins.compactMap { used[$0.id] }.max() ?? .distantPast
                    if first != second { return first > second }
                }
                if sort == .username, a.logins.first?.account != b.logins.first?.account {
                    return (a.logins.first?.account ?? "") < (b.logins.first?.account ?? "")
                }
                return a.host < b.host
            }
    }

    /// Why a rename is refused, or nil when it is fine. Named so the wording can be
    /// asserted, and pure so the rule is not buried in a view.
    static func renameClash(_ logins: [Passwords.Login], host: String,
                           from: String, to: String, origin: PasswordOrigin? = nil) -> String? {
        let origin = origin ?? PasswordOrigin(host: host)
        guard from != to,
              logins.contains(where: { $0.origin == origin && $0.account == to })
        else { return nil }
        return "\(host) already has a login for \u{201C}\(to)\u{201D}. "
            + "Delete that one first, or pick another username."
    }

    /// Why a save is refused. The keychain's primary key ignores the creator code, so
    /// another app's item for the same site and account is in the way and there is nothing
    /// of Vane's to replace.
    static func saveFailed(host: String) -> String {
        "Vane could not save that password. Another app may already have a login for "
            + "\(host) in your keychain."
    }

    /// The same needle against a bare list of hosts, for the Never Saved card.
    static func matching(_ hosts: [String], query: String) -> [String] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        return terms.isEmpty ? hosts : hosts.filter { host in
            terms.allSatisfy { host.lowercased().contains($0) }
        }
    }

    /// The Undo toast's words. Named so it can be asserted: a dangling account name is
    /// exactly the wording bug a delete notice must not have.
    static func deletedText(_ login: Passwords.Login) -> String {
        "Deleted \(login.account.isEmpty ? "login" : login.account) · \(login.host)"
    }

    static func check() -> [(String, Bool)] {
        let all = [Passwords.Login(host: "bank.example", account: "ada"),
                   Passwords.Login(host: "mail.example", account: "ada@example.com"),
                   Passwords.Login(host: "mail.example", account: "bob@example.com")]
        let ids = all.map(\.id)
        let every = groups(all, query: "")
        return [
            ("manual add normalizes a website to its host", siteHost(" https://EXAMPLE.com/login ") == "example.com"),
            ("manual add accepts a bare website", siteHost("accounts.example.com") == "accounts.example.com"),
            ("manual add refuses insecure or non-web schemes",
             siteHost("http://example.com") == nil && siteHost("javascript:alert(1)") == nil),
            ("manual add refuses URL credentials and malformed hosts",
             siteHost("https://user:secret@example.com") == nil && siteHost("not a site") == nil
             && siteHost("example..com") == nil),
            ("an empty query lists every site",
             every.map(\.host) == ["bank.example", "mail.example"]),
            ("…and every login under it", every.flatMap(\.logins).count == 3),
            ("two accounts on one host are one group", every[1].logins.count == 2),
            ("a query matches a host", groups(all, query: "bank").flatMap(\.logins).count == 1),
            ("a query matches a username",
             groups(all, query: "bob").flatMap(\.logins).map(\.account) == ["bob@example.com"]),
            ("search is case-insensitive", groups(all, query: "BOB").count == 1),
            ("whitespace still means everything", groups(all, query: "  ").count == 2),
            ("a query matching nothing draws nothing", groups(all, query: "zzz").isEmpty),

            ("never-saved sites list whole with no query",
             matching(["a.example", "b.example"], query: "") == ["a.example", "b.example"]),
            ("…and narrow to the query", matching(["a.example", "b.example"], query: "b")
                == ["b.example"]),
            ("…case-insensitively", matching(["A.example"], query: "a.ex") == ["A.example"]),

            ("renaming to a free username is fine",
             renameClash(all, host: "mail.example", from: "ada@example.com", to: "cam") == nil),
            ("…renaming onto an existing one is refused",
             renameClash(all, host: "mail.example", from: "ada@example.com",
                         to: "bob@example.com")?.contains("bob@example.com") == true),
            ("…and the same site on another host is not a clash",
             renameClash(all, host: "bank.example", from: "ada", to: "bob@example.com") == nil),
            ("…leaving a username alone is never a clash",
             renameClash(all, host: "mail.example", from: "ada@example.com",
                         to: "ada@example.com") == nil),
            ("a refused save names the site", saveFailed(host: "x.example").contains("x.example")),

            ("↑ with no selection lands on the last row", move(nil, in: ids, by: -1) == ids.last),
            ("↓ with no selection lands on the first", move(nil, in: ids, by: 1) == ids.first),
            ("↓ steps down one", move(ids[0], in: ids, by: 1) == ids[1]),
            ("↑ steps up one", move(ids[1], in: ids, by: -1) == ids[0]),
            ("↑ clamps at the top, it does not wrap", move(ids[0], in: ids, by: -1) == ids[0]),
            ("↓ clamps at the bottom", move(ids[2], in: ids, by: 1) == ids[2]),
            ("an empty list has nothing to select", move(nil, in: [], by: 1) == nil),

            ("↑ moves", command(for: .upArrow, []) == .up),
            ("↓ moves", command(for: .downArrow, []) == .down),
            ("⌫ deletes", command(for: .delete, []) == .delete),
            ("⌘⌫ deletes too", command(for: .delete, .command) == .delete),
            ("⌘C copies", command(for: "c", .command) == .copy),
            ("a bare c is typing, not a copy", command(for: "c", []) == nil),
            ("⌥↑ is not ours", command(for: .upArrow, .option) == nil),

            ("a hidden password is never spoken", PasswordValue.spoken(nil) == "Password hidden"),
            ("a revealed one is", PasswordValue.spoken("hunter2") == "hunter2"),
            ("the delete toast names the account and site", deletedText(all[0]) == "Deleted ada · bank.example"),
            ("…and copes with a login that has none",
             deletedText(.init(host: "x.example", account: "")) == "Deleted login · x.example"),
        ]
    }
}

/// Its defaults binding is recreated when Settings changes its selected profile.
struct PasswordSavingPreference: View {
    let profileID: UUID
    @AppStorage private var offersSaving: Bool

    init(profileID: UUID) {
        self.profileID = profileID
        _offersSaving = AppStorage(wrappedValue: true, Passwords.offerSavingKey(profileID), store: UserDefaults.vane)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.captionGap) {
            SettingsRow("Offer to save passwords") {
                Toggle("Offer to save passwords", isOn: Binding(
                    get: { offersSaving },
                    set: { Passwords.setOffersSaving($0, profileID: profileID) }))
                    .labelsHidden()
            }
            Footnote("Applies to this profile. Saved-password autofill, manual edits, and imports remain available.")
            PasswordFillAuthenticationRow()
        }
    }
}

/// App-wide: who may sit at this Mac is not a per-profile question.
struct PasswordFillAuthenticationRow: View {
    @AppStorage(PasswordFillGate.requiredKey, store: UserDefaults.vane) private var required = true

    var body: some View {
        SettingsRow("Require Touch ID to fill passwords") {
            Toggle("Require Touch ID to fill passwords", isOn: Binding(
                get: { _ = required; return PasswordFillGate.isRequired },
                set: { PasswordFillGate.shared.setRequired($0) }))
                .labelsHidden()
        }
        Footnote("Asks once, then not again for five minutes or until the Mac locks or sleeps. Uses your login password when Touch ID is unavailable.")
    }
}

/// Only non-secret login metadata enters this cache. Authentication and plaintext stay
/// in PasswordManagerSecrets; building presentation never queries the Keychain.
@MainActor final class Feel06PasswordPresentation {
    private struct Key: Equatable {
        let logins: [Passwords.Login]
        let query: String
        let sort: PasswordSort
        let used: [String: Date]
    }
    private let cache = Feel06PresentationCache<Key, [(host: String, logins: [Passwords.Login])]>()

    func groups(_ logins: [Passwords.Login], query: String, sort: PasswordSort,
                used: [String: Date]) -> [(host: String, logins: [Passwords.Login])] {
        cache.value(for: Key(logins: logins, query: query, sort: sort, used: used)) {
            PasswordsPane.groups(logins, query: query, sort: sort, used: used)
        }
    }
}

/// Explicitly opening Passwords may read Keychain attributes, but that synchronous
/// system call must not hold up window presentation. It never requests secret data.
@MainActor final class Feel06PasswordMetadata: ObservableObject {
    typealias Fetch = @Sendable (UUID) throws -> [Passwords.Login]
    @Published private(set) var logins: [Passwords.Login] = []
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    /// When the fetch behind `logins` started. Changes on every successful load, even
    /// when the list itself is the same.
    @Published private(set) var fetchedAt: ContinuousClock.Instant?
    private var profileID: UUID?
    private var request: UUID?
    private var task: Task<Void, Never>?
    private var closing: AnyCancellable?
    private let fetch: Fetch

    init(fetch: @escaping Fetch = { try Passwords.allChecked(profileID: $0) }) {
        self.fetch = fetch
    }

    func load(profileID: UUID) {
        if closing == nil, let observer = SettingsWindow.onClose({ [weak self] in self?.cancel() }) {
            closing = AnyCancellable { NotificationCenter.default.removeObserver(observer) }
        }
        cancel()
        if self.profileID != profileID { logins = [] }
        self.profileID = profileID
        let request = UUID(), fetch = fetch, started = ContinuousClock.now
        self.request = request
        busy = true
        error = nil
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try fetch(profileID) }
            }.value
            guard !Task.isCancelled, let self, self.request == request else { return }
            switch result {
            case .success(let logins): self.logins = logins; self.fetchedAt = started
            case .failure(let error): self.error = error.localizedDescription
            }
            self.busy = false
            self.task = nil
        }
    }

    func cancel() {
        request = nil
        task?.cancel()
        task = nil
        busy = false
    }

    func stopWatching() {
        cancel()
        closing?.cancel()
        closing = nil
    }

    deinit { task?.cancel() }
}
