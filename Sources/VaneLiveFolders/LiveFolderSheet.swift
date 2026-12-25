import SwiftUI
import vane
import VaneSettingsKit

/// "Edit Live Folder…": sign in, say what the folder tracks, name it.
///
/// It is no longer what "New Live Folder…" opens. Arc asks nothing to make one — the folder
/// is simply there, holding the pull requests you and your team have between you — and this
/// is where any of that is changed afterwards. The one build it still opens for a *new*
/// folder is one with no client secret compiled in, which has no consent page to send anyone
/// to and so still takes a personal access token; see `OAuthSecret` and `LiveFolders.route`.
///
/// ponytail: one sheet, no wizard. Arc walks you through picking a service, signing in and
/// choosing a filter on three screens; there is one service, and three screens for three
/// fields is three screens too many.
struct LiveFolderSheet: View {
    let store: TabStore
    /// nil for a new folder, the folder being changed for "Edit Live Folder…".
    var editing: Folder?
    @ObservedObject var live: LiveFolders
    @Environment(\.dismiss) private var dismiss

    @State private var query = GitHubQuery()
    /// Issues rather than pull requests. Same sign-in, same search, `is:issue`.
    @State private var issues = false
    @State private var name = ""
    @State private var repo = ""
    @State private var token = ""
    @State private var login: String?
    @State private var problem: String?
    @State private var checking = false
    @State private var lookup: Task<Void, Never>?
    /// The pull requests this folder has been told to stop showing, as they stood when the
    /// sheet opened. Held here rather than read off `editing` so the row goes away the moment
    /// the button is pressed — `editing` is the copy the sheet was handed.
    @State private var hidden: [String] = []
    /// "Show Hidden Again" was pressed. Applied by Save, like every other field here, so
    /// Cancel leaves the folder exactly as it was.
    @State private var showHidden = false

    private var repoIsWrong: Bool {
        !repo.trimmingCharacters(in: .whitespaces).isEmpty && GitHub.repository(repo) == nil
    }

    /// What the folder ends up called: what was typed, else the filter's own label — so a
    /// folder is never called "New Folder" and never nameless.
    private var folderName: String { TabActions.cleanName(name) ?? query.filter.title }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            Text(editing == nil ? "New Live Folder" : "Edit Live Folder").font(Look.heading)
            Text("A folder that keeps itself filled with the GitHub pull requests or issues "
                 + "you care about. Rows appear and vanish as they open and close.")
                .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if login == nil { signIn } else { folder }

