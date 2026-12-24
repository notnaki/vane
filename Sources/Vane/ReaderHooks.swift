// Hooks the VaneReader module fills (`ReaderHooks.install()`); see docs/agents/modules.md.
import Foundation
import WebKit

/// Saving pages for offline reading, the saved-copy window and the Boost editor live in
/// VaneReader, which vane cannot import. All are user actions or profile/article removal,
/// never per frame.
@MainActor package enum ReaderHooks {
    /// Page Actions ▸ Save for Offline (`ReadingQueueCapture.shared.save`).
    package static var saveForOffline: (Tab, TabStore) async -> Void = { _, _ in }
    /// Opens a saved article's offline copy in its own window (`SavedReaderWindow.show`).
    package static var showSavedCopy: (_ articleID: UUID, _ repository: ReadingQueueStore, _ origin: TabStore,
                                       _ preparation: Feel07ArticlePreparation) -> Void = { _, _, _, _ in }
    /// Closes a profile's saved-copy windows (`SavedReaderWindow.forget`).
    package static var forgetSavedCopies: (_ profileID: UUID) -> Void = { _ in }
    /// Closes one saved-copy window (`SavedReaderWindow.close`).
    package static var closeSavedCopy: (_ articleID: UUID, _ profileID: UUID) -> Void = { _, _ in }
    /// Opens a new Boost editor panel for a tab that has none (`SiteBoostEditor.openNew`).
    package static var openBoostEditor: (Tab) -> Void = { _ in }
    /// Reader mode's extraction and document (`Reader.enter`, `Reader.isAvailable`,
    /// `Reader.extract`): the user's toggle, the probe after each page load, and the
    /// one-shot extraction for a summary or Ask on Page.
    package static var enter: (Tab) -> Void = { _ in }
    package static var isAvailable: (WKWebView) async -> Bool = { _ in false }
    package static var extract: (WKWebView) async -> Reader.Extraction? = { _ in nil }
    /// Boost's scripts on a new web view's content controller (`SiteBoostScripts.install`).
    package static var installBoostScripts: (WKUserContentController) -> Void = { _ in }
    /// A message from a page's Boost runtime: ready, loaded, pick, undo, done
    /// (`SiteBoosts.receive`).
    package static var boostMessage: (WKScriptMessage, Tab) -> Void = { _, _ in }
}

/// An open Boost editor panel (VaneReader's `BoostEditorSession`). The Boost runtime reaches
/// it on navigation and on the page's pick/undo/done messages, through `SiteBoostEditor`.
@MainActor package protocol SiteBoostEditorSession: AnyObject {
    var zapping: Bool { get }
    func focus()
    func close()
    /// The tab has started for another document, or for its own again.
    func pageLeaving()
    /// And is now at one of this site's.
    func pageArrived(_ origin: String)
    func setZap(_ on: Bool)
    func undoPick()
    func pick(_ selector: String)
    func report(_ result: String)
}

/// Open Boost editors by tab. Stays in vane so navigation only does a dictionary lookup
/// when no editor is open; the panel itself is in VaneReader.
@MainActor package enum SiteBoostEditor {
    package static var sessions: [UUID: any SiteBoostEditorSession] = [:]

    package static func open(tab: Tab) {
        if let session = sessions[tab.id] { session.focus(); return }
        ReaderHooks.openBoostEditor(tab)
    }
    package static func close(tab: Tab) { sessions[tab.id]?.close() }
    static func pageLeaving(tab: Tab) { sessions[tab.id]?.pageLeaving() }
    package static func pageArrived(_ origin: String, tab: Tab) { sessions[tab.id]?.pageArrived(origin) }
    package static func toggleZap(tab: Tab) { if let session = sessions[tab.id] { session.setZap(!session.zapping) } }
    package static func undo(tab: Tab) { sessions[tab.id]?.undoPick() }
    package static func acceptsPick(tab: Tab) -> Bool { sessions[tab.id]?.zapping == true }
    package static func pick(_ selector: String, tab: Tab) { sessions[tab.id]?.pick(selector) }
    package static func stopZap(tab: Tab) { sessions[tab.id]?.setZap(false) }
    package static func report(_ result: String, tab: Tab) { sessions[tab.id]?.report(result) }
}
