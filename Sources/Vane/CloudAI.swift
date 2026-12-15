import Foundation

package enum AIProvider: String, CaseIterable, Codable, Sendable {
    case apple, groq, openAI, openRouter, custom, chatGPT
    package var title: String {
        switch self {
        case .apple: "Apple (On Device)"
        case .groq: "Groq"
        case .openAI: "OpenAI"
        case .chatGPT: "ChatGPT"
        case .openRouter: "OpenRouter"
        case .custom: "OpenAI Compatible"
        }
    }
    package var baseURL: String {
        switch self {
        case .apple: ""
        case .groq: "https://api.groq.com/openai/v1"
        case .openAI, .chatGPT: "https://api.openai.com/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .custom: ""
        }
    }
    package var defaultModel: String {
        switch self {
        case .apple, .custom, .chatGPT: ""
        case .groq: "openai/gpt-oss-20b"
        case .openAI: "gpt-4.1-mini"
        case .openRouter: "openrouter/free"
        }
    }
}

package enum CloudAI {
    package struct Configuration: Equatable, Sendable {
        package var provider: AIProvider
        package var baseURL: String
        package var model: String

        package init(provider: AIProvider, baseURL: String, model: String) {
            self.provider = provider
            self.baseURL = baseURL
            self.model = model
        }
    }

    package static func endpoint(_ base: String) -> URL? {
        guard var parts = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        parts.path += "/chat/completions"
        return parts.url
    }
}