            HStack {
                Spacer()
                Button("Cancel") { lookup?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Create Folder" : "Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(login == nil || repoIsWrong)
            }
        }
        .padding(Look.paneMargin)
        .frame(width: 460)
        .onAppear(perform: load)
        .onDisappear { lookup?.cancel() }
        .onChange(of: live.needsReconnect) { login = live.connectedLogin }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(editing == nil ? "New Live Folder" : "Edit Live Folder")
    }

    // MARK: Signing in

    private var signIn: some View {
        SettingsCard {
            // Only where there is a consent page to send anyone to. In a source checkout
            // `OAuthSecret.gitHub` is nil, the button would open a page GitHub answers with
            // "The redirect_uri is not associated with this application", and the token
            // field below it is the way in — see `LiveFolders.route`.
            if OAuthSecret.gitHub != nil {
                SettingsRow("GitHub") {
                    Button(live.needsReconnect ? "Reconnect…" : "Connect…") {
                        live.connect(in: store, thenCreate: nil)
                        dismiss()
                    }
                }
            }
            SettingsRow("Personal access token") {
                // Secure, and never held anywhere but this field and the keychain: the
                // token is a password with a repository behind it.
                SecureField("ghp_…", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit { check() }
                    .accessibilityLabel("GitHub personal access token")
            }
            SettingsRow("") {
                Button("Create one on GitHub") {
                    // In a tab, not the default browser: the user is already in a browser.
                    if let u = URL(string: "https://github.com/settings/tokens") { store.newTab(u) }
                    dismiss()
                }
                .buttonStyle(.link)
                Spacer(minLength: Look.inset)
                Button(checking ? "Checking…" : "Sign In") { check() }
                    .disabled(checking || TabActions.cleanName(token) == nil)
            }
            Footnote(problem ?? (live.needsReconnect
                ? "GitHub rejected the saved sign-in. Reconnect to try again. Your saved credential and folder tabs have been kept."
                : tokenFootnote))
        }
    }

    /// What the token field says for itself. The last sentence is only there in a build that
    /// cannot do the web flow, because that is the build where a user would otherwise think
    /// pasting a token is what Vane asks of everybody.
    private var tokenFootnote: String {
        "A classic token with the “repo” scope, or a fine-grained token that can read pull "
            + "requests and issues. It is stored in your keychain, for this profile only."
            + (OAuthSecret.gitHub == nil ? " Signed releases connect with one click." : "")
    }

    // MARK: What it tracks

    private var folder: some View {
        SettingsCard {
            SettingsRow("Signed in as") {
                Text(login ?? "").font(Look.text).foregroundStyle(Look.inkSecondary)
                Button("Sign Out") { signOut() }.buttonStyle(.link)
            }
            SettingsRow("Shows") {
                Picker("", selection: $issues) {
                    Text("Pull Requests").tag(false)
                    Text("Issues").tag(true)
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel("Pull requests or issues")
                // Issues have no reviews: Review Requested would always be empty.
                .onChange(of: issues) { if issues, query.filter == .reviewRequested { query.filter = .involved } }
            }
            SettingsRow("Which") {
                Picker("", selection: $query.filter) {
                    ForEach(GitHubQuery.Filter.allCases.filter { !issues || $0 != .reviewRequested }) {
                        Text($0.title).tag($0)
                    }
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel("What the folder tracks")
            }
            SettingsRow("Active in") {
                Picker("", selection: $query.age) {
                    Text("Any Time").tag(GitHubQuery.Age?.none)
                    ForEach(GitHubQuery.Age.allCases) { Text($0.title).tag(Optional($0)) }
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel("How recently they were touched")
            }
            SettingsRow("In repository") {
                TextField("Every repository", text: $repo)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .accessibilityLabel("Repository, owner slash name")
            }
            // Issues have no CI checks.
            if !issues {
                SettingsRow("Check status") {
                    Toggle("", isOn: $query.checks)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel("Show a dot for each pull request’s CI checks")
                }
            }
            SettingsRow("Folder name") {
                TextField(query.filter.title, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .accessibilityLabel("Folder name")
            }
            // Only when there is something hidden to bring back. A row that says "Show 0
            // Hidden Again" is a row explaining a feature nobody has used yet.
            if editing != nil, !hidden.isEmpty {
                SettingsRow("Hidden rows") {
                    Button("Show \(hidden.count) Hidden Again") {
                        showHidden = true
                        hidden = []
                    }
                }
            }
            Footnote(repoIsWrong
                     ? "A repository is written “owner/name”, like apple/swift."
                     : "Refreshes every five minutes, when you unfold it, and when you come "
                       + "back to the window — every minute while a check is running.")
        }
    }

    // MARK: Doing it

    private func load() {
        login = live.connectedLogin
        guard let editing, let source = editing.live, let q = source.query else { return }
        hidden = editing.dismissed ?? []
        query = q
        issues = source.isIssues
        repo = q.repo ?? ""
        name = editing.name
    }

    /// The token is tested before it is stored: a token that cannot say who it belongs to
    /// would fill nothing, and finding that out from an empty folder is finding it out late.
    private func check() {
        guard let typed = TabActions.cleanName(token) else { return }
        checking = true
        problem = nil
        lookup = Task {
            let answer = await LiveFolders.identify(token: typed)
            guard !Task.isCancelled else { return }     // cancelled: nothing is stored
            switch answer {
            case .success(let who):
                if await live.saveAsync(login: who, token: typed) {
                    login = who
                    token = ""
                } else {
                    problem = "The keychain would not store the token."
                }
            case .failure(let trouble):
                problem = trouble.says
            }
            if let problem { axAnnounce(problem) }
            checking = false
        }
    }

    private func signOut() {
        live.signOut()
        login = nil
    }

    private func commit() {
        let q = GitHubQuery(filter: query.filter, repo: GitHub.repository(repo),
                            age: query.age, checks: !issues && query.checks)
        let source: LiveSource = issues ? .issues(q) : .github(q)
        if let editing {
            store.editLiveFolder(editing.id, named: folderName, source: source)
            // After the edit, so its refresh asks the folder's new search, not the old one.
            if showHidden { store.showHiddenAgain(editing.id) }
        } else {
            store.newLiveFolder(named: folderName, source: source)
        }
        dismiss()
    }
}
