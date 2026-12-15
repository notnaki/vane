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

    package func release(from data: Data) throws -> UpdateRelease? {
        let decoder = JSONDecoder()
        let releases = try self == .stable
            ? [decoder.decode(UpdateRelease.self, from: data)]
            : decoder.decode([UpdateRelease].self, from: data)
        return releases.filter { release in
            guard !release.draft, let version = UpdateVersion(release.tag) else { return false }
            if version.pre.isEmpty { return !release.prerelease }
            // Only the automated nightly namespace opts in. Betas and release candidates
            // may exist on GitHub but are not either update channel.
            return self == .nightly && release.prerelease && version.pre.count == 3
                && version.pre[0] == "nightly"
                && version.pre.dropFirst().allSatisfy { Int($0).map { $0 > 0 } ?? false }
        }.max { UpdateVersion($0.tag)! < UpdateVersion($1.tag)! }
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
    package let assets: [Asset]
    enum CodingKeys: String, CodingKey {
        case tag = "tag_name"
        case draft, prerelease, assets
    }
}
