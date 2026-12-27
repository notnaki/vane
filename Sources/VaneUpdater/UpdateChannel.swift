import Foundation

/// One app and installer, with an explicit opt-in to early builds.
package enum UpdateChannel: String, CaseIterable {
    case stable, nightly

    package static let preferenceKey = "updateChannel"

    package static func stored(_ value: String?) -> UpdateChannel {
        value.flatMap(Self.init(rawValue:)) ?? .stable
    }

    package var title: String { self == .stable ? "Stable" : "Nightly" }
    package var explanation: String {
        switch self {
        case .stable: "Recommended releases. Returning from Nightly waits for a newer stable version."
        case .nightly: "Try the latest changes before release. Nightly builds may have bugs."
        }
    }
    package var apiPath: String {
        self == .stable ? "releases/latest" : "releases?per_page=100"
    }
    // Old caches only know the browser URL. Refetch once instead of letting a 304
    // preserve that URL indefinitely without the API route and its fallback.
    package func cacheKey(_ field: String) -> String { "update.assetAPI.\(rawValue).\(field)" }

    package func release(from data: Data, running: String? = nil) throws -> UpdateRelease? {
        let decoder = JSONDecoder()
        let releases = try self == .stable
            ? [decoder.decode(UpdateRelease.self, from: data)]
            : decoder.decode([UpdateRelease].self, from: data)
        let own = running.flatMap { running in releases.first { $0.tag == "v" + running } }
        return releases.filter { release in
            guard !release.draft, let version = UpdateVersion(release.tag) else { return false }
            if version.pre.isEmpty { return !release.prerelease && !Self.passed(release, by: own) }
            // Only the automated nightly namespace opts in. Betas and release candidates
            // may exist on GitHub but are not either update channel.
            return self == .nightly && release.prerelease && version.pre.count == 3
                && version.pre[0] == "nightly"
                && version.pre.dropFirst().allSatisfy { Int($0).map { $0 > 0 } ?? false }
        }.max { UpdateVersion($0.tag)! < UpdateVersion($1.tag)! }
    }

    /// A stable release can be a nightly from some days ago, published once it proved itself.
    /// To someone already on a later nightly it is older code under a higher number, so they
    /// wait for what comes after it. Whatever the number: nightlies always count on by a patch,
    /// and the stable made from one is a minor or major version when it carries a new feature.
    private static func passed(_ stable: UpdateRelease, by own: UpdateRelease?) -> Bool {
        guard let own, UpdateVersion(own.tag)?.pre.isEmpty == false,
              let made = stable.created, let ours = own.created else { return false }
        return made < ours   // ISO 8601 in UTC: text order is time order
    }
}

package struct UpdateRelease: Decodable {
    package struct Asset: Decodable {
        package let name: String
        package let url: String
        package let browserURL: String?
        enum CodingKeys: String, CodingKey {
            case name, url
            case browserURL = "browser_download_url"
        }
    }
    package let tag: String
    let draft: Bool
    let prerelease: Bool
    /// When its tag was made, or for a plain tag its commit. Not when it was published.
    let created: String?
    package let assets: [Asset]
    enum CodingKeys: String, CodingKey {
        case tag = "tag_name"
        case created = "created_at"
        case draft, prerelease, assets
    }
}
