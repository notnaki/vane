import SwiftUI
import vane
import VaneSettingsKit

/// "New Live Folder ▸ Feed…" and a feed folder's "Edit Live Folder…": an address and a name.
/// The address may be the feed itself or any page that advertises one (`Feeds.resolve`);
/// what is saved is the feed it led to.
struct FeedFolderSheet: View {
    let store: TabStore
    /// nil for a new folder.
    var editing: Folder?
    @Environment(\.dismiss) private var dismiss

    @State private var address = ""
    @State private var name = ""
    @State private var saved: FeedSource?
    @State private var problem: String?
    @State private var checking = false
    @State private var lookup: Task<Void, Never>?
    @State private var hidden: [String] = []
    @State private var showHidden = false

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            Text(editing == nil ? "New Feed Folder" : "Edit Live Folder").font(Look.heading)
            Text("A folder that keeps itself filled with a site’s newest posts. Paste a feed, "
                 + "or any page that has one: a blog, a YouTube channel, a subreddit.")
                .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsCard {
                SettingsRow("Address") {
                    // Verbatim: a string literal title is Markdown, and would draw as a link.
                    TextField(text: $address, prompt: Text(verbatim: "https://example.com")) { Text("Address") }
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .onSubmit { commit() }
                        .accessibilityLabel("Feed or website address")
                }
                SettingsRow("Folder name") {
                    TextField(saved?.site ?? "The feed’s own name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .accessibilityLabel("Folder name")
                }
                if editing != nil, !hidden.isEmpty {
                    SettingsRow("Hidden rows") {
                        Button("Show \(hidden.count) Hidden Again") {
                            showHidden = true
                            hidden = []
                        }
                    }
                }
                Footnote(problem ?? "Shows the newest \(Feeds.cap) posts. Refreshes every 15 minutes, "
                         + "when you unfold it, and with Refresh Now.")
            }

            HStack {
                Spacer()
                Button("Cancel") { lookup?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(checking ? "Finding Feed…" : editing == nil ? "Create Folder" : "Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(checking || TabActions.cleanName(address) == nil)
            }
        }
        .padding(Look.paneMargin)
        .frame(width: 480)
        .onAppear(perform: load)
        .onDisappear { lookup?.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(editing == nil ? "New Feed Folder" : "Edit Live Folder")
    }

    private func load() {
        guard let editing, case .feed(let feed)? = editing.live else { return }
        saved = feed
        address = feed.url
        name = editing.name
        hidden = editing.dismissed ?? []
    }

    private func commit() {
        guard !checking, let typed = TabActions.cleanName(address) else { return }
        // An unchanged address needs no network: a rename is only a rename.
        if let saved, typed == saved.url { finish(saved); return }
        checking = true
        problem = nil
        lookup = Task {
            let found = await Feeds.resolve(typed, profileID: store.profileID)
            guard !Task.isCancelled else { return }     // cancelled: no folder after all
            switch found {
            case .success(let (source, _)): finish(source)
            case .failure(let trouble):
                problem = Feeds.problem(creating: trouble)
                axAnnounce(problem ?? "")
            }
            checking = false
        }
    }

    private func finish(_ source: FeedSource) {
        let folderName = TabActions.cleanName(name) ?? source.site
        if let editing {
            store.editLiveFolder(editing.id, named: folderName, source: .feed(source))
            if showHidden { store.showHiddenAgain(editing.id) }
        } else {
            store.newLiveFolder(named: folderName, source: .feed(source))
        }
        dismiss()
    }
}
