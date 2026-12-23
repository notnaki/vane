import VaneCore
import Foundation

/// Only API connection definitions/routes are portable. Account registrations and
/// ChatGPT credentials/routes belong to this Mac and cannot enter the sync blob.
package enum ICloudAIConnections {
    private static func isAPI(_ provider: AIProvider) -> Bool {
        switch provider {
        case .groq, .openAI, .openRouter, .custom: true
        default: false
        }
    }
    package static func local(_ defaults: UserDefaults) throws -> AIConnections {
        guard let value = defaults.object(forKey: AIConnections.preferenceKey) else { return AIConnections.load(defaults) }
        guard let data = value as? Data, data.count <= ICloudLimits.inlineBytes else {
            throw ICloudFailure.invalid("The local AI connection metadata could not be read. Credentials were retained.")
        }
        return try JSONDecoder().decode(AIConnections.self, from: data)
    }
    /// `shared` is the copy in iCloud. A feature answered by an account of this Mac only keeps
    /// the route the other Macs share; without one, they would take it for turned off.
    package static func portable(_ state: AIConnections, shared: AIConnections? = nil) throws -> AIConnections {
        guard state.connections.count <= 256,
              Set(state.connections.map(\.id)).count == state.connections.count else { throw ICloudFailure.invalid("AI connection identities are duplicated or oversized.") }
        var result = AIConnections()
        for var connection in state.connections where isAPI(connection.provider) {
            let expectedLegacy = AIKeys.account(provider: connection.provider, baseURL: connection.baseURL)
            guard connection.name.utf8.count <= 1024, connection.model.utf8.count <= 200,
                  connection.baseURL.utf8.count <= 2048,
                  connection.baseURL.isEmpty || CloudAI.endpoint(connection.baseURL) != nil,
                  connection.legacyCredentialAccount == nil || connection.legacyCredentialAccount == expectedLegacy else {
                throw ICloudFailure.invalid("An AI connection contains nonportable endpoint or credential metadata.")
            }
            connection.registration = nil
            connection.credentialUsesEndpointScope = nil
            result.connections.append(connection)
        }
        let ids = Set(result.connections.map(\.id))
        for feature in AIFeature.allCases {
            let own = state.connection(for: feature)
            let route = own.map { isAPI($0.provider) } == false ? shared?.connection(for: feature) : own
            if let route, ids.contains(route.id) { result.route(feature, to: route.id) }
        }
        return result
    }

    static func accounts(in state: AIConnections) throws -> Set<String> {
        Set(try cloudAccounts(in: state).values)
    }

    /// Cloud identities always bind provider and endpoint; local originals may
    /// still use a legacy account until an imported definition changes destination.
    package static func cloudAccounts(in state: AIConnections) throws -> [String: String] {
        let approved = Set(try portable(state).connections.map(\.id))
        return Dictionary(uniqueKeysWithValues: state.connections.filter { approved.contains($0.id) }.map {
            ($0.endpointCredentialAccount, $0.credentialAccount)
        })
    }

    package static func merge(_ incoming: AIConnections, into local: AIConnections) throws -> AIConnections {
        let incoming = try portable(incoming)
        let retained = local.connections.filter { !isAPI($0.provider) }
        guard Set(retained.map(\.id)).isDisjoint(with: incoming.connections.map(\.id)) else {
            throw ICloudFailure.invalid("A synced API connection conflicts with a device-local account identity.")
        }
        var result = local
        for connection in local.connections where isAPI(connection.provider) { result.remove(connection.id) }
        for var connection in incoming.connections {
            if let old = local.connections.first(where: { $0.id == connection.id }),
               old.credentialEndpointScope == connection.credentialEndpointScope {
                connection.credentialUsesEndpointScope = old.credentialUsesEndpointScope
                connection.legacyCredentialAccount = old.legacyCredentialAccount
            } else {
                // A new/changed destination gets a distinct empty credential slot.
                // Retain the old local key; never forward it or silently delete it.
                connection.credentialUsesEndpointScope = true
            }
            result.connections.append(connection)
        }
        for feature in AIFeature.allCases {
            if let current = local.connection(for: feature), retained.contains(where: { $0.id == current.id }) { continue }
            result.route(feature, to: incoming.connection(for: feature)?.id)
        }
        return result
    }
}
