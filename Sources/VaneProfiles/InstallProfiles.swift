import vane

extension ProfilesHooks {
    package static func install() {
        removeData = { ProfileDataRemoval.remove($0, $1) }
        removeDataAsync = { await ProfileDataRemoval.removeAsync($0, $1) }
        moveSpace = { $0.transferSpace($1, from: $2, to: $3, defaults: $4) }
        moveSpaceAsync = { await $0.transferSpaceAsync($1, from: $2, to: $3, defaults: $4) }
        sweepOrphanedDataStores = { ProfileManager.sweepOrphanedDataStores(keeping: $0) }
    }
}
