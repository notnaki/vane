import SwiftUI

enum ReadingQueueFilter: String, CaseIterable, Sendable { case all = "All", unread = "Unread", read = "Read" }
enum ReadingQueueSearch {
    static func results(articles: [ReadingArticle], query: String, filter: ReadingQueueFilter) -> [ReadingArticle] {
        articles.filter { (filter == .all || $0.isRead == (filter == .read)) && ReadingArticleCodec.matches($0, query: query) }
            .sorted { $0.capturedAt == $1.capturedAt ? $0.id.uuidString < $1.id.uuidString : $0.capturedAt > $1.capturedAt }
    }
    static func results(items: [ReadingQueueItem], query: String, filter: ReadingQueueFilter, profileIDs: Set<UUID> = []) -> [ReadingQueueItem] {
        var found: [ReadingQueueItem] = []
        for item in items {
            guard !Task.isCancelled else { return [] }
            if (profileIDs.isEmpty || profileIDs.contains(item.profileID))
                && (filter == .all || item.article.isRead == (filter == .read)) && ReadingArticleCodec.matches(item.article, query: query) {
                found.append(item)
            }
        }
        return found.sorted {
            if $0.article.capturedAt != $1.article.capturedAt { return $0.article.capturedAt > $1.article.capturedAt }
            if $0.article.id != $1.article.id { return $0.article.id.uuidString < $1.article.id.uuidString }
            return $0.profileID.uuidString < $1.profileID.uuidString
        }
    }
}

struct ReadingQueueHost: View {
    let origin: TabStore
    var body: some View {
        if origin.isPrivate { Text("Offline saving is unavailable in private browsing.").padding() }
        else { ReadingQueuePane(origin: origin) }
    }
}

