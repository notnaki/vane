import vane

extension DownloadsHooks {
    /// Connects `vane`'s downloads hooks to the features here. Called by `installFeatures()`.
    package static func install() {
        load = { $0.loadList() }
        save = { $0.saveList() }
        clear = { $0.clearHistory() }
        refreshMissing = { $0.refreshDestinations() }
        open = { $0.openFile($1) }
        reveal = { $0.revealFile($1) }
        pause = { $0.pauseDownload($1) }
        resume = { $0.resumeDownload($1) }
        retry = { $0.retryDownload($1) }
        pauseAll = { $0.pauseAllDownloads() }
    }
}
