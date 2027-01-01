import Foundation
import vane

/// The tab each agent works on. A page command that names none means the tab in front when a
/// person's terminal asks, and when an agent does, the tab it opened or activated last: a
/// person who switches tabs, another agent, or a tab that closes itself never sends its next
/// command to some other page.
@MainActor enum ControlTabs {
    /// By agent, oldest first: closing one goes back to the one before. Kept until Vane quits.
    // ponytail: a few ids per agent session; drop the oldest sessions if that ever adds up.
    private static var held: [String: [UUID]] = [:]

    static func hold(_ tab: Tab, for agent: String?) {
        guard let agent else { return }
        held[agent, default: []].removeAll { $0 == tab.id }
        held[agent, default: []].append(tab.id)
    }

    /// Writes the tab a page command means into it, so the whole request stays on that one.
    /// Returns what the agent has to know: its own tab closed and this is another.
    static func settle(_ request: inout ControlRequest) throws -> String? {
        guard request.method.hasPrefix("browse.") else { return nil }
        let front = request.string("tab") == "active"
        if front { request.params["tab"] = nil }
        if let named = request.string("tab") {
            guard ControlMethods.bySite(named) else { return nil }
            let acts = ControlMethods.find(request.method)?.touch(request) != .reads
            request.params["tab"] = ControlMethods.label(tab: try ControlMethods.tab(named, bySite: true, acts: acts).0)
            return nil
        }
        // One that can't be named (a locked folder's) is refused further on.
        func name(_ id: UUID?) -> Bool {
            guard let id, let found = ControlMethods.everyTab().first(where: { $0.tab.id == id }) else { return false }
            request.params["tab"] = ControlMethods.label(tab: found.tab)
            return true
        }
        guard !front, let agent = request.agent else { _ = name(ControlMethods.front()?.active?.id); return nil }
        let was = held[agent]?.last
        while let id = held[agent]?.last {
            if name(id) { return id == was ? nil : "\(ControlMethods.label(id: was!)) closed; this is \(ControlMethods.label(id: id)), where you were before" }
            guard held[agent]!.count > 1 else {
                throw ControlError("no_tab", "the tab you were on (\(ControlMethods.label(id: id))) has closed; `vane open URL` opens one, "
                    + "and `vane activate TAB` or --tab picks one (`vane tabs` lists them, --tab active is the one in front)")
            }
            held[agent]!.removeLast()
        }
        if let tab = ControlMethods.front()?.active, name(tab.id) { hold(tab, for: agent) }
        return nil
    }

    /// A tab picked by its site may have gone elsewhere while the command waited for its turn.
    static func stays(_ tab: Tab, on site: String) throws {
        guard (try? ControlTabMatch.pick(site, from: [ControlMethods.candidate(tab)], exact: true)) == nil else { return }
        let id = ControlMethods.label(tab: tab)
        throw ControlError("no_tab", "\(id) left \(site) before this command had its turn, so nothing was done; it is on \(tab.currentURL?.host() ?? "no site") now")
    }
}

/// Commands that act on one tab take turns, in the order they came: two `fill`s at once would
/// both type into whichever field has the cursor.
@MainActor enum ControlTurns {
    private static var waiting: [UUID: [UUID]] = [:]

    /// The turn, once every command before it has left. Stop or a closed connection gives it up.
    // ponytail: asks every 10 ms, only while two commands overlap; continuations if that shows.
    static func take(_ tab: UUID) async throws -> UUID {
        let turn = UUID()
        waiting[tab, default: []].append(turn)
        while waiting[tab]?.first != turn {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { leave(tab, turn); throw error }
        }
        if Task.isCancelled { leave(tab, turn); throw CancellationError() }   // stopped as its turn came up
        return turn
    }

    static func leave(_ tab: UUID, _ turn: UUID) {
        waiting[tab]?.removeAll { $0 == turn }
        if waiting[tab]?.isEmpty == true { waiting[tab] = nil }
    }

    /// Whether a method waits for its turn. `dialog` answers what the one before it waits on,
    /// and a `wait` or a recording goes on beside the commands it is about.
    static func takes(_ method: ControlMethods.Method, _ touch: ControlMethods.Touch) -> Bool {
        touch == .acts && method.name.hasPrefix("browse.") && !method.name.hasPrefix("browse.record")
            && !["browse.dialog", "browse.wait"].contains(method.name)
    }
}
