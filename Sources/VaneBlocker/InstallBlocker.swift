import vane

extension BlockerHooks {
    @MainActor package static func install() {
        refresh = { Blocker.refreshRules(completion: $0) }
        chooseAndAddList = { Blocker.addListFromDisk() }
        closePrivateRules = { Blocker.closePrivateCache() }
        hasPrivateRules = { Blocker.hasPrivateCache }
    }
}
