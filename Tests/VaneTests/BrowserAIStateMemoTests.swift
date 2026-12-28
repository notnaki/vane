import XCTest
@testable import vane
@testable import VaneAI

@MainActor final class BrowserAIStateMemoTests: XCTestCase {
    func testOnlyARoutedConnectionsAnswersCountAsChanged() {
        var state = AIConnections(); state.connections = [AIConnection(provider: .groq), AIConnection(provider: .custom)]
        state.route(.askOnPage, to: state.connections[0].id)
        var next = state
        next.connections[0].name = "Renamed"; next.connections[1].model = "other"
        XCTAssertEqual(state.features(differingFrom: next), [])
        next.connections[0].model = "other"
        XCTAssertEqual(state.features(differingFrom: next), [.askOnPage])
    }
    func testASavedConnectionLeavesTheModelOpenAISwitchesOff() throws {
        let old = #"{"id":"00000000-0000-0000-0000-000000000002","name":"Mine","provider":"openAI","baseURL":"https://api.openai.com/v1","model":"gpt-4.1-mini"}"#
        let saved = try JSONDecoder().decode(AIConnection.self, from: Data(old.utf8))
        XCTAssertEqual(saved.model, "gpt-4.1-mini", "what is saved syncs to Macs on an older Vane")
        XCTAssertEqual(saved.configuration.model, AIProvider.openAI.defaultModel)
        XCTAssertEqual(try JSONDecoder().decode(AIConnection.self, from: JSONEncoder().encode(saved)), saved)
        let custom = try JSONDecoder().decode(AIConnection.self, from: Data(old.replacingOccurrences(of: "openAI", with: "custom").utf8))
        XCTAssertEqual(custom.configuration.model, "gpt-4.1-mini", "Another provider's model is its own")
        let body = try XCTUnwrap(CloudAI.request(saved.configuration, key: "fixture", prompt: "fixture", tokens: 256)?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "none")
    }
    func testStateFollowsStoredBytesAfterMemoisation() {
        TestEnvironment.prepare()
        let key = AIConnections.preferenceKey
        let previous = UserDefaults.vane.data(forKey: key)
        defer {
            if let previous { UserDefaults.vane.set(previous, forKey: key) } else { UserDefaults.vane.removeObject(forKey: key) }
        }
        var first = AIConnections(); first.connections = [AIConnection(provider: .groq)]
        first.save(UserDefaults.vane)
        XCTAssertEqual(BrowserAI.state, first)
        XCTAssertEqual(BrowserAI.state, first, "A repeated read returns the same decoded value")
        var second = AIConnections(); second.connections = [AIConnection(provider: .custom), AIConnection(provider: .groq)]
        second.save(UserDefaults.vane)
        XCTAssertEqual(BrowserAI.state, second, "New bytes must replace the memoised state")
        UserDefaults.vane.set(Data("not json".utf8), forKey: key)
        XCTAssertEqual(BrowserAI.state, AIConnections(), "Damaged bytes decode to empty, not the stale memo")
    }
}
