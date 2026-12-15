import vane

extension ProfilesHooks {
    package static func install() {
        removeData = { ProfileDataRemoval.remove($0, $1) }
        removeDataAsync = { await ProfileDataRemoval.removeAsync($0, $1) }
    }
}
