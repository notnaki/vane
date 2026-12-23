import Foundation
import vane

/// Moving a Space to another profile, moved out of Sources/Vane/Profiles.swift.
/// `ProfileManager.moveSpace` and `moveSpaceAsync` reach these through `ProfilesHooks`.
/// User actions only, never per frame.
extension ProfileManager {
    /// Re-home a Space with the state stored outside spaces.json. The destination is written
    /// first; a failed write leaves the source intact, where its windows can still find it.
    @discardableResult
    func transferSpace(_ id: UUID, from source: UUID, to destination: UUID,
                   defaults: UserDefaults = .vane) -> Space? {
        guard !movingSpace else { return nil }
        let sourceSpaces = spaces(for: source)
        guard source != destination,
              profiles.contains(where: { $0.id == destination }),
              let original = sourceSpaces.first(where: { $0.id == id }),
              !spaceContainsEasels(original) else { return nil }
        let destinationSpaces = spaces(for: destination)
        guard !destinationSpaces.contains(where: { $0.id == id }) else { return nil }

        let state = Suspension.SpaceState.load(space: id, profileID: source, in: directory).mapValues(\.withoutInteractionState)
        guard Suspension.SpaceState.save(state, space: id, profileID: destination,
                                         in: directory) else { return nil }
        var moved = original
        moved.profileID = destination
        guard saveSpaces(destinationSpaces + [moved], for: destination) else {
            Suspension.SpaceState.remove(space: id, profileID: destination, in: directory)
            return nil
        }
        guard saveSpaces(sourceSpaces.filter { $0.id != id }, for: source) else {
            _ = saveSpaces(destinationSpaces, for: destination)
            Suspension.SpaceState.remove(space: id, profileID: destination, in: directory)
            return nil
        }
        for kind in [TabKind.pinned, .today] {
            let old = TabStore.shapeKey(kind, space: id, profileID: source)
            let new = TabStore.shapeKey(kind, space: id, profileID: destination)
            if let shape = defaults.data(forKey: old) { defaults.set(shape, forKey: new) }
            else { defaults.removeObject(forKey: new) }
            defaults.removeObject(forKey: old)
        }
        _ = Suspension.SpaceState.remove(space: id, profileID: source, in: directory)
        TabStore.forgetStashes(space: id, profileID: source)
        if defaults === UserDefaults.vane { TidyTitles.carry(moved.tabURLs + (moved.pinnedTabURLs ?? []), from: source, to: destination) }
        return moved
    }

    @discardableResult
    func transferSpaceAsync(_ id: UUID, from source: UUID, to destination: UUID,
                   defaults: UserDefaults = .vane) async -> Space? {
        guard !movingSpace, !AppLifecycle.shared.persistenceExitInProgress else { return nil }
        activeTransactions += 1; defer { finishTransaction() }
        movingSpace = true; defer { movingSpace = false }
        await Suspension.SpaceState.prepare(profiles: [source, destination], in: directory)
        let sourceSpaces = spaces(for: source)
        guard source != destination,
              profiles.contains(where: { $0.id == destination }),
              let original = sourceSpaces.first(where: { $0.id == id }),
              !spaceContainsEasels(original) else { return nil }
        let destinationSpaces = spaces(for: destination)
        guard !destinationSpaces.contains(where: { $0.id == id }) else { return nil }

        let state = Suspension.SpaceState.load(space: id, profileID: source, in: directory).mapValues(\.withoutInteractionState)
        guard await Suspension.SpaceState.saveAsync(state, space: id, profileID: destination,
                                         in: directory) else { return nil }
        // Recheck both inventories after IO before publishing either list. Another
        // window may have edited a Space or deleted a profile while this task yielded.
        guard profiles.contains(where: { $0.id == source }), profiles.contains(where: { $0.id == destination }),
              spaces(for: source) == sourceSpaces, spaces(for: destination) == destinationSpaces else {
            _ = await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        var moved = original
        moved.profileID = destination
        guard saveSpaces(destinationSpaces + [moved], for: destination) else {
            await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        guard saveSpaces(sourceSpaces.filter { $0.id != id }, for: source) else {
            _ = saveSpaces(destinationSpaces, for: destination)
            await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        for kind in [TabKind.pinned, .today] {
            let old = TabStore.shapeKey(kind, space: id, profileID: source)
            let new = TabStore.shapeKey(kind, space: id, profileID: destination)
            if let shape = defaults.data(forKey: old) { defaults.set(shape, forKey: new) }
            else { defaults.removeObject(forKey: new) }
            defaults.removeObject(forKey: old)
        }
        _ = await Suspension.SpaceState.removeAsync(space: id, profileID: source, in: directory)
        TabStore.forgetStashes(space: id, profileID: source)
        if defaults === UserDefaults.vane { TidyTitles.carry(moved.tabURLs + (moved.pinnedTabURLs ?? []), from: source, to: destination) }
        return moved
    }
}
