import Foundation
import Combine
import WebKit
import vane

@MainActor final class ReadingQueueCapture: ObservableObject {
    static let shared = ReadingQueueCapture()
    @Published private(set) var capturing: Set<UUID> = []
    @Published private(set) var messages: [UUID: String] = [:]
    private var sources = Set<String>()
    static func canSave(tab: Tab?, in store: TabStore?) -> Bool { Reader.canSaveForOffline(tab: tab, in: store) }
    func save(tab: Tab, in store: TabStore) async {
        guard !store.isPrivate, !tab.isPrivate else { messages[tab.id] = ReadingQueueFailure.privateBrowsing.localizedDescription; return }
        guard Self.canSave(tab: tab, in: store) else { Toasts.show("Couldn’t save article", kind: .error, detail: ReadingQueueFailure.unsupported.localizedDescription, in: store); return }
        let page = tab.existingWeb?.url
        let key = "\(store.profileID)/\(page?.absoluteString ?? "")"
        guard sources.insert(key).inserted else { return }
        Motion.list { capturing.insert(tab.id); messages[tab.id] = "Saving…" }
        Toasts.show("Saving article…", icon: .spinner, in: store)
        defer { sources.remove(key); _ = Motion.list { capturing.remove(tab.id) } }
        do {
            let repository = try ReadingQueueStore.shared(profileID: store.profileID, directory: Store.directory)
            var alreadySaved = false
            let article = try await Self.capture(tab: tab, in: store, repository: repository, images: ReadingQueueImages(profileID: store.profileID), onAlreadySaved: { alreadySaved = true })
            let text = alreadySaved ? "Already saved." : (article.missingImages > 0 ? "Article saved. Some images were unavailable." : "Article saved for offline reading.")
            Motion.list { messages[tab.id] = text }
            let title = alreadySaved ? "Already saved" : (article.missingImages > 0 ? "Saved without some images" : "Saved to Reading Queue")
            Toasts.show(title, icon: .symbol("book"), action: ("View", { Library.open(.readingQueue, in: store) }), in: store)
        } catch {
            Motion.list { messages[tab.id] = error.localizedDescription }
            // Only for the same page: the tab may show another article by now.
            var retry: (title: String, run: @MainActor () -> Void)?
            if tab.existingWeb?.url == page {
                retry = ("Retry", { Task { @MainActor in await self.save(tab: tab, in: store) } })
            }
            Toasts.show("Couldn’t save article", kind: .error, detail: error.localizedDescription, action: retry, in: store)
        }
    }
    static func capture(tab: Tab, in store: TabStore, repository: ReadingQueueStore,
                        images: any ReadingQueueImageLoading, onAlreadySaved: () -> Void = {}) async throws -> ReadingArticle {
        guard !store.isPrivate, !tab.isPrivate, repository.profileID != Profile.incognito.id else { throw ReadingQueueFailure.privateBrowsing }
        guard tab.profileID == store.profileID, repository.profileID == store.profileID,
              let web = tab.existingWeb, !web.isLoading,
              let url = web.url, ReadingArticleCodec.webURL(url.absoluteString) != nil,
              tab.easelID == nil else { throw ReadingQueueFailure.unsupported }
        let generation = tab.readingDocumentGeneration
        func current() throws {
            guard tab.readingDocumentGeneration == generation, tab.existingWeb === web,
                  web.url == url, !web.isLoading, store.profileID == repository.profileID,
                  !repository.invalidated, !store.isParked, store.everyTab.contains(where: { $0 === tab }) else { throw ReadingQueueFailure.staleCapture }
        }
        await repository.waitUntilReady()
        try current()
        if let existing = repository.articles.first(where: { $0.sourceURL == url.absoluteString }) { onAlreadySaved(); return existing }
        let extracted: Reader.Extraction?
        if let retained = Reader.savedExtraction(for: tab) { extracted = retained }
        else { extracted = await Reader.extract(from: web) }
        try current()
        guard let extraction = extracted, Reader.isEnough(words: extraction.words) else { throw ReadingQueueFailure.unsupported }
        // In reading order: an article with more pictures than a copy may hold keeps its first ones.
        var imageURLs: [URL] = [], stack = extraction.nodes.reversed().map { ($0, 1) }, nodes = 0
        while let (node, depth) = stack.popLast() {
            nodes += 1
            guard depth <= 64, nodes <= 50_000 else { throw ReadingQueueFailure.tooLarge }
            if node.e == "img", let resolved = Reader.resolve(node.a?["src"] ?? "", base: url), let image = ReadingArticleCodec.webURL(resolved) { imageURLs.append(image) }
            stack += (node.c ?? []).reversed().map { ($0, depth + 1) }
        }
        if imageURLs.isEmpty, let lead = Reader.resolve(extraction.lead, base: url), let image = ReadingArticleCodec.webURL(lead) { imageURLs.append(image) }
        // Fetched under a possibly upgraded address; the page's nodes keep naming the original.
        let pairs = imageURLs.compactMap { image in ReadingQueueImages.fetchable(image, article: url).map { (image.absoluteString, $0) } }
        let urls = pairs.map(\.1)
        let worker = Task.detached(priority: .userInitiated) { await images.collect(urls: urls) }
        let collected = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation(); try current()
        let mapping = Dictionary(pairs.compactMap { original, fetched in collected.mapping[fetched.absoluteString].map { (original, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        func normalize(_ nodes: [Reader.Node]) -> [ReadingArticle.Node] {
            nodes.flatMap { node -> [ReadingArticle.Node] in
                if let text = node.x { return [.init(x: text)] }
                let children = normalize(node.c ?? [])
                guard let tag = node.e, Reader.allowed.contains(tag) else { return children }
                guard ReadingArticleCodec.tags.contains(tag) else {
                    return [.init(e: tag == "caption" ? "p" : "i", c: children, r: (node.a ?? [:]).merging(["tag": tag]) { $1 })]
                }
                if tag == "img" {
                    guard let source = Reader.resolve(node.a?["src"] ?? "", base: url), let local = mapping[source] else { return [] }
                    return [.init(e: "img", a: ["src": local, "alt": String((node.a?["alt"] ?? "").prefix(4_096))])]
                }
                if tag == "a" {
                    guard let href = Reader.resolve(node.a?["href"] ?? "", base: url), ReadingArticleCodec.isLink(href) else { return children }
                    return [.init(e: tag, a: ["href": href], c: children)]
                }
                return [.init(e: tag, c: children, r: node.a)]
            }
        }
        var body = normalize(extraction.nodes)
        if !body.contains(where: { $0.e == "img" }), imageURLs.count == 1, extraction.nodes.allSatisfy({ $0.e != "img" }),
           let lead = Reader.resolve(extraction.lead, base: url), let mapped = mapping[lead], !bodyImage(body) {
            body.insert(.init(e: "img", a: ["src": mapped, "alt": ""]), at: 0)
        }
        var article = ReadingArticle(profileID: repository.profileID,
            title: extraction.title.isEmpty ? (tab.title.isEmpty ? url.host! : tab.title) : extraction.title,
            sourceURL: url.absoluteString, nodes: body)
        article.byline = extraction.byline
        article.resources = collected.resources; article.missingImages = collected.missingCount
        let saved = try await repository.publish(.init(article: article, images: collected.images), validity: current)
        if saved.id != article.id { onAlreadySaved() }
        return saved
    }
    private static func bodyImage(_ nodes: [ReadingArticle.Node]) -> Bool {
        nodes.contains { $0.e == "img" || bodyImage($0.c ?? []) }
    }
}
