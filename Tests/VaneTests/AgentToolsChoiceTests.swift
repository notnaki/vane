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
        func shows(_ choice: AgentToolsChoice) -> [String] { [choice.button ?? "✓ Installed", choice.summary] }
        let choice = AgentToolsChoice()
        await choice.look()
        XCTAssertEqual(asked, [nil], "looking installs nothing")
        XCTAssertEqual(shows(choice), ["Install", "Every agent"], "one click is enough")
        await choice.install()
        XCTAssertEqual(shows(choice), ["✓ Installed", "Every agent"])

        choice.toggle(.claudeCode)
        XCTAssertEqual(shows(choice), ["Update", "Codex and others"])
        choice.toggle(.claudeCode)
        XCTAssertEqual(shows(choice), ["✓ Installed", "Every agent"], "ticked again, there is nothing to do")
        choice.toggle(.claudeCode); choice.toggle(.others)
        XCTAssertEqual(shows(choice), ["Update", "No agents"])

        choice.toggle(.claudeCode)
        refusal = "another skill is there"
        await choice.install()
        XCTAssertEqual(choice.problem?.contains("another skill is there"), true)
        XCTAssertEqual(shows(choice), ["Update", "Claude Code"], "the ticks stay for another try")
        choice.toggle(.others)
        XCTAssertEqual(shows(choice), ["✓ Installed", "Every agent"])
        XCTAssertNil(choice.problem, "it was about other ticks")
        choice.toggle(.others)
        refusal = nil
        await choice.install()
        XCTAssertEqual(shows(choice), ["✓ Installed", "Claude Code"])
        XCTAssertNil(choice.problem)
        XCTAssertEqual(asked, [nil, [.claudeCode, .others], [.claudeCode], nil, [.claudeCode]], "it looks again after the one that failed")

        // Opened again later, the ticks are what is on this Mac; an older Vane's is offered an update.
        disk.state = .outdated
        let later = AgentToolsChoice()
        await later.look()
        XCTAssertEqual(shows(later), ["Update", "Claude Code"])
    }

    func testAfterAnInstallThatStoppedHalfwayItLooksAgain() async {
        let was = ControlHooks.agentTools; defer { ControlHooks.agentTools = was }
        var disk = Tools(state: .installed, agents: [.claudeCode])
        ControlHooks.agentTools = { pick in
            guard pick != nil else { return (disk, nil) }
            disk.agents = [.claudeCode, .others]
            return (nil, "no permission")
        }
        let choice = AgentToolsChoice()
        await choice.look()
        choice.toggle(.others)
        await choice.install()
        XCTAssertEqual(choice.problem?.contains("no permission"), true)
        choice.toggle(.others)
        XCTAssertEqual(choice.button, "Update", "the others have it now, so there is something to take away")
    }

    func testALateLookLeavesTheTicksAlone() async {
        let was = ControlHooks.agentTools; defer { ControlHooks.agentTools = was }
        var answers: [CheckedContinuation<Void, Never>] = []
        ControlHooks.agentTools = { _ in
            await withCheckedContinuation { answers.append($0) }
            return (Tools(state: .missing, agents: [.claudeCode, .others]), nil)
        }
        let choice = AgentToolsChoice()
        let first = Task { await choice.look() }, second = Task { await choice.look() }
        while answers.count < 2 { await Task.yield() }
        answers[0].resume()
        while !choice.looked { await Task.yield() }
        choice.toggle(.others)
        answers[1].resume()
        await first.value; await second.value
        XCTAssertEqual(choice.ticked, [.claudeCode])
    }
}
