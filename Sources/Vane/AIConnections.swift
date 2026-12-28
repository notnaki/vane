import Foundation
import CryptoKit

package enum AIFeature: String, CaseIterable, Codable, Sendable {
    case tabTitles, tabGroups, downloads, summaries, askOnPage
    package var title: String {
        switch self {
        case .tabTitles: "Tab titles"
        case .tabGroups: "Tab grouping"
        case .downloads: "Download names"
        case .summaries: "Page summaries"
        case .askOnPage: "Ask on Page"
        }
    }
}

package struct ChatGPTRegistration: Codable, Equatable, Sendable {
    package var clientID: String
    package var subject: String
    package var email: String?
    package init(clientID: String, subject: String, email: String?) { self.clientID = clientID; self.subject = subject; self.email = email }
}

/// Preferences contain connection metadata only. Credentials live in Keychain.
package struct AIConnection: Identifiable, Codable, Equatable, Sendable {
    package var id: UUID = UUID()
    package var name: String
    package var provider: AIProvider
    package var baseURL: String
    package var model: String
    package var registration: ChatGPTRegistration?
    package var legacyCredentialAccount: String?
    /// A device-local storage choice. Synced definitions cannot select a legacy
    /// credential saved for another destination, even when API-key sync is off.
    package var credentialUsesEndpointScope: Bool?

    package init(provider: AIProvider) {
        self.provider = provider
        name = provider.title
        baseURL = provider.baseURL
        model = provider.defaultModel
    }
    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        provider = try values.decode(AIProvider.self, forKey: .provider)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        model = try values.decode(String.self, forKey: .model)
        registration = try values.decodeIfPresent(ChatGPTRegistration.self, forKey: .registration)
        legacyCredentialAccount = try values.decodeIfPresent(String.self, forKey: .legacyCredentialAccount)
        credentialUsesEndpointScope = try values.decodeIfPresent(Bool.self, forKey: .credentialUsesEndpointScope)
    }
    package var credentialEndpointScope: String {
        let base = provider == .custom ? baseURL : provider.baseURL
        return provider.rawValue + "|" + (CloudAI.endpoint(base)?.absoluteString ?? "")
    }
    var endpointCredentialAccount: String {
        let digest = SHA256.hash(data: Data(credentialEndpointScope.utf8)).map { String(format: "%02x", $0) }.joined()
        return "connection:" + id.uuidString + ":" + digest
    }
    package var credentialAccount: String {
        credentialUsesEndpointScope == true ? endpointCredentialAccount : legacyCredentialAccount ?? "connection:" + id.uuidString
    }
    package var configuration: CloudAI.Configuration {
        // The first default, which OpenAI switches off on 14 January 2027. What is saved stays: it
        // syncs, and a Mac on an older Vane cannot use the new one well.
        .init(provider: provider, baseURL: baseURL, model: provider == .openAI && model == "gpt-4.1-mini" ? provider.defaultModel : model)
    }
}

package struct AIConnections: Codable, Equatable, Sendable {
    package var connections: [AIConnection] = []
    private var routes: [String: UUID] = [:]
    package static let preferenceKey = "aiConnections.v1"
    package init() {}

    package static func load(_ defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: preferenceKey) {
            return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
        }
        var state = Self()
        if let provider = AIProvider(rawValue: defaults.string(forKey: "aiProvider") ?? ""), provider != .apple, provider != .chatGPT {
            var connection = AIConnection(provider: provider)
            connection.baseURL = provider == .custom ? defaults.string(forKey: "aiBaseURL") ?? "" : provider.baseURL
            connection.model = defaults.string(forKey: "aiModel." + provider.rawValue) ?? provider.defaultModel
            connection.legacyCredentialAccount = provider == .custom
                ? provider.rawValue + ":" + (CloudAI.endpoint(connection.baseURL)?.absoluteString ?? connection.baseURL)
                : provider.rawValue
            state.connections.append(connection)
            for feature in [AIFeature.tabTitles, .tabGroups, .downloads] { state.route(feature, to: connection.id) }
        }
        state.save(defaults)
        return state
    }
    package func save(_ defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.preferenceKey)
    }
    package func connection(for feature: AIFeature) -> AIConnection? {
        guard let id = routes[feature.rawValue] else { return nil }
        return connections.first { $0.id == id }
    }
    /// Features that would now be answered differently. A connection's own name says nothing.
    package func features(differingFrom other: Self) -> [AIFeature] {
        func answering(_ state: Self, _ feature: AIFeature) -> AIConnection? {
            var connection = state.connection(for: feature)
            connection?.name = ""
            return connection
        }
        return AIFeature.allCases.filter { answering(self, $0) != answering(other, $0) }
    }
    package mutating func route(_ feature: AIFeature, to id: UUID?) {
        routes[feature.rawValue] = id
    }
    package mutating func remove(_ id: UUID) {
        connections.removeAll { $0.id == id }
        routes = routes.filter { $0.value != id }
    }
    package mutating func update(_ connection: AIConnection) {
        guard let index = connections.firstIndex(where: { $0.id == connection.id }) else { return }
        connections[index] = connection
    }
}