struct ReadingQueuePane: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @StateObject private var collection = ReadingQueueCollection()
    let origin: TabStore
    @Bindable private var library = Library.shared
    @StateObject private var preparation = Feel07ArticlePreparation()
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var hoveredArticle: ReadingQueueIdentity?
    @State private var filter = ReadingQueueFilter.all
    @State private var results: [ReadingQueueItem] = []
    @State private var message: String?
    @State private var searching = true
    @FocusState private var focusedArticle: ReadingQueueIdentity?
    private struct Request: Equatable, Sendable { var query: String; var filter: ReadingQueueFilter; var profileIDs: Set<UUID>; var revisions: [ReadingQueueCollection.Revision] }
    private struct PreparationRequest: Equatable {
        var identity: ReadingQueueIdentity
        var revision: Int
    }
    private var preparationRequest: PreparationRequest? {
        guard !origin.isPrivate, !batterySaver.isActive,
              let identity = hoveredArticle ?? focusedArticle,
              results.contains(where: { $0.id == identity && $0.article.hasOfflineContent != false }),
              let repository = collection.repository(for: identity.profileID) else { return nil }
        return .init(identity: identity, revision: repository.revision)
    }
    private var profileIDs: Set<UUID> { library.profileFilters[.readingQueue, default: []] }
    private var request: Request { .init(query: library.query, filter: filter, profileIDs: profileIDs, revisions: collection.revisions) }
    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task { do { try await work(); message = nil } catch { message = error.localizedDescription; axAnnounce(error.localizedDescription) } }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            LibraryHead(store: origin, section: .readingQueue, filtering: filter != .all, query: $library.query) {
                Picker("Show", selection: $filter) { ForEach(ReadingQueueFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.menu)
            } actions: { Button("Retry / Refresh") { collection.reload(); message = nil } }
            Text("\(collection.usage.articleCount) saved · \(size(collection.usage.publishedBytes))").font(Look.caption).foregroundStyle(Look.inkSecondary)
            if collection.usage.pendingCleanupBytes > 0 {
                Text("\(size(collection.usage.pendingCleanupBytes)) pending cleanup").font(Look.caption).foregroundStyle(Look.inkSecondary)
            }
            if let message {
                Text(message).font(Look.caption).foregroundStyle(Look.inkSecondary)
            }
            ForEach(collection.failures) { failure in
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(failure.profileName): \(failure.message)").font(Look.caption).foregroundStyle(Look.inkSecondary)
                    Button("Retry") { collection.reload(profileID: failure.id); message = nil }
                }.accessibilityElement(children: .contain)
            }
            Text(collection.loading ? "Loading saved articles…" : "Searching…")
                .font(Look.caption).foregroundStyle(Look.inkSecondary)
                .opacity(collection.loading || searching ? 1 : 0)
                .accessibilityHidden(!collection.loading && !searching)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Look.rowGap) {
                    if results.isEmpty && !searching && !collection.loading {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(collection.items.isEmpty ? "Read it later, offline" : "No matching articles").font(Look.heading)
                            Text(collection.items.isEmpty ? "Choose Save for Offline in Page Actions on an article. Saved copies from all profiles appear here." : "Try another search or choose All in Filter.").font(Look.small).foregroundStyle(Look.inkSecondary)
                        }.padding(.vertical, 18)
                    }
                    ForEach(results) { item in row(item) }
                    ForEach(collection.damaged.filter { profileIDs.isEmpty || profileIDs.contains($0.profileID) }) { damage in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Unreadable saved article").font(Look.small)
                            Text(damage.profileName).font(Look.caption).foregroundStyle(Look.inkTertiary)
                            Text(damage.entry.message).font(Look.caption).foregroundStyle(Look.inkSecondary)
                            HStack {
                                Button("Retry") { collection.reload(profileID: damage.profileID) }
                                Button("Remove", role: .destructive) {
                                    perform { try await ownedRepository(damage.profileID).remove(damage.entry.id) }
                                }
                            }
                        }.padding(8)
                    }
                }
            }
        }
        .padding(.horizontal, Look.inset).padding(.top, Look.inset)
        .onDisappear { preparation.clear() }
        .task(id: preparationRequest) {
            preparation.clear()
            guard let asked = preparationRequest else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !Task.isCancelled, preparationRequest == asked, !origin.isPrivate,
                  let repository = collection.repository(for: asked.identity.profileID) else { return }
            await preparation.prepare(asked.identity.articleID, repository: repository)
        }
        .task(id: request) {
            let asked = request, items = collection.items
            searching = true
            let worker = Task.detached(priority: .userInitiated) {
                ReadingQueueSearch.results(items: items, query: asked.query, filter: asked.filter, profileIDs: asked.profileIDs)
            }
            let found = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, request == asked else { return }
            Motion.list { results = found; searching = false }
        }
    }
    private func ownedRepository(_ profileID: UUID) throws -> ReadingQueueStore {
        guard !origin.isPrivate, let repository = collection.repository(for: profileID) else { throw ReadingQueueFailure.staleCapture }
        return repository
    }
    private func openSaved(_ item: ReadingQueueItem) {
        guard !origin.isPrivate, item.article.hasOfflineContent != false,
              let repository = collection.repository(for: item.profileID) else { return }
        ReaderHooks.showSavedCopy(item.article.id, repository, origin, preparation)
    }
    private func row(_ item: ReadingQueueItem) -> some View {
        let article = item.article
        let source = article.hasQueueMetadata == false ? "Article details not synced" : URL(string: article.sourceURL)?.host ?? ""
        let provenance = article.hasQueueMetadata == false ? item.profileName : "\(item.profileName) · \(article.capturedAt.formatted(date: .abbreviated, time: .omitted))"
        let action = article.hasOfflineContent == false ? "live page" : "saved copy"
        let saved = "Saved " + article.capturedAt.formatted() + " · " + size(collection.repository(for: item.profileID)?.bytes(for: article) ?? 0)
        let availability = article.hasOfflineContent == false ? "Open the live page. The offline copy is unavailable on this Mac." : saved
        let help = article.hasQueueMetadata == false ? "Article details are not synced on this Mac." : article.sourceURL + "\n" + availability
        return HStack(alignment: .top, spacing: 7) {
            Button {
                guard !origin.isPrivate, collection.repository(for: item.profileID) != nil else { return }
                if article.hasOfflineContent == false {
                    if article.hasQueueMetadata != false, let url = ReadingArticleCodec.webURL(article.sourceURL) {
                        Library.leadClose(origin); SavedReaderLivePage.open(url, profileID: item.profileID); Library.close(origin)
                    }
                } else { openSaved(item) }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: article.isRead ? "checkmark.circle" : "circle.fill").font(.system(size: 10)).foregroundStyle(article.isRead ? Look.inkTertiary : Look.inkPrimary).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(article.title).font(Look.small).foregroundStyle(Look.inkPrimary).lineLimit(3)
                        Text(source).font(Look.caption).foregroundStyle(Look.inkSecondary).lineLimit(1)
                        if article.hasOfflineContent == false {
                            Text("Offline copy unavailable").font(Look.caption).foregroundStyle(Look.inkSecondary)
                        }
                        Text(provenance).font(Look.caption).foregroundStyle(Look.inkTertiary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).focused($focusedArticle, equals: item.id)
                .accessibilityLabel("\(article.title), \(action) in \(item.profileName), \(article.isRead ? "read" : "unread")")
                .help(help)
            Menu { actions(item) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).tint(Look.inkSecondary).menuIndicator(.hidden).fixedSize().accessibilityLabel("Actions for \(article.title)")
        }.padding(8)
            .onHover { inside in
                if inside { hoveredArticle = item.id }
                else if hoveredArticle == item.id { hoveredArticle = nil }
            }
            .background(focusedArticle == item.id ? chromeTheme.controlFill : .clear, in: .rect(cornerRadius: Look.pillRadius))
            .contextMenu { actions(item) }
    }
    @ViewBuilder private func actions(_ item: ReadingQueueItem) -> some View {
        let article = item.article
        Button("Open Saved Copy") { openSaved(item) }.disabled(article.hasOfflineContent == false)
        Button(article.isRead ? "Mark Unread" : "Mark Read") { perform { try await ownedRepository(item.profileID).setRead(!article.isRead, id: article.id) } }
            .disabled(article.hasQueueMetadata == false)
        Button("Open Live Page") {
            guard !origin.isPrivate, article.hasQueueMetadata != false, collection.repository(for: item.profileID) != nil, let url = ReadingArticleCodec.webURL(article.sourceURL) else { return }
            Library.leadClose(origin); SavedReaderLivePage.open(url, profileID: item.profileID); Library.close(origin)
        }
        .disabled(article.hasQueueMetadata == false)
        if article.hasOfflineContent != false {
            Text("\(size(collection.repository(for: item.profileID)?.bytes(for: article) ?? 0)) saved")
        }
        Divider()
        Button("Remove", role: .destructive) { perform { try await ownedRepository(item.profileID).remove(article.id) } }
    }
}

@MainActor package enum SavedReaderLivePage {
    @discardableResult package static func open(_ url: URL, profileID: UUID) -> TabStore? {
        guard profileID != Profile.incognito.id,
              let profile = ProfileManager.shared.profiles.first(where: { $0.id == profileID }) else { return nil }
        let url = DevicesHooks.linkAddress(url, profileID) ?? url
        if ReadingArticleCodec.webURL(url.absoluteString) != nil {
            let store = Windows.switchTo(profile: profile)
            store.newTab(url); store.window?.makeKeyAndOrderFront(nil)
            return store
        }
        if url.scheme?.lowercased() == "mailto" { NSWorkspace.shared.open(url) }
        return nil
    }
}
