import Foundation
import VaneCore
import vane

/// Committed, identity-preserving entry points for portable library reconciliation, moved
/// out of Sources/Vane/Profiles.swift. Background sync only, never per frame.
extension ProfileManager {
    func ensureICloudProfileNow(_ id: UUID) throws {
        try ICloudApplyContext.check()
        guard isProfileListReadable, !wasDeleted(id), id != Profile.incognito.id else { throw CocoaError(.fileReadCorruptFile) }
        if profiles.contains(where: { $0.id == id }) { return }
        try markICloudPlaceholder(id, category: "profiles", placeholder: true)
        try mergeICloudProfile(Profile(id: id, name: "Synced profile"), placeholder: true)
    }

    package func mergeICloudProfile(_ profile: Profile, position: Int? = nil, placeholder: Bool = false) throws {
        guard profile.id != Profile.incognito.id, !wasDeleted(profile.id), isProfileListReadable else {
            throw CocoaError(.fileWriteUnknown)
        }
        var next = profiles.filter { $0.id != profile.id }
        let old = profiles.firstIndex { $0.id == profile.id } ?? next.count
        next.insert(profile, at: min(max(0, position ?? old), next.count))
        try ICloudApplyContext.check()
        guard publishICloudProfiles(next) else { throw CocoaError(.fileWriteUnknown) }
        if !placeholder { try markICloudPlaceholder(profile.id, category: "profiles", placeholder: false) }
    }

    private func iCloudPlaceholders() throws -> [String: Set<UUID>] {
        if let iCloudPlaceholderCache { return iCloudPlaceholderCache }
        let file = directory.appendingPathComponent("icloud-parent-placeholders.json")
        let markers: [String: Set<UUID>]
        do { markers = try JSONDecoder().decode([String: Set<UUID>].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { markers = [:] }
        iCloudPlaceholderCache = markers
        return markers
    }

    package func markICloudPlaceholder(_ id: UUID, category: String, placeholder: Bool, profileID: UUID? = nil) throws {
        try ICloudApplyContext.check()
        var markers = try iCloudPlaceholders()
        let key = profileID.map { category + ":" + $0.uuidString.lowercased() } ?? category
        if (markers[key]?.contains(id) == true) == placeholder { return }
        if placeholder { markers[key, default: []].insert(id) }
        else { markers[key]?.remove(id) }
        let file = directory.appendingPathComponent("icloud-parent-placeholders.json")
        try ICloudApplyContext.check()
        guard SnapshotPersistence.write(try JSONEncoder().encode(markers), to: file) else { throw CocoaError(.fileWriteUnknown) }
        iCloudPlaceholderCache = markers
    }

    package func isICloudPlaceholder(_ id: UUID, category: String, profileID: UUID? = nil) throws -> Bool {
        let key = profileID.map { category + ":" + $0.uuidString.lowercased() } ?? category
        return try iCloudPlaceholders()[key]?.contains(id) == true
    }

    package func committedICloudSpaces(for id: UUID) throws -> [Space] {
        let file = Self.spacesURL(for: id, in: directory)
        do {
            let spaces = try JSONDecoder().decode([Space].self, from: Data(contentsOf: file))
            guard spaces.allSatisfy({ $0.profileID == id }), Set(spaces.map(\.id)).count == spaces.count else { throw CocoaError(.fileReadCorruptFile) }
            return spaces
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    package func commitICloudProfiles() throws {
        guard isProfileListReadable, retryProfileSave() else { throw CocoaError(.fileWriteUnknown) }
    }
}
