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
        decideDestination = { $0.decideDestination(for: $1, response: $2, suggestedFilename: $3, completionHandler: $4) }
        didFinish = { $0.finishDownload($1) }
        savePDF = { $0.savePDF($1, suggestedFilename: $2, source: $3, from: $4) }
        inspectDestination = { Downloads.inspectDestination($0) }
        backfillCachedRows = { Downloads.backfillCachedRows(for: $0, folder: $1, grant: $2) }
        backfillPersistedRows = { Downloads.backfillPersistedRows(for: $0, in: $1, folder: $2, grant: $3) }
    }
}
