import XCTest
@testable import vane
@testable import VaneSettings

/// The ticks under Settings' Install button for the `vane` command and the agents' skill.
@MainActor final class AgentToolsChoiceTests: XCTestCase {
    private typealias Tools = ControlHooks.AgentTools

    func testTheButtonFollowsTheTicksAndInstallsExactlyThose() async {
        let was = ControlHooks.agentTools; defer { ControlHooks.agentTools = was }
        var disk = Tools(state: .missing, agents: [.claudeCode, .others]), refusal: String?, asked: [Set<Tools.Agent>?] = []
        ControlHooks.agentTools = { pick in
            asked.append(pick)
            if let pick {
                if let refusal { return (nil, refusal) }
                disk = Tools(state: .installed, agents: pick)
            }
            return (disk, nil)
        }
        let choice = AgentToolsChoice()
        await choice.look()
        XCTAssertEqual(asked, [nil], "looking installs nothing")
        XCTAssertEqual([choice.button, choice.summary], ["Install", "Every agent"], "one click is enough")
        await choice.install()
        XCTAssertNil(choice.button)

        choice.ticked = [.others]
        XCTAssertEqual([choice.button, choice.summary], ["Update", "Codex and others"])
        choice.ticked = [.claudeCode, .others]
        XCTAssertNil(choice.button, "ticked again, there is nothing to do")
        choice.ticked = []
        XCTAssertEqual([choice.button, choice.summary], ["Update", "No agents"])

        choice.ticked = [.claudeCode]
        refusal = "another skill is there"
        await choice.install()
        XCTAssertEqual(choice.problem?.contains("another skill is there"), true)
        XCTAssertEqual([choice.button, choice.summary], ["Update", "Claude Code"], "the ticks stay for another try")
        refusal = nil
        await choice.install()
        XCTAssertNil(choice.button)
        XCTAssertNil(choice.problem)
        XCTAssertEqual(asked, [nil, [.claudeCode, .others], [.claudeCode], [.claudeCode]])

        // Opened again later, the ticks are what is on this Mac; an older Vane's is offered an update.
        disk.state = .outdated
        let later = AgentToolsChoice()
        await later.look()
        XCTAssertEqual([later.button, later.summary], ["Update", "Claude Code"])
    }
}
