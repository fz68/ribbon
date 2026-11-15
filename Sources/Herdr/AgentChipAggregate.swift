import Foundation

/// Merges the opencode and herdr contributions into the one chip state.
///
/// Pure on purpose: the controller feeds in the last opencode chip state and the
/// last herdr delta, and every rule below - precedence, counts, the "both empty
/// means off" case - is testable without a socket, a timer or a main thread.
///
/// Precedence mirrors `AgentSessionStore.chip(now:)`: awaiting, then busy, then
/// done, then idle. Counts add across the two backends because the chip speaks
/// about one machine: an opencode approval and a herdr blocked agent are two
/// reasons the user has to look at a terminal.
struct AgentChipAggregate: Equatable, Sendable {
    /// The merged chip state.
    ///
    /// - Parameters:
    ///   - opencode: the opencode store's own state; `.off` means the opencode
    ///     bridge has no live endpoint.
    ///   - herdr: the herdr delta after the opencode dedupe. nil means herdr has
    ///     no contribution at all (disabled, unhealthy, or never reached), so the
    ///     opencode state passes through unchanged.
    static func chip(opencode: AgentChipState, herdr: HerdrChipDelta?) -> AgentChipState {
        guard let herdr else { return opencode }

        // `jumpTargets` is exactly the agents left after the dedupe: blocked,
        // working, done and idle. An empty rotation is an empty contribution.
        let herdrHasAgents = !herdr.jumpTargets.isEmpty
        // Nothing on either side means the chip is off. An idle opencode store
        // plus an empty herdr delta still means "present but quiet", so only the
        // off state folds into off.
        if case .off = opencode, !herdrHasAgents { return .off }

        let awaiting = awaitingCount(opencode) + herdr.blockedAgents.count
        if awaiting > 0 { return .awaiting(count: awaiting) }

        let busy = busyCount(opencode) + herdr.workingCount
        if busy > 0 { return .busy(count: busy) }

        if case .done = opencode { return .done }
        if herdr.hasDone { return .done }

        return .idle
    }

    private static func awaitingCount(_ state: AgentChipState) -> Int {
        if case .awaiting(let count) = state { return count }
        return 0
    }

    private static func busyCount(_ state: AgentChipState) -> Int {
        if case .busy(let count) = state { return count }
        return 0
    }
}
