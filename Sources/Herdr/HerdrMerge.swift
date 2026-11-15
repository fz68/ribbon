import Foundation

/// What the herdr backend contributes to the agent chip.
///
/// A plain value so the merge is testable without a socket, a timer or a main
/// thread: the chip controller hands in the latest snapshot and the set of
/// opencode sessions it already shows, and gets back the aggregate it can draw.
struct HerdrChipDelta: Equatable, Sendable {
    /// Agents herdr reports as busy, after the opencode dedupe.
    let workingCount: Int
    /// Agents waiting for the user, in jump order.
    let blockedAgents: [HerdrAgentView]
    /// True while any agent sits in its done state.
    let hasDone: Bool
    /// Chip-tap rotation: blocked, then working, then done, then idle. Ties keep
    /// the snapshot's pane-id order, so the rotation does not reshuffle between
    /// polls.
    let jumpTargets: [HerdrAgentView]
}

enum HerdrMerge {
    /// Reduces a snapshot to the chip aggregate.
    ///
    /// An agent whose session the opencode backend already tracks is dropped:
    /// the same session would otherwise show twice and, worse, count twice. An
    /// agent without a session id is always kept - herdr is its only reporter.
    static func delta(from snapshot: HerdrSnapshot,
                      excludingOpencodeSessionIDs: Set<String>) -> HerdrChipDelta {
        let agents = snapshot.agents.filter { agent in
            guard let sessionID = agent.opencodeSessionID else { return true }
            return !excludingOpencodeSessionIDs.contains(sessionID)
        }
        // Four filtered passes instead of one bucket loop: each bucket keeps the
        // snapshot's pane-id order, which is what makes the rotation stable.
        let blocked = agents.filter { $0.status == .blocked }
        let working = agents.filter { $0.status == .working }
        let done = agents.filter { $0.status == .done }
        let idle = agents.filter { $0.status == .idle }
        return HerdrChipDelta(workingCount: working.count,
                              blockedAgents: blocked,
                              hasDone: !done.isEmpty,
                              jumpTargets: blocked + working + done + idle)
    }
}
