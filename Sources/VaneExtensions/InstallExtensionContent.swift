import vane

extension ExtensionContentHooks {
    @MainActor package static func install() {
        refreshFilters = { await $0.refreshFilters() }
        watchFilters = { $0.watchFilters() }
        applyUserScripts = { $0.applyNow() }
    }
}
